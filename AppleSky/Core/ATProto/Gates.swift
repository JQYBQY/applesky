import Foundation

/// Who is allowed to reply to a post (`app.bsky.feed.threadgate`) and whether it can be
/// quoted (`app.bsky.feed.postgate`). Both records use the post's own rkey, so they can be
/// written straight after the post without another round trip to find it.
struct ReplyGate: Equatable, Sendable {
    /// No threadgate record at all — the default, anyone may reply.
    var everybody = true
    var mentioned = false
    var following = false
    var followers = false
    /// at-uris of `app.bsky.graph.list` records whose members may reply.
    var lists: [String] = []
    /// Nobody at all: a threadgate with an empty allow list.
    var nobody: Bool { !everybody && !mentioned && !following && !followers && lists.isEmpty }

    var summary: String {
        if everybody { return "Everybody" }
        if nobody { return "Nobody" }
        var parts: [String] = []
        if mentioned { parts.append("mentioned") }
        if following { parts.append("followed") }
        if followers { parts.append("followers") }
        if !lists.isEmpty { parts.append(lists.count == 1 ? "1 list" : "\(lists.count) lists") }
        return parts.joined(separator: " + ").capitalizedFirst
    }

    var allowRules: [JSONValue] {
        var rules: [JSONValue] = []
        if mentioned { rules.append(.object(["$type": .string("app.bsky.feed.threadgate#mentionRule")])) }
        if following { rules.append(.object(["$type": .string("app.bsky.feed.threadgate#followingRule")])) }
        if followers { rules.append(.object(["$type": .string("app.bsky.feed.threadgate#followerRule")])) }
        for uri in lists {
            rules.append(.object(["$type": .string("app.bsky.feed.threadgate#listRule"),
                                  "list": .string(uri)]))
        }
        return rules
    }

    /// Decodes an existing threadgate record so the thread screen can show current settings.
    init(record: JSONValue?) {
        guard let allow = record?["allow"]?.arrayValue else { self = ReplyGate(); return }
        everybody = false
        for rule in allow {
            switch rule["$type"]?.stringValue ?? "" {
            case let t where t.hasSuffix("#mentionRule"): mentioned = true
            case let t where t.hasSuffix("#followingRule"): following = true
            case let t where t.hasSuffix("#followerRule"): followers = true
            case let t where t.hasSuffix("#listRule"):
                if let uri = rule["list"]?.stringValue { lists.append(uri) }
            default: break
            }
        }
    }

    init() {}
}

extension BskyAPI {
    /// Writes (or clears) the threadgate for a post. `nil` gate removes the record.
    static func setThreadgate(_ t: XRPCTransport, did: String, postUri: String, gate: ReplyGate?) async throws {
        guard let at = ATUri(postUri) else { return }
        guard let gate, !gate.everybody else {
            try? await deleteRecord(t, repo: did, collection: "app.bsky.feed.threadgate", rkey: at.rkey)
            return
        }
        let record: JSONValue = .object([
            "$type": .string("app.bsky.feed.threadgate"),
            "post": .string(postUri),
            "createdAt": .string(isoNow()),
            "allow": .array(gate.allowRules),
        ])
        _ = try await putRecord(t, repo: did, collection: "app.bsky.feed.threadgate",
                                rkey: at.rkey, record: record)
    }

    /// Disables or re-enables quote posts for one of your posts.
    static func setQuotesDisabled(_ t: XRPCTransport, did: String, postUri: String, disabled: Bool) async throws {
        guard let at = ATUri(postUri) else { return }
        guard disabled else {
            try? await deleteRecord(t, repo: did, collection: "app.bsky.feed.postgate", rkey: at.rkey)
            return
        }
        let record: JSONValue = .object([
            "$type": .string("app.bsky.feed.postgate"),
            "post": .string(postUri),
            "createdAt": .string(isoNow()),
            "embeddingRules": .array([.object(["$type": .string("app.bsky.feed.postgate#disableRule")])]),
        ])
        _ = try await putRecord(t, repo: did, collection: "app.bsky.feed.postgate",
                                rkey: at.rkey, record: record)
    }

    /// Reads back an existing threadgate (for editing an already-posted thread).
    static func threadgate(_ t: XRPCTransport, did: String, postUri: String) async -> ReplyGate? {
        guard let at = ATUri(postUri) else { return nil }
        struct R: Decodable { var value: JSONValue? }
        guard let r: R = try? await t.get("com.atproto.repo.getRecord",
                                          params: ["repo": did, "collection": "app.bsky.feed.threadgate",
                                                   "rkey": at.rkey]) else { return nil }
        return ReplyGate(record: r.value)
    }
}

extension String {
    var capitalizedFirst: String {
        guard let f = first else { return self }
        return f.uppercased() + dropFirst()
    }
}

// MARK: - Hidden replies & detached quotes

extension BskyAPI {
    /// The whole threadgate record, so hidden replies survive an edit to the allow rules
    /// (and vice versa) — both live in one record keyed by the root post's rkey.
    struct ThreadgateRecord: Sendable {
        var gate = ReplyGate()
        var hiddenReplies: [String] = []
    }

    static func threadgateRecord(_ t: XRPCTransport, did: String, postUri: String) async -> ThreadgateRecord {
        guard let at = ATUri(postUri) else { return ThreadgateRecord() }
        struct R: Decodable { var value: JSONValue? }
        guard let r: R = try? await t.get("com.atproto.repo.getRecord",
                                          params: ["repo": did, "collection": "app.bsky.feed.threadgate",
                                                   "rkey": at.rkey]) else { return ThreadgateRecord() }
        return ThreadgateRecord(
            gate: ReplyGate(record: r.value),
            hiddenReplies: r.value?["hiddenReplies"]?.arrayValue?.compactMap(\.stringValue) ?? [])
    }

    private static func writeThreadgate(_ t: XRPCTransport, did: String, postUri: String,
                                        record: ThreadgateRecord) async throws {
        guard let at = ATUri(postUri) else { return }
        // Neither half set means there's nothing to keep — drop the record entirely.
        if record.gate.everybody && record.hiddenReplies.isEmpty {
            try? await deleteRecord(t, repo: did, collection: "app.bsky.feed.threadgate", rkey: at.rkey)
            return
        }
        var body: [String: JSONValue] = [
            "$type": .string("app.bsky.feed.threadgate"),
            "post": .string(postUri),
            "createdAt": .string(isoNow()),
        ]
        if !record.gate.everybody { body["allow"] = .array(record.gate.allowRules) }
        if !record.hiddenReplies.isEmpty {
            body["hiddenReplies"] = .array(record.hiddenReplies.map { .string($0) })
        }
        _ = try await putRecord(t, repo: did, collection: "app.bsky.feed.threadgate",
                                rkey: at.rkey, record: .object(body))
    }

    /// Hides (or unhides) one reply in a thread you started. Capped at 300 by the lexicon.
    static func setReplyHidden(_ t: XRPCTransport, did: String, rootUri: String,
                               replyUri: String, hidden: Bool) async throws {
        var record = await threadgateRecord(t, did: did, postUri: rootUri)
        record.hiddenReplies.removeAll { $0 == replyUri }
        if hidden { record.hiddenReplies.append(replyUri) }
        record.hiddenReplies = Array(record.hiddenReplies.suffix(300))
        try await writeThreadgate(t, did: did, postUri: rootUri, record: record)
    }

    /// Detaches one quote post from your post — the quote stays up, but stops showing your
    /// post inside it. Separate from disabling quotes, which only stops *new* ones.
    static func setQuoteDetached(_ t: XRPCTransport, did: String, postUri: String,
                                 quoteUri: String, detached: Bool) async throws {
        guard let at = ATUri(postUri) else { return }
        struct R: Decodable { var value: JSONValue? }
        let existing: R? = try? await t.get("com.atproto.repo.getRecord",
                                            params: ["repo": did, "collection": "app.bsky.feed.postgate",
                                                     "rkey": at.rkey])
        var detachedUris = existing?.value?["detachedEmbeddingUris"]?.arrayValue?.compactMap(\.stringValue) ?? []
        let rules = existing?.value?["embeddingRules"]?.arrayValue ?? []
        detachedUris.removeAll { $0 == quoteUri }
        if detached { detachedUris.append(quoteUri) }
        detachedUris = Array(detachedUris.suffix(50))

        if detachedUris.isEmpty && rules.isEmpty {
            try? await deleteRecord(t, repo: did, collection: "app.bsky.feed.postgate", rkey: at.rkey)
            return
        }
        var body: [String: JSONValue] = [
            "$type": .string("app.bsky.feed.postgate"),
            "post": .string(postUri),
            "createdAt": .string(isoNow()),
        ]
        if !detachedUris.isEmpty { body["detachedEmbeddingUris"] = .array(detachedUris.map { .string($0) }) }
        if !rules.isEmpty { body["embeddingRules"] = .array(rules) }
        _ = try await putRecord(t, repo: did, collection: "app.bsky.feed.postgate",
                                rkey: at.rkey, record: .object(body))
    }
}

// MARK: - Known followers, pinning, thread sorting

extension BskyAPI {
    struct KnownFollowers: Decodable, Sendable {
        var subject: ProfileViewBasic?
        var followers: [ProfileViewBasic]
        var cursor: String?
    }

    /// "Followed by X, Y and 3 others" — people you follow who also follow this account.
    static func knownFollowers(_ t: XRPCTransport, actor: String, limit: Int = 6) async throws -> KnownFollowers {
        try await t.get("app.bsky.graph.getKnownFollowers",
                        params: ["actor": actor, "limit": String(limit)])
    }

    /// Pinning writes a strongRef into your own profile record, so it has to merge with
    /// whatever else is already in there rather than overwrite it.
    static func setPinnedPost(_ t: XRPCTransport, did: String, post: StrongRef?) async throws {
        struct R: Decodable { var value: JSONValue? }
        let existing: R? = try? await t.get("com.atproto.repo.getRecord",
                                            params: ["repo": did, "collection": "app.bsky.actor.profile",
                                                     "rkey": "self"])
        var record = existing?.value?.objectValue ?? ["$type": .string("app.bsky.actor.profile")]
        record["$type"] = .string("app.bsky.actor.profile")
        if let post {
            record["pinnedPost"] = .object(["uri": .string(post.uri), "cid": .string(post.cid)])
        } else {
            record.removeValue(forKey: "pinnedPost")
        }
        _ = try await putRecord(t, repo: did, collection: "app.bsky.actor.profile",
                                rkey: "self", record: .object(record))
    }
}

/// How replies in a thread are ordered (`app.bsky.actor.defs#threadViewPref`), stored in
/// Bluesky preferences so it follows the account between clients.
enum ThreadSort: String, CaseIterable, Sendable {
    case hotness, mostLikes = "most-likes", newest, oldest, random

    /// Use Settings order in the comments menu, except for the Settings-only random option.
    static let commentSorts = allCases.filter { $0 != .random }

    /// Keep the server order intact unless the reader chose an explicit sort.
    func ordered(_ nodes: [ThreadView]) -> [ThreadView] {
        guard nodes.count > 1 else { return nodes }
        switch self {
        case .oldest:
            return nodes.sorted { ($0.post?.indexedAt ?? "") < ($1.post?.indexedAt ?? "") }
        case .newest:
            return nodes.sorted { ($0.post?.indexedAt ?? "") > ($1.post?.indexedAt ?? "") }
        case .mostLikes:
            return nodes.sorted { ($0.post?.likeCount ?? 0) > ($1.post?.likeCount ?? 0) }
        case .random:
            return nodes.shuffled()
        case .hotness:
            return nodes
        }
    }

    var label: String {
        switch self {
        case .hotness: "For You"
        case .oldest: "Oldest first"
        case .newest: "Newest first"
        case .mostLikes: "Most liked"
        case .random: "Random"
        }
    }

    /// The name on the comment section's sort button.
    var shortLabel: String {
        switch self {
        case .hotness: label
        case .oldest: "Oldest"
        case .newest: "Newest"
        case .mostLikes: label
        case .random: "Random"
        }
    }

    var icon: String {
        switch self {
        case .hotness: "list.bullet"
        case .oldest: "clock.arrow.circlepath"
        case .newest: "clock"
        case .mostLikes: "heart"
        case .random: "shuffle"
        }
    }
}
