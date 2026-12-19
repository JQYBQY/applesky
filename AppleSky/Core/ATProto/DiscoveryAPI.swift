import Foundation

// MARK: - Bookmarks

/// `app.bsky.bookmark.defs#bookmarkView`. Bluesky's own private bookmarks, which are stored
/// server-side in your stash rather than as a public record — distinct from AppleSky's
/// artboards, which are `app.purplesky.collection` records anyone can be shown.
struct BookmarkView: Decodable, Hashable, Identifiable, Sendable {
    var subject: StrongRef
    var createdAt: String?
    var item: BookmarkItem?
    var id: String { subject.uri }

    /// The union is post | notFoundPost | blockedPost; only a real post carries an author.
    struct BookmarkItem: Decodable, Hashable, Sendable {
        var type: String?
        var uri: String?
        var cid: String?
        var author: ProfileViewBasic?
        var record: PostRecord?
        var embed: EmbedView?
        var replyCount: Int?
        var repostCount: Int?
        var likeCount: Int?
        var indexedAt: String?
        var labels: [ATLabel]?
        var viewer: ViewerState?

        enum CodingKeys: String, CodingKey {
            case type = "$type"
            case uri, cid, author, record, embed, replyCount, repostCount, likeCount, indexedAt, labels, viewer
        }

        var asPostView: PostView? {
            guard let uri, let cid, let author else { return nil }
            return PostView(uri: uri, cid: cid, author: author, record: record, embed: embed,
                            replyCount: replyCount, repostCount: repostCount, likeCount: likeCount,
                            quoteCount: nil, indexedAt: indexedAt, labels: labels, viewer: viewer)
        }
    }
}

// MARK: - Trends

/// `app.bsky.unspecced.defs#trendView`. "Unspecced" means Bluesky reserves the right to change
/// it, so everything here degrades to an empty list rather than an error.
struct TrendView: Decodable, Hashable, Identifiable, Sendable {
    var topic: String
    var displayName: String
    var description: String?
    var link: String
    var startedAt: String?
    var postCount: Int
    var status: String?
    var category: String?
    var actors: [ProfileViewBasic]?
    var id: String { topic }

    var isHot: Bool { status == "hot" }
    var feedURI: String? { TrendFeed.uri(from: link) }
}

/// The headline is a display label. Bluesky links to a generator containing the discussion.
enum TrendFeed {
    static func uri(from link: String) -> String? {
        let feed = "app.bsky.feed.generator"
        if let at = ATUri(link), at.collection == feed, !at.did.isEmpty, !at.rkey.isEmpty,
           at.uri == link { return link }
        guard let url = URL(string: link, relativeTo: URL(string: "https://bsky.app"))?.absoluteURL,
              url.scheme == "https", ["bsky.app", "www.bsky.app"].contains(url.host()?.lowercased()),
              url.user == nil, url.password == nil else { return nil }
        let parts = url.pathComponents.filter { $0 != "/" }
        guard parts.count == 4, parts[0] == "profile", parts[2] == "feed",
              !parts[1].contains("/"), !parts[3].contains("/") else { return nil }
        return "at://\(parts[1])/\(feed)/\(parts[3])"
    }

    static func merging(_ existing: [FeedViewPost], _ next: [FeedViewPost]) -> [FeedViewPost] {
        var seen = Set(existing.map(\.post.uri))
        return existing + next.filter { seen.insert($0.post.uri).inserted }
    }

    /// Short and overlapping generator pages should still fill the first screen.
    static func batch(cursor: String?, fetch: (String?) async throws -> ([FeedViewPost], String?))
        async throws -> (feed: [FeedViewPost], cursor: String?) {
        var feed: [FeedViewPost] = []
        var next = cursor
        var visited = Set<String>()
        if let cursor { visited.insert(cursor) }
        for _ in 0..<3 {
            try Task.checkCancellation()
            let (items, token) = try await fetch(next)
            feed = merging(feed, items)
            guard let token, !token.isEmpty, visited.insert(token).inserted else { return (feed, nil) }
            next = token
            if feed.count >= 12 { break }
        }
        return (feed, next)
    }

    private static func timestamp(_ item: FeedViewPost) -> Date {
        item.post.record?.createdAt.flatMap(parseISODate)
            ?? item.post.indexedAt.flatMap(parseISODate) ?? .distantPast
    }

    static func latest(_ items: [FeedViewPost]) -> [FeedViewPost] {
        items.map { ($0, timestamp($0)) }.sorted { $0.1 > $1.1 }.map(\.0)
    }

    /// Top and Latest share the same unique posts. Sort only the new page,
    /// then merge it into Latest. Equal timestamps keep the generator order.
    struct Timeline {
        private var seen = Set<String>()
        private var dates: [Date] = []
        private(set) var top: [FeedViewPost] = []
        private(set) var latest: [FeedViewPost] = []

        mutating func append(_ page: [FeedViewPost]) {
            let fresh = page.filter { seen.insert($0.post.uri).inserted }
            guard !fresh.isEmpty else { return }
            top.append(contentsOf: fresh)
            let batch = fresh.map { ($0, TrendFeed.timestamp($0)) }.sorted { $0.1 > $1.1 }
            var rows: [FeedViewPost] = []
            var times: [Date] = []
            rows.reserveCapacity(top.count)
            times.reserveCapacity(top.count)
            var i = 0
            for (row, date) in batch {
                while i < latest.count, dates[i] >= date {
                    rows.append(latest[i])
                    times.append(dates[i])
                    i += 1
                }
                rows.append(row)
                times.append(date)
            }
            rows.append(contentsOf: latest[i...])
            times.append(contentsOf: dates[i...])
            latest = rows
            dates = times
        }
    }
}

// MARK: - Notification preferences

/// One notification type: whether it reaches the list, whether it pushes, and (for the
/// filterable ones) whether it's limited to people you follow.
struct NotificationPreference: Codable, Hashable, Sendable {
    var include: String?
    var list: Bool
    var push: Bool

    var followsOnly: Bool {
        get { include == "follows" }
        set { include = newValue ? "follows" : "all" }
    }

    init(include: String? = "all", list: Bool = true, push: Bool = true) {
        self.include = include
        self.list = list
        self.push = push
    }

    /// The response dictionary isn't uniform: `chat` is a `chatPreference`, which has no
    /// `list` at all. A strict decode of the whole dictionary would fail on that one key and
    /// lose every other preference with it, so missing fields fall back to "on".
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        include = try c.decodeIfPresent(String.self, forKey: .include)
        list = try c.decodeIfPresent(Bool.self, forKey: .list) ?? true
        push = try c.decodeIfPresent(Bool.self, forKey: .push) ?? true
    }
}

/// The types a client can configure. `chat` is deliberately absent — the lexicon marks it
/// deprecated and says it only ever returns a default.
enum NotificationKind: String, CaseIterable, Sendable {
    case reply, mention, quote, like, repost, follow
    case likeViaRepost, repostViaRepost
    case starterpackJoined, subscribedPost, verified, unverified

    var label: String {
        switch self {
        case .reply: "Replies"
        case .mention: "Mentions"
        case .quote: "Quotes"
        case .like: "Likes"
        case .repost: "Reposts"
        case .follow: "New followers"
        case .likeViaRepost: "Likes on your reposts"
        case .repostViaRepost: "Reposts of your reposts"
        case .starterpackJoined: "Starter pack joins"
        case .subscribedPost: "Posts from accounts you subscribe to"
        case .verified: "Verification granted"
        case .unverified: "Verification removed"
        }
    }

    /// Only some types can be narrowed to people you follow.
    var isFilterable: Bool {
        switch self {
        case .starterpackJoined, .subscribedPost, .verified, .unverified: false
        default: true
        }
    }

    /// The `reason` string `listNotifications` uses for this type.
    var reason: String? {
        switch self {
        case .reply: "reply"
        case .mention: "mention"
        case .quote: "quote"
        case .like: "like"
        case .repost: "repost"
        case .follow: "follow"
        case .likeViaRepost: "like-via-repost"
        case .repostViaRepost: "repost-via-repost"
        case .starterpackJoined: "starterpack-joined"
        case .subscribedPost: "subscribed-post"
        case .verified: "verified"
        case .unverified: "unverified"
        }
    }
}

extension BskyAPI {

    // MARK: Bookmarks

    struct BookmarksResponse: Decodable, Sendable {
        var cursor: String?
        var bookmarks: [BookmarkView]
    }

    static func bookmarks(_ t: XRPCTransport, cursor: String? = nil) async throws -> BookmarksResponse {
        try await t.get("app.bsky.bookmark.getBookmarks", params: ["limit": "50", "cursor": cursor])
    }

    static func createBookmark(_ t: XRPCTransport, uri: String, cid: String) async throws {
        struct In: Encodable { var uri: String; var cid: String }
        _ = try await t.post("app.bsky.bookmark.createBookmark", input: In(uri: uri, cid: cid),
                             as: EmptyResponse.self)
    }

    static func deleteBookmark(_ t: XRPCTransport, uri: String) async throws {
        struct In: Encodable { var uri: String }
        _ = try await t.post("app.bsky.bookmark.deleteBookmark", input: In(uri: uri),
                             as: EmptyResponse.self)
    }

    // MARK: Trends

    static func trends(_ t: XRPCTransport, limit: Int = 12) async -> [TrendView] {
        struct R: Decodable { var trends: [TrendView] }
        let r: R? = try? await t.get("app.bsky.unspecced.getTrends", params: ["limit": String(limit)])
        return r?.trends ?? []
    }

    // MARK: Notification preferences

    struct NotificationPreferencesResponse: Decodable, Sendable {
        var preferences: [String: NotificationPreference]
    }

    static func notificationPreferences(_ t: XRPCTransport) async throws -> [String: NotificationPreference] {
        let r: NotificationPreferencesResponse = try await t.get("app.bsky.notification.getPreferences")
        return r.preferences
    }

    /// V2 takes a partial object: send only the type being changed.
    static func setNotificationPreference(_ t: XRPCTransport, kind: NotificationKind,
                                          _ preference: NotificationPreference) async throws {
        var entry: [String: JSONValue] = [
            "list": .bool(preference.list),
            "push": .bool(preference.push),
        ]
        if kind.isFilterable { entry["include"] = .string(preference.include ?? "all") }
        _ = try await t.post("app.bsky.notification.putPreferencesV2",
                             input: JSONValue.object([kind.rawValue: .object(entry)]),
                             as: JSONValue.self)
    }

    /// Request just the kinds needed for a notification page.
    static func notifications(_ t: XRPCTransport, reasons: [String], limit: Int = 30,
                              cursor: String? = nil) async throws -> NotificationsResponse {
        guard !reasons.isEmpty else {
            return try await notifications(t, limit: limit, cursor: cursor)
        }
        return try await t.getWithRepeatedParam("app.bsky.notification.listNotifications",
                                                name: "reasons", values: reasons,
                                                params: ["limit": String(limit), "cursor": cursor])
    }
}
