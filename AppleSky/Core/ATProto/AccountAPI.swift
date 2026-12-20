import Foundation

/// Account-level operations that live on the PDS rather than the AppView: your handle, your
/// email, app passwords, and the two ways to stop having an account.
extension BskyAPI {

    // MARK: Handle

    /// Handles must be available *and* resolvable — a domain handle only works once its
    /// DNS/well-known record points back at your DID.
    static func updateHandle(_ t: XRPCTransport, handle: String) async throws {
        struct In: Encodable { var handle: String }
        _ = try await t.post("com.atproto.identity.updateHandle",
                             input: In(handle: handle.trimmingCharacters(in: .whitespaces)),
                             as: EmptyResponse.self)
    }

    // MARK: Email

    struct EmailUpdateRequirement: Decodable, Sendable {
        /// True when the PDS wants a token mailed to the *old* address first.
        var tokenRequired: Bool?
    }

    static func requestEmailUpdate(_ t: XRPCTransport) async throws -> EmailUpdateRequirement {
        try await t.post("com.atproto.server.requestEmailUpdate")
    }

    static func updateEmail(_ t: XRPCTransport, email: String, token: String?) async throws {
        struct In: Encodable { var email: String; var token: String? }
        _ = try await t.post("com.atproto.server.updateEmail",
                             input: In(email: email.trimmingCharacters(in: .whitespaces),
                                       token: (token?.isEmpty ?? true) ? nil : token),
                             as: EmptyResponse.self)
    }

    static func requestEmailConfirmation(_ t: XRPCTransport) async throws {
        _ = try await t.post("com.atproto.server.requestEmailConfirmation", as: EmptyResponse.self)
    }

    // MARK: App passwords

    struct AppPassword: Decodable, Hashable, Identifiable, Sendable {
        var name: String
        var createdAt: String?
        var privileged: Bool?
        var id: String { name }
    }

    /// Only returned once, at creation — the PDS never shows the secret again.
    struct CreatedAppPassword: Decodable, Sendable {
        var name: String
        var password: String
        var createdAt: String?
    }

    static func appPasswords(_ t: XRPCTransport) async throws -> [AppPassword] {
        struct R: Decodable { var passwords: [AppPassword] }
        let r: R = try await t.get("com.atproto.server.listAppPasswords")
        return r.passwords
    }

    static func createAppPassword(_ t: XRPCTransport, name: String,
                                  privileged: Bool = false) async throws -> CreatedAppPassword {
        struct In: Encodable { var name: String; var privileged: Bool }
        return try await t.post("com.atproto.server.createAppPassword",
                                input: In(name: name, privileged: privileged))
    }

    static func revokeAppPassword(_ t: XRPCTransport, name: String) async throws {
        struct In: Encodable { var name: String }
        _ = try await t.post("com.atproto.server.revokeAppPassword", input: In(name: name),
                             as: EmptyResponse.self)
    }

    // MARK: Leaving

    /// Reversible: the account stops being served but the repo stays. `deleteAfter` lets the
    /// PDS schedule a real deletion.
    static func deactivateAccount(_ t: XRPCTransport, deleteAfter: String? = nil) async throws {
        struct In: Encodable { var deleteAfter: String? }
        _ = try await t.post("com.atproto.server.deactivateAccount", input: In(deleteAfter: deleteAfter),
                             as: EmptyResponse.self)
    }

    /// Deletion is two steps: the PDS emails a token, then the token plus the password
    /// authorises the irreversible part.
    static func requestAccountDelete(_ t: XRPCTransport) async throws {
        _ = try await t.post("com.atproto.server.requestAccountDelete", as: EmptyResponse.self)
    }

    static func deleteAccount(_ t: XRPCTransport, did: String, password: String, token: String) async throws {
        struct In: Encodable { var did: String; var password: String; var token: String }
        _ = try await t.post("com.atproto.server.deleteAccount",
                             input: In(did: did, password: password, token: token),
                             as: EmptyResponse.self)
    }

    // MARK: Export

    /// The whole repository as a CAR file — every post, like and follow you've ever written.
    static func exportRepo(_ t: XRPCTransport, did: String, to destination: URL) async throws {
        try await t.download("com.atproto.sync.getRepo", params: ["did": did], to: destination)
    }
}

/// `app.bsky.feed.searchPosts` ranking.
enum PostSearchSort: String, CaseIterable, Sendable, Hashable {
    case top, latest

    var label: String {
        switch self {
        case .latest: "Latest"
        case .top: "Top"
        }
    }
}

// MARK: - Thread view preference

extension BskyAPI {
    /// Reply ordering, read from and written to Bluesky preferences alongside everything else.
    static func replyOrder(in prefs: [JSONValue]) -> ThreadSort? {
        for p in prefs where p["$type"]?.stringValue == "app.bsky.actor.defs#threadViewPref" {
            if let raw = p["sort"]?.stringValue { return ThreadSort(rawValue: raw) }
        }
        return nil
    }

    static func setThreadSort(_ t: XRPCTransport, _ sort: ThreadSort) async throws {
        var prefs = try await preferences(t)
        prefs.removeAll { $0["$type"]?.stringValue == "app.bsky.actor.defs#threadViewPref" }
        prefs.append(.object([
            "$type": .string("app.bsky.actor.defs#threadViewPref"),
            "sort": .string(sort.rawValue),
        ]))
        try await putPreferences(t, preferences: prefs)
    }
}

extension SessionStore {
    func commentOrder() async -> ThreadSort? {
        guard let owner = forum, isLoggedIn else { return nil }
        if let raw = owner.recentOrder() { return ThreadSort(rawValue: raw) }
        let revision = owner.orderRevision
        guard let prefs = try? await forumPreferences(for: owner), forum === owner else { return nil }
        guard revision == owner.orderRevision else { return owner.recentOrder().flatMap(ThreadSort.init(rawValue:)) }
        let sort = BskyAPI.replyOrder(in: prefs) ?? .hotness
        owner.rememberOrder(sort.rawValue)
        return sort
    }

    func chooseCommentOrder(_ sort: ThreadSort) {
        guard let owner = forum, isLoggedIn else { return }
        owner.rememberOrder(sort.rawValue)
        let revision = owner.orderRevision
        Task {
            guard forum === owner, owner.orderRevision == revision else { return }
            do { try await withAuthRetry { try await BskyAPI.setThreadSort($0, sort) } }
            catch { if owner.orderRevision == revision { owner.rememberOrder(nil) } }
        }
    }
}
