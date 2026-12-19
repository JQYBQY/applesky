import Foundation
import CryptoKit

/// The relay supplies candidate DIDs. Recheck the declaration and the current
/// PDS on selection. A display handle, cached shortcut or directory entry is
/// never sufficient authority for sending a credential.
enum AtmosphereDirectory {
    static let relay = XRPCTransport(service: URL(string: "https://bsky.network")!)
    static let declaration = "org.atgrp.declaration"
    static let hosts = ["gh1.host.atmo.garden", "groups.robocracy.org", "groups.grain.social"]

    static func domain(_ name: String) -> URL? {
        let host = name.lowercased()
        guard host.utf8.count <= 253, !host.hasSuffix(".local"), !host.hasSuffix(".localhost"),
              host.range(of: #"^(?:[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z](?:[a-z0-9-]{0,61}[a-z0-9])?$"#, options: .regularExpression) != nil
        else { return nil }
        return URL(string: "https://" + host)
    }

    static func lookup(_ identifier: String, verify: Bool) async throws -> ForumSpace {
        let info: JSONValue = try await ThreadSource.resolver.get("blue.microcosm.identity.resolveMiniDoc",
            params: ["identifier": identifier])
        guard let did = info.string("did"), (try? BskyAPI.documentURL(did)) != nil,
              let handle = info.string("handle"), domain(handle) != nil,
              identifier == did || identifier.lowercased() == handle.lowercased(),
              let endpoint = info.string("pds"), let host = URL(string: endpoint)?.host,
              let service = domain(host), endpoint == service.absoluteString || endpoint == service.absoluteString + "/"
        else { throw URLError(.badServerResponse) }
        if verify {
            try await verifyGroup(did: did, handle: handle, service: service)
        }
        return try group(did: did, handle: handle, host: host)
    }

    static func group(did: String, handle: String, host: String) throws -> ForumSpace {
        guard let space = ForumSpace(.object(["did": .string(did), "handle": .string(handle),
            "host": .string("did:web:" + host + "#atgrp")]), network: .groups)
        else { throw URLError(.cannotParseResponse) }
        return space
    }

    static func verifyGroup(did: String, handle: String?, service: URL) async throws {
        let current = try await BskyAPI.pdsForDid(did, verifying: handle)
        guard HTTPOrigin(current) == HTTPOrigin(service), let host = service.host,
              domain(host) == service else { throw URLError(.badURL) }
        let client = XRPCTransport(service: service)
        let entry: BskyAPI.RecordResponse = try await client.get("com.atproto.repo.getRecord",
            params: ["repo": did, "collection": declaration, "rkey": "self"])
        guard entry.uri == "at://\(did)/\(declaration)/self", entry.value.string("$type") == declaration
        else { throw URLError(.badServerResponse) }
    }

    struct Page {
        var groups: [ForumSpace]
        var cursor: String?
    }

    static func page(cursor: String?) async throws -> Page {
        let listing: JSONValue = try await relay.get("com.atproto.sync.listReposByCollection",
            params: ["collection": declaration, "limit": "24", "cursor": cursor])
        let ids = listing.array("repos").compactMap { $0.string("did") }
        var groups: [ForumSpace] = []
        for offset in stride(from: 0, to: ids.count, by: 5) {
            try Task.checkCancellation()
            let slice = ids[offset..<min(offset + 5, ids.count)]
            await withTaskGroup(of: ForumSpace?.self) { tasks in
                for did in slice {
                    tasks.addTask { try? await lookup(did, verify: false) }
                }
                for await group in tasks { if let group { groups.append(group) } }
            }
        }
        if !ids.isEmpty && groups.isEmpty { throw URLError(.cannotConnectToHost) }
        let next = listing.string("cursor")
        return Page(groups: groups.sorted { $0.handle < $1.handle }, cursor: next == cursor ? nil : next)
    }
}

extension ForumSpace {
    var metaSpace: String { "at:space/\(did)/org.atgrp.meta/self" }

    func verifiedHost() async throws -> URL {
        guard network == .groups, let service = hostURL else { throw URLError(.badURL) }
        try await AtmosphereDirectory.verifyGroup(did: did, handle: handle, service: service)
        return service
    }

    /// Read the group's own metadata, never a public copy of a members-only roster.
    func records(service: URL, space: String, delegation: String? = nil) async throws -> [JSONValue] {
        let key = P256.Signing.PrivateKey()
        var fields: [String: JSONValue] = ["space": .string(space), "credentialKey": .string(SpaceKey.identifier(key.publicKey))]
        if let delegation { fields["delegationToken"] = .string(delegation) }
        var client = XRPCTransport(service: service)
        let issued: JSONValue = try await client.post("com.atproto.space.authorizeSpaceSync", input: JSONValue.object(fields))
        guard let jwt = issued.string("credential"), !jwt.isEmpty, !jwt.contains(where: \.isWhitespace) else {
            throw URLError(.userAuthenticationRequired)
        }
        let auth = "Atproto-Space-Credential " + jwt
        let params = #"""
        ("authorization" "atproto-space-audience");tag="atproto-space-credential"
        """#
        let base = "\"authorization\": \(auth)\n\"atproto-space-audience\": \(did)\n\"@signature-params\": \(params)"
        let signature = try key.signature(for: Data(base.utf8)).rawRepresentation.base64EncodedString()
        client.headers = ["Authorization": auth, "Atproto-Space-Audience": did,
                          "Signature-Input": "sig=" + params, "Signature": "sig=:\(signature):"]
        var cursor: String?, seen = Set<String>(), result: [JSONValue] = []
        repeat {
            let page: JSONValue = try await client.get("com.atproto.space.listRecords",
                params: ["space": space, "repo": did, "limit": "100", "cursor": cursor])
            result += page.array("records")
            cursor = page.string("cursor")
            if let cursor, !seen.insert(cursor).inserted { break }
        } while cursor != nil && result.count < 1000
        return result
    }
}

enum SpaceKey {
    // Multicodec p256-pub (0x1200) followed by the compressed SEC1 public key.
    static func identifier(_ key: P256.Signing.PublicKey) -> String {
        let alphabet = Array("123456789ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz")
        var digits = [0]
        for byte in [UInt8(0x80), 0x24] + Array(key.compressedRepresentation) {
            var carry = Int(byte)
            for index in digits.indices {
                carry += digits[index] * 256
                digits[index] = carry % 58
                carry /= 58
            }
            while carry > 0 { digits.append(carry % 58); carry /= 58 }
        }
        return "did:key:z" + String(digits.reversed().map { alphabet[$0] })
    }
}
