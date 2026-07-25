import Foundation

/// Artboards — `app.purplesky.collection` records, byte-compatible with artsky so boards
/// created in either app show up in both.
struct Artboard: Identifiable, Hashable, Sendable {
    var uri: String          // at://did/app.purplesky.collection/rkey
    var did: String
    var rkey: String
    var title: String
    var slug: String?
    var isPrivate: Bool
    var items: [String]      // post at-uris, newest first
    var createdAt: String
    var id: String { uri }
}

enum ArtboardAPI {
    static let lexicon = "app.purplesky.collection"
    static let maxItems = 2000
    static let maxSlugLength = 64

    static func parse(uri: String, value: JSONValue) -> Artboard? {
        guard let at = ATUri(uri), let title = value["title"]?.stringValue else { return nil }
        let items = value["items"]?.arrayValue?.compactMap(\.stringValue) ?? []
        return Artboard(uri: uri, did: at.did, rkey: at.rkey, title: title,
                        slug: value["slug"]?.stringValue,
                        isPrivate: value["private"]?.boolValue ?? false,
                        items: items,
                        createdAt: value["createdAt"]?.stringValue ?? isoNow())
    }

    private static func record(for board: Artboard) -> JSONValue {
        .object([
            "$type": .string(lexicon),
            "title": .string(board.title),
            "private": .bool(board.isPrivate),
            "slug": .string(board.slug ?? mintSlug(from: board.title, existing: [])),
            "items": .array(board.items.map { .string($0) }),
            "createdAt": .string(board.createdAt),
        ])
    }

    /// URL-safe slug from a title, unique among `existing` (mirrors artsky's minting).
    static func mintSlug(from title: String, existing: Set<String>) -> String {
        var base = title.lowercased()
            .folding(options: .diacriticInsensitive, locale: nil)
            .map { $0.isLetter || $0.isNumber ? $0 : "-" }
            .reduce(into: "") { acc, ch in
                if ch == "-" && acc.hasSuffix("-") { return }
                acc.append(ch)
            }
            .trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        if base.isEmpty { base = "board" }
        base = String(base.prefix(maxSlugLength))
        var candidate = base
        var n = 2
        while existing.contains(candidate) {
            candidate = String(base.prefix(maxSlugLength - 4)) + "-\(n)"
            n += 1
        }
        return candidate
    }

    // MARK: CRUD (own repo)

    static func listMine(_ t: XRPCTransport, did: String) async throws -> [Artboard] {
        var out: [Artboard] = []
        var cursor: String? = nil
        repeat {
            let page = try await BskyAPI.listRecords(t, repo: did, collection: lexicon, cursor: cursor)
            out += page.records.compactMap { parse(uri: $0.uri, value: $0.value) }
            cursor = page.records.isEmpty ? nil : page.cursor
        } while cursor != nil
        return out.sorted { $0.createdAt > $1.createdAt }
    }

    /// Boards on any user's PDS (public view — private boards filtered unless viewer owns them).
    static func list(forDid did: String, viewerDid: String?) async throws -> [Artboard] {
        let pds = try await BskyAPI.pdsForDid(did)
        let t = XRPCTransport(service: pds)
        var out: [Artboard] = []
        var cursor: String? = nil
        repeat {
            let page = try await BskyAPI.listRecords(t, repo: did, collection: lexicon, cursor: cursor)
            out += page.records.compactMap { parse(uri: $0.uri, value: $0.value) }
            cursor = page.records.isEmpty ? nil : page.cursor
        } while cursor != nil
        if viewerDid != did { out.removeAll(where: \.isPrivate) }
        return out.sorted { $0.createdAt > $1.createdAt }
    }

    static func create(_ t: XRPCTransport, did: String, title: String, isPrivate: Bool,
                       existingSlugs: Set<String>) async throws -> Artboard {
        // Same rkey scheme as artsky: base36 timestamp + random suffix.
        let rkey = String(Int(Date().timeIntervalSince1970 * 1000), radix: 36)
            + "-" + String((0..<6).map { _ in "abcdefghijklmnopqrstuvwxyz0123456789".randomElement()! })
        let cleanTitle = title.trimmingCharacters(in: .whitespaces).isEmpty ? "Saved" : title.trimmingCharacters(in: .whitespaces)
        var board = Artboard(uri: "at://\(did)/\(lexicon)/\(rkey)", did: did, rkey: rkey,
                             title: cleanTitle, slug: mintSlug(from: cleanTitle, existing: existingSlugs),
                             isPrivate: isPrivate, items: [], createdAt: isoNow())
        let res = try await BskyAPI.putRecord(t, repo: did, collection: lexicon, rkey: rkey, record: record(for: board))
        board.uri = res.uri
        return board
    }

    static func save(_ t: XRPCTransport, board: Artboard) async throws {
        _ = try await BskyAPI.putRecord(t, repo: board.did, collection: lexicon, rkey: board.rkey, record: record(for: board))
    }

    static func delete(_ t: XRPCTransport, board: Artboard) async throws {
        try await BskyAPI.deleteRecord(t, repo: board.did, collection: lexicon, rkey: board.rkey)
    }

    static func addPost(_ t: XRPCTransport, board: Artboard, postUri: String) async throws -> Artboard {
        var b = board
        b.items.removeAll { $0 == postUri }
        b.items.insert(postUri, at: 0)
        b.items = Array(b.items.prefix(maxItems))
        try await save(t, board: b)
        return b
    }

    static func removePost(_ t: XRPCTransport, board: Artboard, postUri: String) async throws -> Artboard {
        var b = board
        b.items.removeAll { $0 == postUri }
        try await save(t, board: b)
        return b
    }
}

/// Downvotes — `app.purplesky.feed.downvote` records + counts from the public
/// Constellation index (constellation.microcosm.blue), matching artsky exactly.
enum DownvoteAPI {
    static let lexicon = "app.purplesky.feed.downvote"
    private static let constellation = URL(string: "https://constellation.microcosm.blue")!

    static func create(_ t: XRPCTransport, did: String, subjectUri: String, subjectCid: String) async throws -> String {
        let record: JSONValue = .object([
            "$type": .string(lexicon),
            "subject": .object(["uri": .string(subjectUri), "cid": .string(subjectCid)]),
            "createdAt": .string(isoNow()),
        ])
        return try await BskyAPI.createRecord(t, repo: did, collection: lexicon, record: record).uri
    }

    static func delete(_ t: XRPCTransport, recordUri: String) async throws {
        try await BskyAPI.deleteRecord(t, atUri: recordUri)
    }

    /// My downvotes: map of subject post uri → downvote record uri.
    static func listMine(_ t: XRPCTransport, did: String) async throws -> [String: String] {
        var out: [String: String] = [:]
        var cursor: String? = nil
        repeat {
            let page = try await BskyAPI.listRecords(t, repo: did, collection: lexicon, cursor: cursor)
            for r in page.records {
                if let subject = r.value["subject"]?["uri"]?.stringValue { out[subject] = r.uri }
            }
            cursor = page.records.isEmpty ? nil : page.cursor
        } while cursor != nil
        return out
    }

    /// Distinct-DID downvote count for one post (0 on any failure — parity with artsky).
    static func count(postUri: String) async -> Int {
        var comps = URLComponents(url: constellation.appending(path: "/links/count/distinct-dids"),
                                  resolvingAgainstBaseURL: false)!
        comps.queryItems = [
            .init(name: "target", value: postUri),
            .init(name: "collection", value: lexicon),
            .init(name: "path", value: ".subject.uri"),
        ]
        do {
            let (data, resp) = try await URLSession.shared.data(from: comps.url!)
            guard (resp as? HTTPURLResponse)?.statusCode == 200 else { return 0 }
            struct R: Decodable { var total: Int? }
            return (try JSONDecoder().decode(R.self, from: data)).total ?? 0
        } catch { return 0 }
    }
}
