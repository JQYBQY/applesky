import Foundation

/// Typed wrappers for every app.bsky / com.atproto / chat.bsky endpoint AppleSky uses.
/// All calls take a transport so they work for both the authed PDS and the public AppView.
enum BskyAPI {

    // MARK: Feeds

    struct FeedPage: Decodable, Sendable {
        var cursor: String?
        var feed: [FeedViewPost]
        var skippedRecords = 0

        init(cursor: String? = nil, feed: [FeedViewPost]) {
            self.cursor = cursor
            self.feed = feed
        }

        private enum CodingKeys: CodingKey { case cursor, feed }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            cursor = try container.decodeIfPresent(String.self, forKey: .cursor)
            var rows = try container.nestedUnkeyedContainer(forKey: .feed)
            feed = []
            feed.reserveCapacity(rows.count ?? 0)
            while !rows.isAtEnd {
                // Consume exactly one slot even if a nested author or embed is
                // incomplete. Never manufacture a post with missing safety data.
                let row = try rows.superDecoder()
                do { feed.append(try FeedViewPost(from: row)) }
                catch is DecodingError { skippedRecords += 1 }
            }
        }
    }

    /// Preserve earlier pages if a later response is unreadable. A malformed
    /// envelope still throws, and rate limits and cancellation always propagate.
    static func trendingPages(_ fetch: (String?) async throws -> FeedPage) async throws -> [FeedViewPost] {
        var posts: [FeedViewPost] = []
        var cursor: String?
        var seen = Set<String>()
        for _ in 0..<3 {
            try Task.checkCancellation()
            let page: FeedPage
            do { page = try await fetch(cursor) }
            catch is DecodingError where !posts.isEmpty { break }
            posts += page.feed
            guard !page.feed.isEmpty || page.skippedRecords > 0,
                  let next = page.cursor, !next.isEmpty, seen.insert(next).inserted else { break }
            cursor = next
        }
        return posts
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
        for start in stride(from: 0, to: uris.count, by: 25) {
            try Task.checkCancellation()
            let chunk = uris.count <= 25 ? uris : Array(uris[start..<min(start + 25, uris.count)])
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

    struct LikesResponse: Decodable, Sendable {
        var cursor: String?
        var likes: [Like]
        struct Like: Decodable, Sendable {
            var actor: ProfileViewBasic
            var createdAt: String?
            var indexedAt: String?
        }
    }

    /// Up to 100 most recent likes — used to find people you follow who liked a post.
    static func likes(_ t: XRPCTransport, uri: String, limit: Int = 100) async throws -> LikesResponse {
        try await t.get("app.bsky.feed.getLikes",
                        params: ["uri": uri, "limit": String(min(100, max(1, limit)))])
    }

    struct RepostedByResponse: Decodable, Sendable {
        var cursor: String?
        var repostedBy: [ProfileViewBasic]
    }

    static func repostedBy(_ t: XRPCTransport, uri: String, limit: Int = 100) async throws -> RepostedByResponse {
        try await t.get("app.bsky.feed.getRepostedBy",
                        params: ["uri": uri, "limit": String(min(100, max(1, limit)))])
    }

    struct GeneratorResponse: Decodable, Sendable { var view: GeneratorView }

    static func feedGenerator(_ t: XRPCTransport, uri: String) async throws -> GeneratorView {
        let r: GeneratorResponse = try await t.get("app.bsky.feed.getFeedGenerator", params: ["feed": uri])
        return r.view
    }

    struct GeneratorsResponse: Decodable, Sendable { var feeds: [GeneratorView] }

    /// Several feed generators in one request.
    static func feedGenerators(_ t: XRPCTransport, uris: [String]) async throws -> [GeneratorView] {
        guard !uris.isEmpty else { return [] }
        let r: GeneratorsResponse = try await t.getWithRepeatedParam("app.bsky.feed.getFeedGenerators",
                                                                     name: "feeds", values: uris)
        return r.feeds
    }

    /// Bluesky's feed directory: the popular feeds, or the ones matching a search.
    static func popularFeeds(_ t: XRPCTransport, query: String? = nil, limit: Int = 25) async throws -> [GeneratorView] {
        struct R: Decodable { var feeds: [GeneratorView] }
        let r: R = try await t.get("app.bsky.unspecced.getPopularFeedGenerators",
                                   params: ["query": query, "limit": String(limit)])
        return r.feeds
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
                            url: String? = nil, domain: String? = nil, until: String? = nil,
                            limit: Int = 25, cursor: String? = nil) async throws -> PostSearchResponse {
        try await t.get("app.bsky.feed.searchPosts",
                        params: ["q": q, "tag": tag, "sort": sort, "url": url, "domain": domain, "until": until,
                                 "limit": String(limit), "cursor": cursor])
    }

    // MARK: Profiles & graph

    static func profiles(_ t: XRPCTransport, actors: [String]) async throws -> [ProfileViewBasic] {
        struct Response: Decodable { let profiles: [ProfileViewBasic] }
        guard !actors.isEmpty else { return [] }
        let result: Response = try await t.getWithRepeatedParam("app.bsky.actor.getProfiles",
                                                               name: "actors", values: actors)
        return actors.compactMap { did in result.profiles.first { $0.did == did } }
    }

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

    struct RecordResponse: Decodable, Sendable { var uri: String; var cid: String?; var value: JSONValue }

    static func record(_ t: XRPCTransport, repo: String, collection: String, rkey: String) async throws -> RecordResponse {
        try await t.get("com.atproto.repo.getRecord",
                        params: ["repo": repo, "collection": collection, "rkey": rkey])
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

    // MARK: Live status

    /// Hosts Bluesky's Live Now feature accepts for the required stream link. Statuses without
    /// an allowed-host embed are written fine, but bsky.app won't show them to anyone else.
    static let liveAllowedHosts: Set<String> = [
        "twitch.tv", "www.twitch.tv",
        "youtube.com", "www.youtube.com", "youtu.be", "m.youtube.com",
        "stream.place", "www.stream.place",
        "bluecast.app", "www.bluecast.app",
        "substack.com", "www.substack.com",
        "beehiiv.com", "www.beehiiv.com",
        "nba.com", "www.nba.com",
        "espn.com", "www.espn.com",
        "skylight.social", "www.skylight.social",
    ]

    /// Whether `url`'s host is one Bluesky will display as Live Now.
    static func isAllowedLiveHost(_ url: URL) -> Bool {
        guard let host = url.host()?.lowercased() else { return false }
        if liveAllowedHosts.contains(host) { return true }
        // Allow subdomains of the known roots (e.g. foo.substack.com).
        return liveAllowedHosts.contains { root in
            let bare = root.hasPrefix("www.") ? String(root.dropFirst(4)) : root
            return host == bare || host.hasSuffix("." + bare)
        }
    }

    /// Puts `app.bsky.actor.status` at rkey `self`. Optional link fields become the external
    /// embed Bluesky viewers need to see the badge.
    static func setLiveStatus(_ t: XRPCTransport, did: String, durationMinutes: Int,
                              linkURI: String? = nil, linkTitle: String = "",
                              linkDescription: String = "", linkThumb: Data? = nil) async throws {
        var record: [String: JSONValue] = [
            "$type": .string("app.bsky.actor.status"),
            "status": .string("app.bsky.actor.status#live"),
            "createdAt": .string(isoNow()),
            "durationMinutes": .number(Double(max(1, durationMinutes))),
        ]
        if let linkURI {
            var external: [String: JSONValue] = [
                "uri": .string(linkURI),
                "title": .string(linkTitle),
                "description": .string(linkDescription),
            ]
            if let thumb = linkThumb,
               let blob = try? await uploadBlob(t, data: thumb, mimeType: "image/jpeg") {
                external["thumb"] = blob
            }
            record["embed"] = .object([
                "$type": .string("app.bsky.embed.external"),
                "external": .object(external),
            ])
        }
        _ = try await putRecord(t, repo: did, collection: "app.bsky.actor.status", rkey: "self",
                                record: .object(record))
    }

    /// Clears Live Now by deleting the singleton status record.
    static func clearLiveStatus(_ t: XRPCTransport, did: String) async throws {
        try await deleteRecord(t, repo: did, collection: "app.bsky.actor.status", rkey: "self")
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

    /// Adds a feed to the account's saved feeds, so every client you use has it. Preferences are
    /// written back whole, and every other preference is passed through untouched.
    static func saveFeed(_ t: XRPCTransport, uri: String) async throws {
        let item: JSONValue = .object([
            "type": .string("feed"),
            "value": .string(uri),
            "pinned": .bool(true),
            "id": .string(UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()),
        ])
        var preferences = try await preferences(t)
        var saved = false
        preferences = preferences.map { pref in
            guard pref["$type"]?.stringValue == "app.bsky.actor.defs#savedFeedsPrefV2",
                  var fields = pref.objectValue else { return pref }
            saved = true
            var items = pref["items"]?.arrayValue ?? []
            // Already saved: leave the account's list exactly as it is.
            guard !items.contains(where: { $0["value"]?.stringValue == uri }) else { return pref }
            items.append(item)
            fields["items"] = .array(items)
            return .object(fields)
        }
        if !saved {
            preferences.append(.object([
                "$type": .string("app.bsky.actor.defs#savedFeedsPrefV2"),
                "items": .array([item]),
            ]))
        }
        try await putPreferences(t, preferences: preferences)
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

    static func updateSeenNotifications(_ t: XRPCTransport, seenAt: String = isoNow()) async throws {
        struct In: Encodable { var seenAt: String }
        _ = try await t.post("app.bsky.notification.updateSeen", input: In(seenAt: seenAt), as: EmptyResponse.self)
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

    private static func validHost(_ host: String) -> Bool {
        host.utf8.count <= 253 &&
        host.range(of: #"^(?:[A-Za-z0-9](?:[A-Za-z0-9-]{0,61}[A-Za-z0-9])?\.)+[A-Za-z](?:[A-Za-z0-9-]{0,61}[A-Za-z0-9])?$"#, options: .regularExpression) != nil
    }

    /// Only the first syntactically valid at:// handle is authoritative.
    static func claimedHandle(_ doc: JSONValue) -> String? {
        for alias in doc["alsoKnownAs"]?.arrayValue ?? [] {
            guard let uri = alias.stringValue, uri.hasPrefix("at://") else { continue }
            let host = String(uri.dropFirst(5))
            if validHost(host) { return host.lowercased() }
        }
        return nil
    }

    static func documentURL(_ did: String) throws -> URL {
        if did.hasPrefix("did:web:") {
            let host = String(did.dropFirst(8))
            if validHost(host),
               let url = URL(string: "https://\(host)/.well-known/did.json") { return url }
        } else if did.range(of: #"^did:plc:[a-z2-7]{24}$"#, options: .regularExpression) != nil,
                  let url = URL(string: "https://plc.directory/\(did)") { return url }
        throw XRPCError(status: 0, code: "BadDid", message: "Unsupported or invalid DID")
    }

    static func pdsEndpoint(_ doc: JSONValue?, did: String) -> URL? {
        guard doc?["id"]?.stringValue == did, let services = doc?["service"]?.arrayValue else { return nil }
        for service in services {
            guard let id = service["id"]?.stringValue, id == "#atproto_pds" || id == did + "#atproto_pds",
                  service["type"]?.stringValue == "AtprotoPersonalDataServer" else { continue }
            guard let raw = service["serviceEndpoint"]?.stringValue, let url = URL(string: raw),
                  url.scheme == "https", let host = url.host, !host.isEmpty, url.user == nil, url.password == nil,
                  url.query == nil, url.fragment == nil, url.path.isEmpty || url.path == "/" else { return nil }
            return url
        }
        return nil
    }

    static func pdsForDid(_ did: String, verifying handle: String? = nil) async throws -> URL {
        let url = try documentURL(did)
        let (data, response) = try await URLSession.shared.data(from: url)
        guard (response as? HTTPURLResponse)?.statusCode == 200, response.url?.scheme == "https",
              let doc = try? JSONDecoder().decode(JSONValue.self, from: data),
              let endpoint = pdsEndpoint(doc, did: did) else {
            throw XRPCError(status: 0, code: "NoPds", message: "No PDS found for \(did)")
        }
        if let handle, claimedHandle(doc) != handle.lowercased() {
            throw XRPCError(status: 0, code: "HandleMismatch", message: "The account no longer confirms this handle.")
        }
        return endpoint
    }

    // MARK: Chat (via service proxy transport)

    struct ConvosResponse: Decodable, Sendable { var cursor: String?; var convos: [ConvoView] }

    /// `status` narrows to "request" or "accepted"; `readState` to "unread", which is all the
    /// messages badge needs.
    static func listConvos(_ t: XRPCTransport, cursor: String? = nil, status: String? = nil,
                           readState: String? = nil) async throws -> ConvosResponse {
        try await t.get("chat.bsky.convo.listConvos",
                        params: ["limit": "50", "cursor": cursor, "status": status, "readState": readState])
    }

    /// Who may start a conversation with you: "all", "following" or "none". Missing declaration
    /// means the server default, which is people you follow.
    static func chatAllowIncoming(_ t: XRPCTransport, did: String) async throws -> String {
        let r = try await record(t, repo: did, collection: "chat.bsky.actor.declaration", rkey: "self")
        return r.value["allowIncoming"]?.stringValue ?? "following"
    }

    static func setChatAllowIncoming(_ t: XRPCTransport, did: String, value: String) async throws {
        let declaration: JSONValue = .object([
            "$type": .string("chat.bsky.actor.declaration"),
            "allowIncoming": .string(value),
        ])
        _ = try await putRecord(t, repo: did, collection: "chat.bsky.actor.declaration",
                                rkey: "self", record: declaration)
    }

    struct MessagesResponse: Decodable, Sendable { var cursor: String?; var messages: [MessageView] }

    static func messages(_ t: XRPCTransport, convoId: String, cursor: String? = nil) async throws -> MessagesResponse {
        try await t.get("chat.bsky.convo.getMessages", params: ["convoId": convoId, "limit": "50", "cursor": cursor])
    }

    static func convo(_ t: XRPCTransport, convoId: String) async throws -> ConvoView {
        struct R: Decodable { var convo: ConvoView }
        let r: R = try await t.get("chat.bsky.convo.getConvo", params: ["convoId": convoId])
        return r.convo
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
