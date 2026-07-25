import Foundation

// MARK: - Tolerant Codable models for the app.bsky lexicon subset AppleSky uses.
// All fields that can be absent in the wild are optional so decoding never hard-fails.

struct ProfileViewBasic: Codable, Hashable, Identifiable, Sendable {
    var did: String
    var handle: String
    var displayName: String?
    var avatar: String?
    var labels: [ATLabel]?
    var viewer: ViewerState?
    var associated: ProfileAssociated?
    var id: String { did }

    var name: String {
        let n = displayName?.trimmingCharacters(in: .whitespaces) ?? ""
        return n.isEmpty ? "@\(handle)" : n
    }
}

struct ProfileAssociated: Codable, Hashable, Sendable {
    var chat: AssociatedChat?
    struct AssociatedChat: Codable, Hashable, Sendable {
        var allowIncoming: String?
    }
}

struct ProfileViewDetailed: Codable, Hashable, Identifiable, Sendable {
    var did: String
    var handle: String
    var displayName: String?
    var description: String?
    var avatar: String?
    var banner: String?
    var followersCount: Int?
    var followsCount: Int?
    var postsCount: Int?
    var labels: [ATLabel]?
    var viewer: ViewerState?
    var associated: ProfileAssociated?
    var createdAt: String?
    var id: String { did }

    var name: String {
        let n = displayName?.trimmingCharacters(in: .whitespaces) ?? ""
        return n.isEmpty ? "@\(handle)" : n
    }
    var basic: ProfileViewBasic {
        ProfileViewBasic(did: did, handle: handle, displayName: displayName, avatar: avatar,
                         labels: labels, viewer: viewer, associated: associated)
    }
}

struct ViewerState: Codable, Hashable, Sendable {
    var muted: Bool?
    var blockedBy: Bool?
    var blocking: String?     // at-uri of my block record
    var following: String?    // at-uri of my follow record
    var followedBy: String?
    var like: String?         // on posts: at-uri of my like record
    var repost: String?
    var threadMuted: Bool?
    var replyDisabled: Bool?
    var pinned: Bool?
}

struct ATLabel: Codable, Hashable, Sendable {
    var val: String
    var src: String?
    var uri: String?
}

// MARK: - Facets

struct Facet: Codable, Hashable, Sendable {
    var index: ByteSlice
    var features: [FacetFeature]
    struct ByteSlice: Codable, Hashable, Sendable {
        var byteStart: Int
        var byteEnd: Int
    }
}

struct FacetFeature: Codable, Hashable, Sendable {
    var type: String?
    var uri: String?    // link
    var did: String?    // mention
    var tag: String?    // hashtag

    enum CodingKeys: String, CodingKey {
        case type = "$type"
        case uri, did, tag
    }
}

// MARK: - Embeds (view side)

struct EmbedImageView: Codable, Hashable, Sendable {
    var thumb: String?
    var fullsize: String?
    var alt: String?
    var aspectRatio: AspectRatio?
}

struct AspectRatio: Codable, Hashable, Sendable {
    var width: Int
    var height: Int
    var ratio: Double { height > 0 ? Double(width) / Double(height) : 1 }
}

struct EmbedExternalView: Codable, Hashable, Sendable {
    var uri: String
    var title: String?
    var description: String?
    var thumb: String?
}

/// A single post embed as it appears in `post.embed` or `post.embeds[]`.
/// Discriminated by `$type`; unknown types decode with all fields nil.
struct EmbedView: Codable, Hashable, Sendable {
    var type: String?
    var images: [EmbedImageView]?
    var external: EmbedExternalView?
    // video view
    var playlist: String?
    var thumbnail: String?
    var alt: String?
    var aspectRatio: AspectRatio?
    // record (quote) + recordWithMedia
    var record: EmbedRecordView?
    var media: EmbedMediaBox?

    enum CodingKeys: String, CodingKey {
        case type = "$type"
        case images, external, playlist, thumbnail, alt, aspectRatio, record, media
    }

    var isVideo: Bool { type?.contains("embed.video") == true && playlist != nil }
}

/// `media` inside recordWithMedia — same shape as EmbedView minus record.
struct EmbedMediaBox: Codable, Hashable, Sendable {
    var type: String?
    var images: [EmbedImageView]?
    var external: EmbedExternalView?
    var playlist: String?
    var thumbnail: String?
    var aspectRatio: AspectRatio?

    enum CodingKeys: String, CodingKey {
        case type = "$type"
        case images, external, playlist, thumbnail, aspectRatio
    }
}

/// Quoted record view. `record` nested again for `app.bsky.embed.record#viewRecord`.
struct EmbedRecordView: Codable, Hashable, Sendable {
    var type: String?
    var uri: String?
    var cid: String?
    var author: ProfileViewBasic?
    var value: PostRecord?
    var labels: [ATLabel]?
    var embeds: [EmbedView]?
    var indexedAt: String?
    /// present when record itself wraps (recordWithMedia's record.record)
    var record: RecordBox?

    enum CodingKeys: String, CodingKey {
        case type = "$type"
        case uri, cid, author, value, labels, embeds, indexedAt, record
    }

    final class RecordBox: Codable, Hashable, @unchecked Sendable {
        let view: EmbedRecordView
        init(from decoder: Decoder) throws { view = try EmbedRecordView(from: decoder) }
        func encode(to encoder: Encoder) throws { try view.encode(to: encoder) }
        static func == (l: RecordBox, r: RecordBox) -> Bool { l.view == r.view }
        func hash(into hasher: inout Hasher) { hasher.combine(view) }
    }

    var isNotFound: Bool { type?.hasSuffix("notFoundPost") == true }
    var isBlocked: Bool { type?.hasSuffix("blockedPost") == true }
}

// MARK: - Post

struct PostRecord: Codable, Hashable, Sendable {
    var type: String?
    var text: String?
    var createdAt: String?
    var facets: [Facet]?
    var reply: ReplyRef?
    var langs: [String]?
    var labels: SelfLabels?

    enum CodingKeys: String, CodingKey {
        case type = "$type"
        case text, createdAt, facets, reply, langs, labels
    }
}

struct SelfLabels: Codable, Hashable, Sendable {
    var values: [ATLabel]?
}

struct ReplyRef: Codable, Hashable, Sendable {
    var root: StrongRef
    var parent: StrongRef
}

struct StrongRef: Codable, Hashable, Sendable {
    var uri: String
    var cid: String
}

struct PostView: Codable, Hashable, Identifiable, Sendable {
    var uri: String
    var cid: String
    var author: ProfileViewBasic
    var record: PostRecord?
    var embed: EmbedView?
    var replyCount: Int?
    var repostCount: Int?
    var likeCount: Int?
    var quoteCount: Int?
    var indexedAt: String?
    var labels: [ATLabel]?
    var viewer: ViewerState?
    var id: String { uri }

    var text: String { record?.text ?? "" }
}

struct FeedViewPost: Codable, Hashable, Identifiable, Sendable {
    var post: PostView
    var reply: FeedReplyRef? = nil
    var reason: FeedReason? = nil
    /// Unique per feed slot: repost of X and original X can coexist.
    var id: String { "\(post.uri)|\(reason?.by?.did ?? "")" }
}

struct FeedReplyRef: Codable, Hashable, Sendable {
    var root: ThreadPostBox?
    var parent: ThreadPostBox?
}

/// root/parent in feed replies are unions (postView | notFoundPost | blockedPost).
struct ThreadPostBox: Codable, Hashable, Sendable {
    var type: String?
    var uri: String?
    var cid: String?
    var author: ProfileViewBasic?
    var record: PostRecord?
    var embed: EmbedView?
    var likeCount: Int?
    var replyCount: Int?
    var repostCount: Int?
    var indexedAt: String?
    var labels: [ATLabel]?
    var viewer: ViewerState?

    enum CodingKeys: String, CodingKey {
        case type = "$type"
        case uri, cid, author, record, embed, likeCount, replyCount, repostCount, indexedAt, labels, viewer
    }

    var asPostView: PostView? {
        guard let uri, let cid, let author, type?.hasSuffix("postView") != false || type == nil else { return nil }
        return PostView(uri: uri, cid: cid, author: author, record: record, embed: embed,
                        replyCount: replyCount, repostCount: repostCount, likeCount: likeCount,
                        quoteCount: nil, indexedAt: indexedAt, labels: labels, viewer: viewer)
    }
}

struct FeedReason: Codable, Hashable, Sendable {
    var type: String?
    var by: ProfileViewBasic?
    var indexedAt: String?

    enum CodingKeys: String, CodingKey {
        case type = "$type"
        case by, indexedAt
    }

    var isRepost: Bool { type?.hasSuffix("reasonRepost") == true }
    var isPin: Bool { type?.hasSuffix("reasonPin") == true }
}

// MARK: - Thread

/// Union app.bsky.feed.defs#threadViewPost | notFoundPost | blockedPost, decoded tolerantly.
final class ThreadView: Codable, @unchecked Sendable {
    var type: String?
    var post: PostView?
    var parent: ThreadView?
    var replies: [ThreadView]?

    enum CodingKeys: String, CodingKey {
        case type = "$type"
        case post, parent, replies
    }
}

// MARK: - Feed generators

struct GeneratorView: Codable, Hashable, Identifiable, Sendable {
    var uri: String
    var cid: String?
    var did: String?
    var creator: ProfileViewBasic?
    var displayName: String?
    var description: String?
    var avatar: String?
    var likeCount: Int?
    var acceptsInteractions: Bool?
    var id: String { uri }
}

// MARK: - Notifications

struct NotificationView: Codable, Hashable, Identifiable, Sendable {
    var uri: String
    var cid: String
    var author: ProfileViewBasic
    var reason: String
    var reasonSubject: String?
    var isRead: Bool?
    var indexedAt: String?
    var record: PostRecord?
    var id: String { uri + reason }
}

// MARK: - Chat

struct ConvoView: Codable, Hashable, Identifiable, Sendable {
    var id: String
    var rev: String?
    var members: [ProfileViewBasic]
    var lastMessage: MessageView?
    var muted: Bool?
    var status: String?          // "request" | "accepted"
    var unreadCount: Int?
}

struct MessageView: Codable, Hashable, Identifiable, Sendable {
    var id: String
    var rev: String?
    var text: String?
    var facets: [Facet]?
    var sender: MessageSender?
    var sentAt: String?
    var type: String?

    enum CodingKeys: String, CodingKey {
        case type = "$type"
        case id, rev, text, facets, sender, sentAt
    }

    var isDeleted: Bool { type?.hasSuffix("deletedMessageView") == true }
    struct MessageSender: Codable, Hashable, Sendable { var did: String }
}

// MARK: - Labels / NSFW helpers

enum ContentLabels {
    static let nsfw: Set<String> = ["porn", "sexual", "nudity", "graphic-media", "sexual-figurative"]

    static func isNsfw(_ post: PostView) -> Bool {
        if post.labels?.contains(where: { nsfw.contains($0.val) }) == true { return true }
        if post.record?.labels?.values?.contains(where: { nsfw.contains($0.val) }) == true { return true }
        if post.author.labels?.contains(where: { nsfw.contains($0.val) }) == true { return true }
        return false
    }
}

// MARK: - AT-URI helpers

struct ATUri: Hashable, Sendable {
    var did: String
    var collection: String
    var rkey: String

    init?(_ uri: String) {
        guard uri.hasPrefix("at://") else { return nil }
        let parts = uri.dropFirst(5).split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count >= 3 else { return nil }
        did = String(parts[0]); collection = String(parts[1]); rkey = String(parts[2])
    }

    var uri: String { "at://\(did)/\(collection)/\(rkey)" }
}

/// https://bsky.app web URL for a post, used for share/copy-link parity with artsky.
func bskyAppUrl(forPost uri: String, authorHandle: String?) -> URL? {
    guard let at = ATUri(uri) else { return nil }
    let actor = authorHandle ?? at.did
    return URL(string: "https://bsky.app/profile/\(actor)/post/\(at.rkey)")
}

func bskyAppUrl(forProfile handleOrDid: String) -> URL? {
    URL(string: "https://bsky.app/profile/\(handleOrDid)")
}
