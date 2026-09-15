import Foundation

/// Typed wrappers for every app.bsky / com.atproto / chat.bsky endpoint AppleSky uses.
/// All calls take a transport so they work for both the authed PDS and the public AppView.
enum BskyAPI {

    // MARK: Feeds

    struct FeedPage: Decodable, Sendable {
        var cursor: String?
        var feed: [FeedViewPost]
    }

    static func timeline(_ t: XRPCTransport, limit: Int = 30, cursor: String? = nil) async throws -> FeedPage {
        try await t.get("app.bsky.feed.getTimeline", params: ["limit": String(limit), "cursor": cursor])
    }

    static func feed(_ t: XRPCTransport, uri: String, limit: Int = 30, cursor: String? = nil) async throws -> FeedPage {
        try await t.get("app.bsky.feed.getFeed", params: ["feed": uri, "limit": String(limit), "cursor": cursor])
    }

    static func authorFeed(_ t: XRPCTransport, actor: String, filter: String? = nil,
                           limit: Int = 30, cursor: String? = nil) async throws -> FeedPage {
        try await t.get("app.bsky.feed.getAuthorFeed",
                        params: ["actor": actor, "filter": filter, "limit": String(limit), "cursor": cursor])
    }

    static func actorLikes(_ t: XRPCTransport, actor: String, limit: Int = 30, cursor: String? = nil) async throws -> FeedPage {
        try await t.get("app.bsky.feed.getActorLikes", params: ["actor": actor, "limit": String(limit), "cursor": cursor])
    }

    struct PostsResponse: Decodable, Sendable { var posts: [PostView] }

    /// Batched getPosts (max 25 URIs per request).
    static func posts(_ t: XRPCTransport, uris: [String]) async throws -> [PostView] {
        var out: [PostView] = []
        for chunk in stride(from: 0, to: uris.count, by: 25).map({ Array(uris[$0..<min($0 + 25, uris.count)]) }) {
            let res: PostsResponse = try await t.getWithRepeatedParam("app.bsky.feed.getPosts", name: "uris", values: chunk)
            out += res.posts
        }
        return out
    }

    struct ThreadResponse: Decodable, Sendable { var thread: ThreadView }

    /// The lexicon allows depth up to 1000. The old default of 10 quietly truncated any
    /// real conversation; the thread screen renders what it gets and offers "Continue
    /// thread" past its own visual limit.
    static func thread(_ t: XRPCTransport, uri: String, depth: Int = 40, parentHeight: Int = 80) async throws -> ThreadView {
        let res: ThreadResponse = try await t.get("app.bsky.feed.getPostThread",
                                                  params: ["uri": uri, "depth": String(depth), "parentHeight": String(parentHeight)])
        return res.thread
    }

    struct QuotesResponse: Decodable, Sendable { var cursor: String?; var posts: [PostView] }

    static func quotes(_ t: XRPCTransport, uri: String, cursor: String? = nil) async throws -> QuotesResponse {
        try await t.get("app.bsky.feed.getQuotes", params: ["uri": uri, "limit": "30", "cursor": cursor])
    }

    struct GeneratorResponse: Decodable, Sendable { var view: GeneratorView }

    static func feedGenerator(_ t: XRPCTransport, uri: String) async throws -> GeneratorView {
        let r: GeneratorResponse = try await t.get("app.bsky.feed.getFeedGenerator", params: ["feed": uri])
        return r.view
    }

    struct SuggestedFeedsResponse: Decodable, Sendable { var feeds: [GeneratorView] }

    static func suggestedFeeds(_ t: XRPCTransport, limit: Int = 8) async throws -> [GeneratorView] {
        let r: SuggestedFeedsResponse = try await t.get("app.bsky.feed.getSuggestedFeeds", params: ["limit": String(limit)])
        return r.feeds
    }

    static func actorFeeds(_ t: XRPCTransport, actor: String, limit: Int = 50) async throws -> [GeneratorView] {
        struct R: Decodable { var feeds: [GeneratorView] }
        let r: R = try await t.get("app.bsky.feed.getActorFeeds", params: ["actor": actor, "limit": String(limit)])
        return r.feeds
    }

    /// "Show more/less like this" — best-effort, ignored by feeds that don't accept interactions.
    static func sendInteractions(_ t: XRPCTransport, interactions: [[String: String]]) async {
        struct In: Encodable { var interactions: [[String: String]] }
        _ = try? await t.post("app.bsky.feed.sendInteractions", input: In(interactions: interactions), as: EmptyResponse.self)
    }

    // MARK: Search

    struct ActorSearchResponse: Decodable, Sendable { var actors: [ProfileViewBasic] }

    static func searchActorsTypeahead(_ t: XRPCTransport, q: String, limit: Int = 10) async throws -> [ProfileViewBasic] {
        let r: ActorSearchResponse = try await t.get("app.bsky.actor.searchActorsTypeahead", params: ["q": q, "limit": String(limit)])
        return r.actors
    }

    struct PostSearchResponse: Decodable, Sendable { var cursor: String?; var posts: [PostView] }

    static func searchPosts(_ t: XRPCTransport, q: String, tag: String? = nil, sort: String = "latest",
                            limit: Int = 25, cursor: String? = nil) async throws -> PostSearchResponse {
        try await t.get("app.bsky.feed.searchPosts",
                        params: ["q": q, "tag": tag, "sort": sort, "limit": String(limit), "cursor": cursor])
    }

    // MARK: Profiles & graph

    static func profile(_ t: XRPCTransport, actor: String) async throws -> ProfileViewDetailed {
        try await t.get("app.bsky.actor.getProfile", params: ["actor": actor])
    }

    struct FollowsResponse: Decodable, Sendable { var cursor: String?; var follows: [ProfileViewBasic] }
    struct FollowersResponse: Decodable, Sendable { var cursor: String?; var followers: [ProfileViewBasic] }

    static func follows(_ t: XRPCTransport, actor: String, cursor: String? = nil) async throws -> FollowsResponse {
        try await t.get("app.bsky.graph.getFollows", params: ["actor": actor, "limit": "50", "cursor": cursor])
    }

    static func followers(_ t: XRPCTransport, actor: String, cursor: String? = nil) async throws -> FollowersResponse {
        try await t.get("app.bsky.graph.getFollowers", params: ["actor": actor, "limit": "50", "cursor": cursor])
    }

    struct SuggestionsResponse: Decodable, Sendable { var actors: [ProfileViewBasic] }

    static func suggestedFollows(_ t: XRPCTransport, forActor actor: String? = nil) async throws -> [ProfileViewBasic] {
        if let actor {
            struct R: Decodable { var suggestions: [ProfileViewBasic] }
            let r: R = try await t.get("app.bsky.graph.getSuggestedFollowsByActor", params: ["actor": actor])
            return r.suggestions
        }
        let r: SuggestionsResponse = try await t.get("app.bsky.actor.getSuggestions", params: ["limit": "12"])
        return r.actors
    }

    static func muteActor(_ t: XRPCTransport, actor: String) async throws {
        struct In: Encodable { var actor: String }
        _ = try await t.post("app.bsky.graph.muteActor", input: In(actor: actor), as: EmptyResponse.self)
    }

    static func unmuteActor(_ t: XRPCTransport, actor: String) async throws {
        struct In: Encodable { var actor: String }
        _ = try await t.post("app.bsky.graph.unmuteActor", input: In(actor: actor), as: EmptyResponse.self)
    }

    static func muteThread(_ t: XRPCTransport, root: String) async throws {
        struct In: Encodable { var root: String }
        _ = try await t.post("app.bsky.graph.muteThread", input: In(root: root), as: EmptyResponse.self)
    }

    struct BlocksResponse: Decodable, Sendable { var cursor: String?; var blocks: [ProfileViewBasic] }
    struct MutesResponse: Decodable, Sendable { var cursor: String?; var mutes: [ProfileViewBasic] }

    static func blockedAccounts(_ t: XRPCTransport, cursor: String? = nil) async throws -> BlocksResponse {
        try await t.get("app.bsky.graph.getBlocks", params: ["limit": "50", "cursor": cursor])
    }

    static func mutedAccounts(_ t: XRPCTransport, cursor: String? = nil) async throws -> MutesResponse {
        try await t.get("app.bsky.graph.getMutes", params: ["limit": "50", "cursor": cursor])
    }

    // MARK: Records (like, repost, follow, block, post, custom lexicons)

    struct CreateRecordResponse: Decodable, Sendable { var uri: String; var cid: String }

    static func createRecord(_ t: XRPCTransport, repo: String, collection: String,
                             record: JSONValue, rkey: String? = nil) async throws -> CreateRecordResponse {
        struct In: Encodable {
            var repo: String; var collection: String; var record: JSONValue
            var rkey: String?; var validate: Bool?
        }
        return try await t.post("com.atproto.repo.createRecord",
                                input: In(repo: repo, collection: collection, record: record,
                                          rkey: rkey, validate: collection.hasPrefix("app.bsky") ? nil : false))
    }

    static func putRecord(_ t: XRPCTransport, repo: String, collection: String, rkey: String,
                          record: JSONValue) async throws -> CreateRecordResponse {
        struct In: Encodable {
            var repo: String; var collection: String; var rkey: String
            var record: JSONValue; var validate: Bool
        }
        return try await t.post("com.atproto.repo.putRecord",
                                input: In(repo: repo, collection: collection, rkey: rkey, record: record, validate: false))
    }

    static func deleteRecord(_ t: XRPCTransport, repo: String, collection: String, rkey: String) async throws {
        struct In: Encodable { var repo: String; var collection: String; var rkey: String }
        _ = try await t.post("com.atproto.repo.deleteRecord",
                             input: In(repo: repo, collection: collection, rkey: rkey), as: EmptyResponse.self)
    }

    struct ListRecordsResponse: Decodable, Sendable {
        var cursor: String?
        var records: [RecordEntry]
        struct RecordEntry: Decodable, Sendable { var uri: String; var cid: String; var value: JSONValue }
    }

    static func listRecords(_ t: XRPCTransport, repo: String, collection: String,
                            limit: Int = 100, cursor: String? = nil) async throws -> ListRecordsResponse {
        try await t.get("com.atproto.repo.listRecords",
                        params: ["repo": repo, "collection": collection, "limit": String(limit), "cursor": cursor])
    }

    static func like(_ t: XRPCTransport, did: String, uri: String, cid: String) async throws -> String {
        let record: JSONValue = .object([
            "$type": .string("app.bsky.feed.like"),
            "subject": .object(["uri": .string(uri), "cid": .string(cid)]),
            "createdAt": .string(isoNow()),
        ])
        return try await createRecord(t, repo: did, collection: "app.bsky.feed.like", record: record).uri
    }

    static func repost(_ t: XRPCTransport, did: String, uri: String, cid: String) async throws -> String {
        let record: JSONValue = .object([
            "$type": .string("app.bsky.feed.repost"),
            "subject": .object(["uri": .string(uri), "cid": .string(cid)]),
            "createdAt": .string(isoNow()),
        ])
        return try await createRecord(t, repo: did, collection: "app.bsky.feed.repost", record: record).uri
    }

    static func follow(_ t: XRPCTransport, did: String, subject: String) async throws -> String {
        let record: JSONValue = .object([
            "$type": .string("app.bsky.graph.follow"),
            "subject": .string(subject),
            "createdAt": .string(isoNow()),
        ])
        return try await createRecord(t, repo: did, collection: "app.bsky.graph.follow", record: record).uri
    }

    static func block(_ t: XRPCTransport, did: String, subject: String) async throws -> String {
        let record: JSONValue = .object([
            "$type": .string("app.bsky.graph.block"),
            "subject": .string(subject),
            "createdAt": .string(isoNow()),
        ])
        return try await createRecord(t, repo: did, collection: "app.bsky.graph.block", record: record).uri
    }

    /// Deletes any record by its at-uri (used for unlike, un-repost, unfollow, unblock).
    static func deleteRecord(_ t: XRPCTransport, atUri: String) async throws {
        guard let at = ATUri(atUri) else { throw XRPCError(status: 0, code: "BadUri", message: "Invalid record URI") }
        try await deleteRecord(t, repo: at.did, collection: at.collection, rkey: at.rkey)
    }

    // MARK: Reporting

    static func reportPost(_ t: XRPCTransport, uri: String, cid: String, reasonType: String) async throws {
        struct In: Encodable {
            var reasonType: String
            var subject: Subject
            struct Subject: Encodable {
                var type = "com.atproto.repo.strongRef"
                var uri: String
                var cid: String
                enum CodingKeys: String, CodingKey { case type = "$type"; case uri, cid }
            }
        }
        _ = try await t.post("com.atproto.moderation.createReport",
                             input: In(reasonType: reasonType, subject: .init(uri: uri, cid: cid)),
                             as: EmptyResponse.self)
    }

    // MARK: Blobs

    struct BlobResponse: Decodable, Sendable { var blob: JSONValue }

    static func uploadBlob(_ t: XRPCTransport, data: Data, mimeType: String) async throws -> JSONValue {
        let r: BlobResponse = try await t.upload("com.atproto.repo.uploadBlob", data: data, mimeType: mimeType)
        return r.blob
    }

    // MARK: Preferences

    struct PreferencesResponse: Decodable, Sendable { var preferences: [JSONValue] }

    static func preferences(_ t: XRPCTransport) async throws -> [JSONValue] {
        let r: PreferencesResponse = try await t.get("app.bsky.actor.getPreferences")
        return r.preferences
    }

    static func putPreferences(_ t: XRPCTransport, preferences: [JSONValue]) async throws {
        struct In: Encodable { var preferences: [JSONValue] }
        _ = try await t.post("app.bsky.actor.putPreferences", input: In(preferences: preferences), as: EmptyResponse.self)
    }

    // MARK: Notifications

    struct NotificationsResponse: Decodable, Sendable {
        var cursor: String?
        var notifications: [NotificationView]
    }

    static func notifications(_ t: XRPCTransport, limit: Int = 30, cursor: String? = nil) async throws -> NotificationsResponse {
        try await t.get("app.bsky.notification.listNotifications", params: ["limit": String(limit), "cursor": cursor])
    }

    static func unreadNotificationCount(_ t: XRPCTransport) async throws -> Int {
        struct R: Decodable { var count: Int }
        let r: R = try await t.get("app.bsky.notification.getUnreadCount")
        return r.count
    }

    static func updateSeenNotifications(_ t: XRPCTransport) async throws {
        struct In: Encodable { var seenAt: String }
        _ = try await t.post("app.bsky.notification.updateSeen", input: In(seenAt: isoNow()), as: EmptyResponse.self)
    }

    // MARK: Identity

    static func resolveHandle(_ t: XRPCTransport, handle: String) async throws -> String {
        struct R: Decodable { var did: String }
        let r: R = try await t.get("com.atproto.identity.resolveHandle", params: ["handle": handle])
        return r.did
    }

    /// Handle → DID on *any* AT Protocol server: the AppView first, since it knows the
    /// federated network, then the handle's own `/.well-known/atproto-did`, which is how a
    /// PDS the AppView has never indexed still answers for its accounts.
    static func resolveHandleAnywhere(_ t: XRPCTransport, handle: String) async throws -> String {
        if let did = try? await resolveHandle(t, handle: handle) { return did }
        guard handle.contains("."), !handle.contains("/"), !handle.contains(" "),
              let url = URL(string: "https://\(handle)/.well-known/atproto-did") else {
            throw XRPCError(status: 0, code: "BadHandle", message: "Not a handle")
        }
        let (data, resp) = try await URLSession.shared.data(from: url)
        guard (resp as? HTTPURLResponse).map({ (200..<300).contains($0.statusCode) }) ?? false,
              let did = String(data: data, encoding: .utf8)?
                  .trimmingCharacters(in: .whitespacesAndNewlines),
              did.hasPrefix("did:") else {
            throw XRPCError(status: 0, code: "NoDid", message: "No account found for \(handle)")
        }
        return did
    }

    /// PDS endpoint for any DID via plc.directory (or did:web).
    static func pdsForDid(_ did: String) async throws -> URL {
        if did.hasPrefix("did:web:") {
            let host = did.dropFirst("did:web:".count)
            guard let url = URL(string: "https://\(host)") else { throw XRPCError(status: 0, code: "BadDid", message: nil) }
            return url
        }
        let (data, _) = try await URLSession.shared.data(from: URL(string: "https://plc.directory/\(did)")!)
        let doc = try JSONDecoder().decode(JSONValue.self, from: data)
        if let services = doc["service"]?.arrayValue {
            for s in services where s["id"]?.stringValue == "#atproto_pds" {
                if let e = s["serviceEndpoint"]?.stringValue, let url = URL(string: e) { return url }
            }
        }
        throw XRPCError(status: 0, code: "NoPds", message: "No PDS found for \(did)")
    }

    // MARK: Chat (via service proxy transport)

    struct ConvosResponse: Decodable, Sendable { var cursor: String?; var convos: [ConvoView] }

    static func listConvos(_ t: XRPCTransport, cursor: String? = nil) async throws -> ConvosResponse {
        try await t.get("chat.bsky.convo.listConvos", params: ["limit": "50", "cursor": cursor])
    }

    struct MessagesResponse: Decodable, Sendable { var cursor: String?; var messages: [MessageView] }

    static func messages(_ t: XRPCTransport, convoId: String, cursor: String? = nil) async throws -> MessagesResponse {
        try await t.get("chat.bsky.convo.getMessages", params: ["convoId": convoId, "limit": "50", "cursor": cursor])
    }

    static func convoForMembers(_ t: XRPCTransport, members: [String]) async throws -> ConvoView {
        struct R: Decodable { var convo: ConvoView }
        let r: R = try await t.getWithRepeatedParam("chat.bsky.convo.getConvoForMembers", name: "members", values: members)
        return r.convo
    }

    static func sendMessage(_ t: XRPCTransport, convoId: String, text: String) async throws -> MessageView {
        struct In: Encodable {
            var convoId: String
            var message: Msg
            struct Msg: Encodable { var text: String }
        }
        return try await t.post("chat.bsky.convo.sendMessage", input: In(convoId: convoId, message: .init(text: text)))
    }

    static func updateRead(_ t: XRPCTransport, convoId: String, messageId: String? = nil) async throws {
        struct In: Encodable { var convoId: String; var messageId: String? }
        _ = try await t.post("chat.bsky.convo.updateRead", input: In(convoId: convoId, messageId: messageId), as: EmptyResponse.self)
    }

    static func acceptConvo(_ t: XRPCTransport, convoId: String) async throws {
        struct In: Encodable { var convoId: String }
        _ = try await t.post("chat.bsky.convo.acceptConvo", input: In(convoId: convoId), as: EmptyResponse.self)
    }

    static func leaveConvo(_ t: XRPCTransport, convoId: String) async throws {
        struct In: Encodable { var convoId: String }
        _ = try await t.post("chat.bsky.convo.leaveConvo", input: In(convoId: convoId), as: EmptyResponse.self)
    }

    static func muteConvo(_ t: XRPCTransport, convoId: String, mute: Bool) async throws {
        struct In: Encodable { var convoId: String }
        _ = try await t.post(mute ? "chat.bsky.convo.muteConvo" : "chat.bsky.convo.unmuteConvo",
                             input: In(convoId: convoId), as: EmptyResponse.self)
    }
}

func isoNow() -> String {
    ISO8601DateFormatter().string(from: Date())
}

// MARK: - Chat extras

extension BskyAPI {
    /// A single-grapheme emoji reaction on a message.
    static func addReaction(_ t: XRPCTransport, convoId: String, messageId: String, value: String) async throws {
        struct In: Encodable { var convoId: String; var messageId: String; var value: String }
        _ = try await t.post("chat.bsky.convo.addReaction",
                             input: In(convoId: convoId, messageId: messageId, value: value),
                             as: EmptyResponse.self)
    }

    static func removeReaction(_ t: XRPCTransport, convoId: String, messageId: String, value: String) async throws {
        struct In: Encodable { var convoId: String; var messageId: String; var value: String }
        _ = try await t.post("chat.bsky.convo.removeReaction",
                             input: In(convoId: convoId, messageId: messageId, value: value),
                             as: EmptyResponse.self)
    }

    /// Sends a message, optionally quoting a post or replying to another message.
    /// The lexicon allows only a record embed here — there is no image attachment in DMs.
    static func sendMessage(_ t: XRPCTransport, convoId: String, text: String,
                            quoting: StrongRef?, replyTo: String?) async throws -> MessageView {
        struct Ref: Encodable { var uri: String; var cid: String }
        struct Embed: Encodable {
            var type = "app.bsky.embed.record"
            var record: Ref
            enum CodingKeys: String, CodingKey { case type = "$type", record }
        }
        struct ReplyRefIn: Encodable { var root: String; var messageId: String }
        struct Message: Encodable {
            var text: String
            var embed: Embed?
            var replyTo: ReplyRefIn?
        }
        struct In: Encodable { var convoId: String; var message: Message }
        let embed = quoting.map { Embed(record: Ref(uri: $0.uri, cid: $0.cid)) }
        let reply = replyTo.map { ReplyRefIn(root: $0, messageId: $0) }
        return try await t.post("chat.bsky.convo.sendMessage",
                                input: In(convoId: convoId,
                                          message: Message(text: text, embed: embed, replyTo: reply)))
    }
}
