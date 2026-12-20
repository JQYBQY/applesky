import Foundation
import Security

/// One signed-in account. See KeychainStore and SessionBackup for persistence.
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
    /// When these tokens were issued or last refreshed — how the app and the share extension tell
    /// whose copy is newer after one of them rotated the tokens.
    var refreshedAt: Date? = nil
    var id: String { did }

    var isOAuth: Bool { authType == .oauth }

    /// A different login on the same DID can have a different DPoP key or PDS.
    /// Never combine its tokens with this account's credentials.
    func canAdoptRotation(from other: Account) -> Bool {
        guard let mine = refreshedAt, let theirs = other.refreshedAt else { return false }
        return did == other.did && pds == other.pds && isOAuth == other.isOAuth &&
            issuer == other.issuer && tokenEndpoint == other.tokenEndpoint && dpopKey == other.dpopKey &&
            theirs > mine && refreshJwt != other.refreshJwt
    }

    var transportAuth: XRPCTransport.Auth {
        if isOAuth, let dpopKey { return .dpop(token: accessJwt, keyData: dpopKey) }
        return .bearer(accessJwt)
    }
}

/// Account picker metadata only. Decoding older entries ignores legacy login secrets.
struct SavedLogin: Codable, Identifiable, Hashable, Sendable {
    var did: String
    var handle: String
    var avatar: String?
    var id: String { did }

    init(account: Account) {
        did = account.did
        handle = account.handle
        avatar = account.avatar
    }
}

/// One array element, or nothing: an entry some other build wrote differently must never cost
/// every account with it.
private struct Lenient<T: Decodable>: Decodable {
    let value: T?
    init(from decoder: Decoder) { value = try? T(from: decoder) }
}

private func decodeLeniently<T: Decodable>(_ type: T.Type, from data: Data) -> [T]? {
    (try? JSONDecoder().decode([Lenient<T>].self, from: data))?.compactMap(\.value)
}

/// Accounts and remembered logins as one document — what the session backup holds.
struct SessionVault: Codable, Sendable {
    var accounts: [Account]
    var logins: [SavedLogin]
    /// Who was signed in last — kept here so a re-signed install can restore the same account
    /// even when UserDefaults was wiped with the old container.
    var activeDid: String?

    init(accounts: [Account] = [], logins: [SavedLogin] = [], activeDid: String? = nil) {
        self.accounts = accounts
        self.logins = logins
        self.activeDid = activeDid
    }

    private enum CodingKeys: String, CodingKey { case accounts, logins, activeDid }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        accounts = ((try? c.decodeIfPresent([Lenient<Account>].self, forKey: .accounts)) ?? nil)?
            .compactMap(\.value) ?? []
        logins = ((try? c.decodeIfPresent([Lenient<SavedLogin>].self, forKey: .logins)) ?? nil)?
            .compactMap(\.value) ?? []
        activeDid = try? c.decodeIfPresent(String.self, forKey: .activeDid)
    }
}

/// A second copy of the accounts in the app's own container, for when the Keychain can't be read.
///
/// Keychain items belong to the team that signed the app. A sideloaded update re-signed with a
/// different certificate starts out unable to see them, even though the app's files are all still
/// there — which looked exactly like being signed out on every install. This file travels with the
/// app's data instead. It never leaves the phone: only this app can read it, iOS encrypts it until
/// the phone has been unlocked once after a restart, and it's excluded from iCloud and computer
/// backups.
///
/// **Delete-then-install still wipes this** (the whole app container goes). Sideload as an
/// *update* over the existing app so the vault survives.
enum SessionBackup {
    private static var url: URL? {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appending(path: "session-vault.json")
    }

    static func read() -> SessionVault? {
        guard let url, let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(SessionVault.self, from: data)
    }

    /// Replaces whichever half is given and keeps the other.
    static func write(accounts: [Account]? = nil, logins: [SavedLogin]? = nil,
                      activeDid: String? = nil, clearActiveDid: Bool = false) {
        guard var url else { return }
        var vault = read() ?? SessionVault()
        if let accounts { vault.accounts = accounts }
        if let logins { vault.logins = logins }
        if clearActiveDid { vault.activeDid = nil }
        else if let activeDid { vault.activeDid = activeDid }
        guard let data = try? JSONEncoder().encode(vault) else { return }
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                    withIntermediateDirectories: true)
            try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try url.setResourceValues(values)
        } catch {
            // The Keychain copy still stands; the backup catches up on the next save.
        }
    }
}

enum KeychainStore {
    private static let service = "art.purplesky.applesky.accounts"
    private static let accountsItem = "accounts"
    private static let loginsItem = "logins"

    /// Keychain group the share extension reads from. The app keeps writing its own
    /// private copy as the source of truth and *mirrors* into this group, so a build
    /// signed without the Keychain Sharing entitlement (free-account sideloads can't
    /// have it) still signs in and browses exactly as before — only sharing-in stops
    /// working, and it says so rather than failing silently.
    static let sharedGroup = "art.purplesky.applesky.shared"

    /// Set by the share extension; the app leaves it nil and uses its private items.
    nonisolated(unsafe) static var readFromSharedGroup = false

    private static func query(_ item: String, group: String?) -> [String: Any] {
        var q: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: item,
        ]
        if let group { q[kSecAttrAccessGroup as String] = group }
        return q
    }

    private static func read(_ item: String, group: String?) -> Data? {
        var q = query(item, group: group)
        q[kSecReturnData as String] = true
        var result: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &result) == errSecSuccess else { return nil }
        return result as? Data
    }

    /// The accounts — from the Keychain, or from the backup when the Keychain has no usable record.
    static func load() -> [Account] {
        if readFromSharedGroup { return loadShared() }
        let backup = SessionBackup.read()
        let keychainAccounts = read(accountsItem, group: nil).flatMap { decodeLeniently(Account.self, from: $0) }

        // Prefer a non-empty Keychain. An empty Keychain list with a non-empty backup is the
        // re-sign case (new team can't see the old items / wrote nothing yet) — restore.
        if let accounts = keychainAccounts, !accounts.isEmpty {
            if backup == nil || backup?.accounts.isEmpty == true {
                SessionBackup.write(accounts: accounts)
            }
            return accounts
        }
        if let restored = backup?.accounts, !restored.isEmpty {
            save(restored)
            return restored
        }
        return keychainAccounts ?? []
    }

    static func save(_ accounts: [Account]) {
        guard let data = try? JSONEncoder().encode(accounts) else { return }
        write(data, item: accountsItem, group: readFromSharedGroup ? sharedGroup : nil)
        guard !readFromSharedGroup else { return }
        // Mirror for the share extension. Fails harmlessly without the entitlement.
        write(data, item: accountsItem, group: sharedGroup)
        SessionBackup.write(accounts: accounts)
    }

    /// The share extension's copy of the accounts.
    static func loadShared() -> [Account] {
        read(accountsItem, group: sharedGroup).flatMap { decodeLeniently(Account.self, from: $0) } ?? []
    }

    static func loadLogins() -> [SavedLogin] {
        if let data = read(loginsItem, group: nil),
           let logins = decodeLeniently(SavedLogin.self, from: data), !logins.isEmpty {
            return logins
        }
        if let restored = SessionBackup.read()?.logins, !restored.isEmpty {
            saveLogins(restored)
            return restored
        }
        return []
    }

    static func saveLogins(_ logins: [SavedLogin]) {
        guard !readFromSharedGroup, let data = try? JSONEncoder().encode(logins) else { return }
        write(data, item: loginsItem, group: nil)
        SessionBackup.write(logins: logins)
    }

    private static func write(_ data: Data, item: String, group: String?) {
        let base = query(item, group: group)
        let status = SecItemUpdate(base as CFDictionary, [kSecValueData as String: data] as CFDictionary)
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

/// The service has a single seen timestamp. Keep individual taps in sync
/// across already-loaded All, Mentions, new-post and account views.
struct NotificationReads {
    private var opened: Set<String> = []
    // Updating the server badge marks the entire inbox read. Remember which
    // loaded subscription posts still need to be seen in the dedicated list.
    private var pendingPosts: [String: String] = [:]
    private(set) var badge = 0
    private(set) var revision = 0

    func unread(_ item: NotificationView) -> Bool {
        (item.isRead == false || (item.reason == "subscribed-post" && pendingPosts[item.uri] == item.id))
            && !opened.contains(item.id)
    }

    mutating func rememberSubscriptions(_ items: [NotificationView], alreadySeen: (String) -> Bool = { _ in false }) {
        for item in items where item.reason == "subscribed-post" && item.isRead == false && !opened.contains(item.id) {
            if alreadySeen(item.uri) {
                opened.insert(item.id)
                pendingPosts.removeValue(forKey: item.uri)
            } else {
                pendingPosts[item.uri] = item.id
            }
        }
    }

    func hasPendingPost(_ uri: String) -> Bool { pendingPosts[uri] != nil }

    mutating func markPostViewed(_ uri: String) {
        guard let id = pendingPosts.removeValue(forKey: uri) else { return }
        opened.insert(id)
        revision += 1
    }

    mutating func markOpened(_ items: [NotificationView]) {
        for item in items where unread(item) {
            opened.insert(item.id)
            if item.reason == "subscribed-post" { pendingPosts.removeValue(forKey: item.uri) }
            badge = max(0, badge - 1)
            revision += 1
        }
    }

    mutating func clearBadge() {
        revision += 1
        badge = 0
    }

    mutating func applyBadge(_ count: Int, requestedAt version: Int) {
        guard version == revision else { return }
        badge = max(0, count)
    }
}

/// Multi-account sign-in, token refresh and guest access.
@MainActor
@Observable
final class SessionStore {
    private(set) var accounts: [Account] = []
    private(set) var activeDid: String? = nil
    private(set) var forum: ForumWatch? = nil
    var notificationReads = NotificationReads()
    // Conversations can be opened from profiles and sheets as well as the inbox.
    var messageReadRevision = 0

    func viewedSubscription(_ uri: String) {
        // Most scrolled posts have no alert. Avoid invalidating the inbox for them.
        guard notificationReads.hasPendingPost(uri) else { return }
        notificationReads.markPostViewed(uri)
    }
    // Search and Home share the same bounded Following sample for five minutes.
    @ObservationIgnored private var sample: (viewer: String, date: Date, posts: [FeedViewPost])?
    @ObservationIgnored private var sampleRequest: (id: UUID, task: Task<[FeedViewPost], Error>)?

    func trendingSample() async throws -> [FeedViewPost] {
        try Task.checkCancellation()
        guard let viewer = activeDid else { throw CancellationError() }
        if let sample, sample.viewer == viewer, Date().timeIntervalSince(sample.date) < 300 {
            return sample.posts
        }
        if let sampleRequest { return try await sampleRequest.task.value }
        let id = UUID()
        let request = Task { [self] in
            try await withAuthRetry { transport in
                try await BskyAPI.trendingPages { cursor in
                    try await BskyAPI.timeline(transport, limit: 100, cursor: cursor)
                }
            }
        }
        sampleRequest = (id, request)
        defer { if sampleRequest?.id == id { sampleRequest = nil } }
        let posts = try await request.value
        guard sampleRequest?.id == id, activeDid == viewer else { throw CancellationError() }
        if !posts.isEmpty { sample = (viewer, Date(), posts) }
        return posts
    }

    let liveReplies = LiveReplies()
    let friendActivity = FriendActivityCache()
    /// Bumped whenever auth state changes so dependent views can reload.
    private(set) var generation = 0 { didSet { friendActivity.clear() } }
    /// Remembered accounts, most recent first. Each entry starts an OAuth flow.
    private(set) var savedLogins: [SavedLogin] = []
    /// A session the server ended that couldn't be renewed silently. Sign-in opens by itself to
    /// offer continuing as this account.
    var endedSession: SavedLogin?
    /// Refreshes in flight, one per account.
    @ObservationIgnored private var refreshing: [String: Task<Void, Error>] = [:]

    var active: Account? { accounts.first { $0.did == activeDid } }
    var isLoggedIn: Bool { active != nil }

    /// Refreshes the on-disk session backup — the copy that survives an update install
    /// the new signing can't read the Keychain of. Every account change already saves;
    /// this belt-and-braces pass at launch and background makes sure the file exists and
    /// is current even if the app never rotated a token this session.
    func syncVault() {
        guard !KeychainStore.readFromSharedGroup else { return }
        guard !accounts.isEmpty else { return }
        SessionBackup.write(accounts: accounts, activeDid: activeDid)
    }

    init() {
        let loaded = KeychainStore.load()
        accounts = loaded
        let backupDid = SessionBackup.read()?.activeDid
        let saved = UserDefaults.standard.string(forKey: "activeDid") ?? backupDid
        activeDid = loaded.contains { $0.did == saved } ? saved : loaded.first?.did
        forum = activeDid.map { ForumWatch(account: $0) }
        if let activeDid { SessionBackup.write(activeDid: activeDid) }
        guard !KeychainStore.readFromSharedGroup else { return }
        var logins = KeychainStore.loadLogins()
        // Accounts signed in before this build remembered logins.
        let unremembered = loaded.filter { account in !logins.contains { $0.did == account.did } }
        if !unremembered.isEmpty {
            logins += unremembered.map(SavedLogin.init(account:))
            KeychainStore.saveLogins(logins)
        }
        savedLogins = logins
    }

    /// Transport for the active account's PDS (authed), or the public AppView (guest).
    ///
    /// `atproto-accept-labelers` tells the AppView which moderation services this client
    /// honours; without it, labels from anything but Bluesky's own labeler never arrive.
    var transport: XRPCTransport {
        let headers = ["atproto-accept-labelers": Moderation.acceptLabelersHeader]
        if let a = active { return XRPCTransport(service: a.pds, auth: a.transportAuth, headers: headers) }
        return XRPCTransport(service: publicAppView, headers: headers)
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
        account.refreshedAt = Date()
        store(account)
        remember(account)
    }

    /// Hosted email sign-in uses the existing bearer refresh and sign-out paths.
    /// The password and code belong only to this request, never to a saved account.
    func signInWithEmail(_ email: String, password: String, code: String) async throws {
        let request = try HostedEmailLogin.request(email: email, password: password, code: code)
        let version = generation
        let config = URLSessionConfiguration.ephemeral
        config.urlCredentialStorage = nil
        config.httpCookieStorage = nil
        config.urlCache = nil
        let client = URLSession(configuration: config)
        defer { client.invalidateAndCancel() }
        let (data, response) = try await client.data(for: request, delegate: ATOAuth.NoRedirects.shared)
        try HostedEmailLogin.check(response, data: data)
        let result = try JSONDecoder().decode(SessionResponse.self, from: data)
        guard result.did.hasPrefix("did:"), !result.handle.isEmpty, !result.accessJwt.isEmpty,
              !result.refreshJwt.isEmpty, result.active != false else { throw HostedEmailLogin.Failure.unavailable }
        let pds = BskyAPI.pdsEndpoint(result.didDoc, did: result.did) ?? defaultPDS
        guard let host = pds.host?.lowercased(), pds.port == nil || pds.port == 443,
              host == "bsky.social" || host.hasSuffix(".bsky.network") || host.hasSuffix(".bsky.social")
        else { throw HostedEmailLogin.Failure.unavailable }
        try Task.checkCancellation()
        guard version == generation else { throw CancellationError() }
        let account = Account(did: result.did, handle: result.handle, pds: pds,
                              accessJwt: result.accessJwt, refreshJwt: result.refreshJwt, refreshedAt: Date())
        store(account)
        remember(account)
    }

    // MARK: Account storage and bearer session responses

    struct SessionResponse: Decodable {
        var did: String
        var handle: String
        var accessJwt: String
        var refreshJwt: String
        var didDoc: JSONValue?
        var active: Bool?
    }

    /// Adds or replaces an account, makes it the active one and saves.
    private func store(_ account: Account) {
        accounts.removeAll { $0.did == account.did }
        accounts.append(account)
        setActive(account.did)
        KeychainStore.save(accounts)
        if endedSession?.did == account.did { endedSession = nil }
    }

    // MARK: Account creation

    /// `com.atproto.server.describeServer` — what a PDS needs before it will make an account.
    struct ServerDescription: Decodable, Sendable {
        var did: String?
        var availableUserDomains: [String]?
        var inviteCodeRequired: Bool?
        var phoneVerificationRequired: Bool?
        var links: Links?

        struct Links: Decodable, Sendable {
            var privacyPolicy: String?
            var termsOfService: String?
        }
    }

    func describeServer(_ service: URL) async throws -> ServerDescription {
        try await XRPCTransport(service: service).get("com.atproto.server.describeServer")
    }

    /// Creates an account on `service` and signs into it. Hosts that gate signup behind a
    /// captcha (bsky.social does) reject this — the caller falls back to their web signup.
    func createAccount(service: URL, email: String, handle: String,
                       password: String, inviteCode: String?) async throws {
        struct In: Encodable {
            var email: String
            var handle: String
            var password: String
            var inviteCode: String?
        }
        let t = XRPCTransport(service: service)
        let res: SessionResponse = try await t.post(
            "com.atproto.server.createAccount",
            input: In(email: email.trimmingCharacters(in: .whitespaces),
                      handle: handle.trimmingCharacters(in: .whitespaces),
                      password: password,
                      inviteCode: inviteCode?.isEmpty == true ? nil : inviteCode))
        let pds = BskyAPI.pdsEndpoint(res.didDoc, did: res.did) ?? service
        let account = Account(did: res.did, handle: res.handle, pds: pds,
                              accessJwt: res.accessJwt, refreshJwt: res.refreshJwt, refreshedAt: Date())
        store(account)
        remember(account)
    }

    /// The account that was active before the last switch — what double-tapping the Profile tab
    /// goes back to.
    private(set) var previousDid: String? = UserDefaults.standard.string(forKey: "previousActiveDid")

    /// The account to switch back to, if it's still signed in.
    var previousAccount: Account? {
        accounts.first { $0.did == previousDid && $0.did != activeDid }
    }

    func setActive(_ did: String?) {
        if let current = activeDid, current != did {
            previousDid = current
            UserDefaults.standard.set(current, forKey: "previousActiveDid")
        }
        if did != activeDid {
            notificationReads = NotificationReads()
            sampleRequest?.task.cancel()
            sampleRequest = nil
            sample = nil
            forum?.invalidate()
            forum = did.map { ForumWatch(account: $0) }
        }
        if activeDid != did { liveReplies.clear() }
        activeDid = did
        UserDefaults.standard.set(did, forKey: "activeDid")
        if let did {
            SessionBackup.write(activeDid: did)
        } else {
            SessionBackup.write(clearActiveDid: true)
        }
        generation += 1
    }

    /// Signing out keeps the account in the picker until the reader forgets it.
    func logout(did: String) async {
        if let a = accounts.first(where: { $0.did == did }), !a.isOAuth {
            // Bearer sessions are revoked server-side. OAuth tokens are simply
            // discarded (they're DPoP-bound to a key that dies with this Keychain entry).
            let t = XRPCTransport(service: a.pds, accessToken: a.refreshJwt)
            _ = try? await t.post("com.atproto.server.deleteSession", as: EmptyResponse.self)
        }
        accounts.removeAll { $0.did == did }
        KeychainStore.save(accounts)
        if activeDid == did { setActive(accounts.first?.did) } else { generation += 1 }
    }

    // MARK: Remembered logins

    private func remember(_ account: Account) {
        guard !KeychainStore.readFromSharedGroup else { return }
        let previous = savedLogins.first { $0.did == account.did }
        var login = SavedLogin(account: account)
        login.avatar = account.avatar ?? previous?.avatar
        savedLogins.removeAll { $0.did == account.did }
        savedLogins.insert(login, at: 0)
        KeychainStore.saveLogins(savedLogins)
    }

    /// Removes an account from this device's login screen.
    func forgetLogin(did: String) {
        savedLogins.removeAll { $0.did == did }
        if endedSession?.did == did { endedSession = nil }
        KeychainStore.saveLogins(savedLogins)
    }

    func forgetAllLogins() {
        savedLogins = []
        endedSession = nil
        KeychainStore.saveLogins([])
    }

    // MARK: Token refresh

    /// One refresh per account at a time.
    ///
    /// Refresh tokens are single-use. When the app woke up with an expired access token — after
    /// an update, or a few days away — every request it fired at once refreshed with the same
    /// token, the server saw that token replayed, and ended the session. Everyone now waits on
    /// the one refresh that's already running.
    func refresh(did: String) async throws {
        if let running = refreshing[did] { return try await running.value }
        // Clear the registry only when *this* refresh finishes — not when a waiter cancels.
        // An early `defer` here used to drop the entry while the token exchange was still
        // in flight, so a second refresh could replay the same single-use JWT and sign out.
        let task = Task { @MainActor in
            defer { refreshing[did] = nil }
            try await performRefresh(did: did)
        }
        refreshing[did] = task
        try await task.value
    }

    private func performRefresh(did: String) async throws {
        guard let a = accounts.first(where: { $0.did == did }) else { return }
        if adoptNewerSharedTokens(for: a) { return }
        let updated: Account
        do {
            if a.isOAuth {
                updated = try await ATOAuth.refresh(account: a, config: .production)
            } else {
                let t = XRPCTransport(service: a.pds, accessToken: a.refreshJwt)
                let res: SessionResponse = try await t.post("com.atproto.server.refreshSession")
                guard res.did == did else { throw ATOAuth.OAuthError.identityMismatch }
                var next = a
                next.accessJwt = res.accessJwt
                next.refreshJwt = res.refreshJwt
                next.handle = res.handle
                updated = next
            }
        } catch where Self.sessionIsGone(error) {
            // A new login or an extension refresh may have completed during the exchange.
            guard accounts.contains(where: { $0.did == did && $0.refreshJwt == a.refreshJwt }),
                  !adoptNewerSharedTokens(for: a) else { return }
            try endSession(account: a)
        }
        guard let i = accounts.firstIndex(where: { $0.did == did && $0.refreshJwt == a.refreshJwt }) else { return }
        var saved = updated
        saved.avatar = accounts[i].avatar
        saved.refreshedAt = Date()
        accounts[i] = saved
        KeychainStore.save(accounts)
        generation += 1
    }

    /// The share extension signs in from its own copy of the accounts and refreshes it there. If
    /// it rotated the tokens after the app last did, the app's refresh token is already spent and
    /// replaying it would end the session — so take the extension's newer copy instead.
    private func adoptNewerSharedTokens(for account: Account) -> Bool {
        guard let shared = KeychainStore.loadShared().first(where: { $0.did == account.did }),
              account.canAdoptRotation(from: shared),
              let i = accounts.firstIndex(where: { $0.did == account.did }) else { return false }
        accounts[i].accessJwt = shared.accessJwt
        accounts[i].refreshJwt = shared.refreshJwt
        accounts[i].refreshedAt = shared.refreshedAt
        if !KeychainStore.readFromSharedGroup { KeychainStore.save(accounts) }
        generation += 1
        return true
    }

    /// The server turned down the refresh token itself — expired, revoked or replayed. Anything
    /// else (offline, a timeout, a server error) leaves the session alone to try again later.
    private static func sessionIsGone(_ error: Error) -> Bool {
        if let e = error as? ATOAuth.OAuthError, case .invalidGrant = e { return true }
        guard let e = error as? XRPCError else { return false }
        return e.status == 401 || (e.status == 400 && ["ExpiredToken", "InvalidToken", "AuthenticationRequired"].contains(e.code ?? ""))
    }

    /// Called only after the failed refresh is confirmed to belong to this session.
    private func endSession(account: Account) throws -> Never {
        let did = account.did
        let login = savedLogins.first { $0.did == did } ?? SavedLogin(account: account)
        accounts.removeAll { $0.did == did }
        KeychainStore.save(accounts)
        if activeDid == did { setActive(accounts.first?.did) } else { generation += 1 }
        endedSession = login
        throw XRPCError(status: 401, code: "SessionEnded",
                        message: "Your session ended. Sign in again to keep going.")
    }

    /// Runs a request; on an expired token refreshes the session once and retries.
    func withAuthRetry<T: Sendable>(_ op: @Sendable (XRPCTransport) async throws -> T) async throws -> T {
        let t = transport
        let originalDid = active?.did
        let token = active?.accessJwt
        do {
            return try await op(t)
        } catch let e as XRPCError where e.isExpiredToken || e.status == 401 {
            guard let did = originalDid, active?.did == did else { throw e }
            // Another request may already have refreshed while this one was out.
            if active?.accessJwt == token { try await refresh(did: did) }
            guard active?.did == did else { throw e }
            return try await op(transport)
        }
    }

    /// Same, for the chat proxy transport.
    func withChatRetry<T: Sendable>(_ op: @Sendable (XRPCTransport) async throws -> T) async throws -> T {
        guard let t = chatTransport else { throw XRPCError(status: 401, code: "AuthRequired", message: "Sign in to use chat") }
        let originalDid = active?.did
        let token = active?.accessJwt
        do {
            return try await op(t)
        } catch let e as XRPCError where e.isExpiredToken || e.status == 401 {
            guard let did = originalDid, active?.did == did else { throw e }
            if active?.accessJwt == token { try await refresh(did: did) }
            guard active?.did == did, let t2 = chatTransport else { throw e }
            return try await op(t2)
        }
    }
}

/// A mutual (follow each other) who liked or reposted the post you're looking at.
struct FriendEngagement: Identifiable, Hashable, Sendable {
    enum Kind: Hashable, Sendable { case like, repost }

    var profile: ProfileViewBasic
    var kind: Kind
    var id: String { "\(profile.did)-\(kind == .like ? "like" : "repost")" }
}

/// Only the displayed mutuals are kept in memory, never the two source
/// pages. Clear on an account change and expire after a quick swipe back.
@MainActor
final class FriendActivityCache {
    struct Key: Hashable {
        let uri, cid: String
        let likes, reposts: Int?
        let generation: Int
    }

    private var results: [Key: (until: ContinuousClock.Instant, friends: [FriendEngagement])] = [:]

    private(set) var revision: UInt = 0
    func clear() {
        revision &+= 1
        results.removeAll()
    }

    func value(_ key: Key, now: ContinuousClock.Instant = .now) -> [FriendEngagement]? {
        guard let result = results[key], now < result.until else { results[key] = nil; return nil }
        return result.friends
    }

    func record(_ key: Key, friends: [FriendEngagement], now: ContinuousClock.Instant = .now) {
        if results.count >= 32 {
            results = results.filter { $0.value.until > now && $0.key.generation == key.generation }
            if results.count >= 32, let first = results.min(by: { $0.value.until < $1.value.until }) {
                results[first.key] = nil
            }
        }
        results[key] = (now + .seconds(30), friends)
    }
}
