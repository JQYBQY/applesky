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

    /// Notifications of only certain kinds — what the filter chips on the notifications
    /// screen ask for.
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
