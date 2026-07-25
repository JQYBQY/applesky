import Foundation
import Security

/// One signed-in account. Tokens (and the DPoP key for OAuth accounts) live only in the
/// Keychain (never UserDefaults / files).
struct Account: Codable, Identifiable, Hashable, Sendable {
    enum AuthType: String, Codable, Sendable { case appPassword, oauth }

    var did: String
    var handle: String
    var pds: URL
    var accessJwt: String
    var refreshJwt: String
    var avatar: String?
    /// nil = legacy app-password account (pre-OAuth builds).
    var authType: AuthType? = .appPassword
    /// OAuth only: P-256 DPoP key (raw representation) the tokens are bound to.
    var dpopKey: Data? = nil
    var tokenEndpoint: URL? = nil
    var issuer: URL? = nil
    var id: String { did }

    var isOAuth: Bool { authType == .oauth }

    var transportAuth: XRPCTransport.Auth {
        if isOAuth, let dpopKey { return .dpop(token: accessJwt, keyData: dpopKey) }
        return .bearer(accessJwt)
    }
}

enum KeychainStore {
    private static let service = "art.purplesky.applesky.accounts"

    static func load() -> [Account] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: "accounts",
            kSecReturnData as String: true,
        ]
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data,
              let accounts = try? JSONDecoder().decode([Account].self, from: data) else { return [] }
        _ = query // silence unused warnings in older toolchains
        return accounts
    }

    static func save(_ accounts: [Account]) {
        guard let data = try? JSONEncoder().encode(accounts) else { return }
        let base: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: "accounts",
        ]
        let update: [String: Any] = [kSecValueData as String: data]
        let status = SecItemUpdate(base as CFDictionary, update as CFDictionary)
        if status == errSecItemNotFound {
            var add = base
            add[kSecValueData as String] = data
            add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
            SecItemAdd(add as CFDictionary, nil)
        }
    }
}

/// The public Bluesky AppView — used for all requests when browsing logged out.
let publicAppView = URL(string: "https://public.api.bsky.app")!
let defaultPDS = URL(string: "https://bsky.social")!

/// Session manager: multi-account, app-password login, token refresh, guest mode.
@MainActor
@Observable
final class SessionStore {
    private(set) var accounts: [Account] = []
    private(set) var activeDid: String? = nil
    /// Bumped whenever auth state changes so dependent views can reload.
    private(set) var generation = 0

    var active: Account? { accounts.first { $0.did == activeDid } }
    var isLoggedIn: Bool { active != nil }

    init() {
        accounts = KeychainStore.load()
        let saved = UserDefaults.standard.string(forKey: "activeDid")
        activeDid = accounts.contains { $0.did == saved } ? saved : accounts.first?.did
    }

    /// Transport for the active account's PDS (authed), or the public AppView (guest).
    var transport: XRPCTransport {
        if let a = active { return XRPCTransport(service: a.pds, auth: a.transportAuth) }
        return XRPCTransport(service: publicAppView)
    }

    /// Transport that talks to the Bluesky chat service via the PDS service proxy.
    var chatTransport: XRPCTransport? {
        guard let a = active else { return nil }
        return XRPCTransport(service: a.pds, auth: a.transportAuth,
                             headers: ["atproto-proxy": "did:web:api.bsky.chat#bsky_chat"])
    }

    // MARK: OAuth login

    /// Step 1: resolve identity, discover the auth server, push the request. Returns the
    /// browser URL; caller opens it in ASWebAuthenticationSession.
    func beginOAuth(identifier: String?) async throws -> ATOAuth.PendingAuth {
        try await ATOAuth.begin(config: .production, identifier: identifier)
    }

    /// Step 2: exchange the callback for DPoP-bound tokens and store the account.
    func completeOAuth(pending: ATOAuth.PendingAuth, callback: URL) async throws {
        var account = try await ATOAuth.complete(config: .production, pending: pending, callback: callback)
        if let profile: ProfileViewDetailed = try? await XRPCTransport(service: account.pds, auth: account.transportAuth)
            .get("app.bsky.actor.getProfile", params: ["actor": account.did]) {
            account.avatar = profile.avatar
            account.handle = profile.handle
        }
        accounts.removeAll { $0.did == account.did }
        accounts.append(account)
        setActive(account.did)
        KeychainStore.save(accounts)
    }

    // MARK: Login / logout

    struct SessionResponse: Decodable {
        var did: String
        var handle: String
        var accessJwt: String
        var refreshJwt: String
        var didDoc: JSONValue?
    }

    private static func pdsEndpoint(fromDidDoc doc: JSONValue?) -> URL? {
        guard let services = doc?["service"]?.arrayValue else { return nil }
        for s in services where s["id"]?.stringValue == "#atproto_pds" {
            if let e = s["serviceEndpoint"]?.stringValue, let url = URL(string: e) { return url }
        }
        return nil
    }

    /// Sign in with handle/email + app password. `service` allows custom PDS hosts.
    func login(identifier: String, password: String, service: URL = defaultPDS) async throws {
        struct In: Encodable { var identifier: String; var password: String }
        let t = XRPCTransport(service: service)
        let res: SessionResponse = try await t.post("com.atproto.server.createSession",
                                                   input: In(identifier: identifier.trimmingCharacters(in: .whitespaces),
                                                             password: password))
        let pds = Self.pdsEndpoint(fromDidDoc: res.didDoc) ?? service
        var account = Account(did: res.did, handle: res.handle, pds: pds,
                              accessJwt: res.accessJwt, refreshJwt: res.refreshJwt)
        // Best-effort avatar for the account switcher.
        if let profile: ProfileViewDetailed = try? await XRPCTransport(service: pds, accessToken: res.accessJwt)
            .get("app.bsky.actor.getProfile", params: ["actor": res.did]) {
            account.avatar = profile.avatar
        }
        accounts.removeAll { $0.did == account.did }
        accounts.append(account)
        setActive(account.did)
        KeychainStore.save(accounts)
    }

    func setActive(_ did: String?) {
        activeDid = did
        UserDefaults.standard.set(did, forKey: "activeDid")
        generation += 1
    }

    func logout(did: String) async {
        if let a = accounts.first(where: { $0.did == did }), !a.isOAuth {
            // App-password sessions are revoked server-side; OAuth tokens are simply
            // discarded (they're DPoP-bound to a key that dies with this Keychain entry).
            let t = XRPCTransport(service: a.pds, accessToken: a.refreshJwt)
            _ = try? await t.post("com.atproto.server.deleteSession", as: EmptyResponse.self)
        }
        accounts.removeAll { $0.did == did }
        KeychainStore.save(accounts)
        if activeDid == did { setActive(accounts.first?.did) } else { generation += 1 }
    }

    // MARK: Token refresh

    func refresh(did: String) async throws {
        guard let i = accounts.firstIndex(where: { $0.did == did }) else { return }
        let a = accounts[i]
        if a.isOAuth {
            let updated = try await ATOAuth.refresh(account: a, config: .production)
            if let j = accounts.firstIndex(where: { $0.did == did }) { accounts[j] = updated }
        } else {
            let t = XRPCTransport(service: a.pds, accessToken: a.refreshJwt)
            let res: SessionResponse = try await t.post("com.atproto.server.refreshSession")
            accounts[i].accessJwt = res.accessJwt
            accounts[i].refreshJwt = res.refreshJwt
            accounts[i].handle = res.handle
        }
        KeychainStore.save(accounts)
        generation += 1
    }

    /// Runs a request; on ExpiredToken refreshes the session once and retries.
    func withAuthRetry<T: Sendable>(_ op: @Sendable (XRPCTransport) async throws -> T) async throws -> T {
        let t = transport
        do {
            return try await op(t)
        } catch let e as XRPCError where e.isExpiredToken || e.status == 401 {
            guard let did = activeDid else { throw e }
            try await refresh(did: did)
            return try await op(transport)
        }
    }

    /// Same, for the chat proxy transport.
    func withChatRetry<T: Sendable>(_ op: @Sendable (XRPCTransport) async throws -> T) async throws -> T {
        guard let t = chatTransport else { throw XRPCError(status: 401, code: "AuthRequired", message: "Sign in to use chat") }
        do {
            return try await op(t)
        } catch let e as XRPCError where e.isExpiredToken || e.status == 401 {
            guard let did = activeDid else { throw e }
            try await refresh(did: did)
            guard let t2 = chatTransport else { throw e }
            return try await op(t2)
        }
    }
}
