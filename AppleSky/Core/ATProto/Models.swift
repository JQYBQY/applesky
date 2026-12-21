import Foundation

// MARK: - Tolerant Codable models for the app.bsky lexicon subset AppleSky uses.
// All fields that can be absent in the wild are optional so decoding never hard-fails.

struct ProfileViewBasic: Codable, Hashable, Identifiable, Sendable {
    var did: String
    var handle: String
    var displayName: String?
    var pronouns: String?
    var avatar: String?
    var labels: [ATLabel]?
    var viewer: ViewerState?
    var associated: ProfileAssociated?
    var verification: VerificationState?
    var status: ActorStatusView?
    var id: String { did }

    var name: String {
        let n = displayName?.trimmingCharacters(in: .whitespaces) ?? ""
        return n.isEmpty ? "@\(handle)" : n
    }
}

/// `app.bsky.actor.defs#statusView` — a temporary status on an account, currently only "live".
struct ActorStatusView: Codable, Hashable, Sendable {
    var status: String?
    var uri: String?
    var expiresAt: String?
    var isActive: Bool?
    /// Stream link only — not the full post `EmbedView`, which would recurse through quotes.
    var embed: StatusEmbed?

    var isLive: Bool {
        guard status?.hasSuffix("#live") == true else { return false }
        // A status past its expiry is stale data, not a live account.
        if let expiresAt, let date = parseISODate(expiresAt), date < Date() { return false }
        return isActive != false
    }

    /// HTTPS link from the status embed, if any.
    var liveURL: URL? {
        guard let uri = embed?.external?.uri else { return nil }
        return URL(string: uri)
    }
}

/// Status records only allow `app.bsky.embed.external` — keep a tiny decode shape so
/// `ActorStatusView` doesn't pull in the recursive post-embed graph.
struct StatusEmbed: Codable, Hashable, Sendable {
    var external: EmbedExternalView?
}

struct ProfileAssociated: Codable, Hashable, Sendable {
    var chat: AssociatedChat?
    struct AssociatedChat: Codable, Hashable, Sendable {
        var allowIncoming: String?
    }
}

struct ProfileLink: Codable, Hashable, Sendable {
    var url: String?
    var title: String?
    var icon: String?
    var labels: [ATLabel]?

    var destination: URL? {
        guard let url, let target = URL(string: url),
              let scheme = target.scheme?.lowercased(), ["https", "http"].contains(scheme),
              target.host?.isEmpty == false, target.user == nil, target.password == nil,
              labels?.contains(where: { ["!hide", "!takedown"].contains($0.val) }) != true else { return nil }
        return target
    }
}

struct ProfileViewDetailed: Codable, Hashable, Identifiable, Sendable {
    var did: String
    var handle: String
    var displayName: String?
    var description: String?
    var pronouns: String?
    var website: String?
    var links: [ProfileLink]?
    var avatar: String?
    var banner: String?
    var pinnedPost: StrongRef?
    var followersCount: Int?
    var followsCount: Int?
    var postsCount: Int?
    var labels: [ATLabel]?
    var viewer: ViewerState?
    var associated: ProfileAssociated?
    var verification: VerificationState?
    var status: ActorStatusView?
    var createdAt: String?
    var id: String { did }

    var name: String {
        let n = displayName?.trimmingCharacters(in: .whitespaces) ?? ""
        return n.isEmpty ? "@\(handle)" : n
    }
    var basic: ProfileViewBasic {
        ProfileViewBasic(did: did, handle: handle, displayName: displayName, pronouns: pronouns,
                         avatar: avatar, labels: labels, viewer: viewer, associated: associated,
                         verification: verification, status: status)
    }
}

struct ViewerState: Codable, Hashable, Sendable {
    var muted: Bool?
    var blockedBy: Bool?
    var blocking: String?     // at-uri of my block record
    var following: String?    // at-uri of my follow record
    var followedBy: String?
    var knownFollowers: KnownFollowers?

    struct KnownFollowers: Codable, Hashable, Sendable {
        var count: Int
        var followers: [ProfileViewBasic]
    }
    var like: String?         // on posts: at-uri of my like record
    var repost: String?
    var threadMuted: Bool?
    var replyDisabled: Bool?
    var embeddingDisabled: Bool?
    /// Bluesky's own private bookmarks, separate from AppleSky's artboards.
    var bookmarked: Bool?
    var pinned: Bool?
}

/// `app.bsky.actor.defs#verificationState` — Bluesky's verification, issued by trusted
/// verifiers rather than bought. Two separate things: an account that *is* verified, and an
/// account that verifies others.
struct VerificationState: Codable, Hashable, Sendable {
    var verifications: [VerificationView]?
    /// "valid" | "invalid" | "none"
    var verifiedStatus: String?
    var trustedVerifierStatus: String?

    var isVerified: Bool { verifiedStatus == "valid" }
    var isTrustedVerifier: Bool { trustedVerifierStatus == "valid" }
    var shows: Bool { isVerified || isTrustedVerifier }
}

struct VerificationView: Codable, Hashable, Identifiable, Sendable {
    var issuer: String
    var uri: String
    var isValid: Bool
    var createdAt: String?
    var issuerDisplayName: String?
    var issuerHandle: String?
    var id: String { uri }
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

/// `app.bsky.embed.gallery#viewImage` — the newer multi-image embed. Same idea as
/// `embed.images`, but the items live under `items` and the small one is `thumbnail`.
struct EmbedGalleryImageView: Codable, Hashable, Sendable {
    var thumbnail: String?
    var fullsize: String?
    var alt: String?
    var aspectRatio: AspectRatio?

    var asImageView: EmbedImageView {
        EmbedImageView(thumb: thumbnail, fullsize: fullsize, alt: alt, aspectRatio: aspectRatio)
    }
}

struct EmbedCaptionView: Codable, Hashable, Sendable {
    var lang: String?
    var file: String?
}

struct AspectRatio: Codable, Hashable, Sendable {
    var width: Int
    var height: Int
    var ratio: Double { height > 0 ? Double(width) / Double(height) : 1 }
}

struct EmbedExternalView: Codable, Hashable, Sendable {
    var labels: [ATLabel]?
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
    /// `app.bsky.embed.gallery#view`
    var items: [EmbedGalleryImageView]?
    var external: EmbedExternalView?
    // video view
    var playlist: String?
    var thumbnail: String?
    var alt: String?
    var aspectRatio: AspectRatio?
    /// WebVTT tracks the AppView exposes alongside the HLS playlist.
    var captions: [EmbedCaptionView]?
    // record (quote) + recordWithMedia
    var record: EmbedRecordView?
    var media: EmbedMediaBox?

    enum CodingKeys: String, CodingKey {
        case type = "$type"
        case images, items, external, playlist, thumbnail, alt, aspectRatio, captions, record, media
    }

    // Feed filters, ranking and lookahead all inspect video types. Avoid searching
    // non-video embeds and keep the fallback for alternative view type names.
    static func isVideoType(_ type: String?) -> Bool {
        guard let type else { return false }
        return type == "app.bsky.embed.video#view" || type.contains("embed.video")
    }

    var isVideo: Bool { playlist != nil && Self.isVideoType(type) }

    /// Images from either embed shape: `embed.images` or the newer `embed.gallery`.
    var allImages: [EmbedImageView] {
        if let images, !images.isEmpty { return images }
        return items?.map(\.asImageView) ?? []
    }
}

/// `media` inside recordWithMedia — same shape as EmbedView minus record.
struct EmbedMediaBox: Codable, Hashable, Sendable {
    var type: String?
    var images: [EmbedImageView]?
    var items: [EmbedGalleryImageView]?
    var external: EmbedExternalView?
    var playlist: String?
    var thumbnail: String?
    var aspectRatio: AspectRatio?

    enum CodingKeys: String, CodingKey {
        case type = "$type"
        case images, items, external, playlist, thumbnail, aspectRatio
    }

    var allImages: [EmbedImageView] {
        if let images, !images.isEmpty { return images }
        return items?.map(\.asImageView) ?? []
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

    var isNotFound: Bool { type?.hasSuffix("notFoundPost") == true || type?.hasSuffix("#viewNotFound") == true }
    var isBlocked: Bool { type?.hasSuffix("blockedPost") == true || type?.hasSuffix("#viewBlocked") == true }
}

// MARK: - Post

struct PostRecord: Codable, Hashable, Sendable {
    var type: String?
    var tags: [String]?
    var text: String?
    var createdAt: String?
    var facets: [Facet]?
    var reply: ReplyRef?
    var langs: [String]?
    var labels: SelfLabels?
    /// The embed as the author wrote it — only its kind and what it points at. The AppView's
    /// hydrated `embed` view is what gets drawn; this is how a deeply nested quote, which the
    /// AppView sends without its embeds, knows it had one.
    var embed: RawEmbed?

    enum CodingKeys: String, CodingKey {
        case type = "$type"
        case text, createdAt, facets, reply, langs, labels, embed, tags
    }
}

/// Just enough of a record's own embed to know what it was. Decoded leniently: an embed shape
/// this doesn't expect must never cost the whole post.
struct RawEmbed: Codable, Hashable, Sendable {
    var type: String?
    /// The quoted record's URI, for `embed.record` and `embed.recordWithMedia`.
    var recordUri: String?

    // Only the author's own blobs count. Neither a quoted post nor a link preview
    // establishes that this post uploaded the same file.
    struct Blob: Codable, Hashable, Sendable {
        struct Ref: Codable, Hashable, Sendable {
            let link: String
            enum CodingKeys: String, CodingKey { case link = "$link" }
        }
        var ref: Ref?
    }
    struct Photo: Codable, Hashable, Sendable { var image: Blob? }
    struct Media: Codable, Hashable, Sendable {
        var images: [Photo]?
        var items: [Photo]?
        var video: Blob?
    }
    var media: Media?

    private enum CodingKeys: String, CodingKey {
        case type = "$type"
        case record, media
    }

    private enum RecordKeys: String, CodingKey { case uri, record }

    init(type: String? = nil, recordUri: String? = nil) {
        self.type = type
        self.recordUri = recordUri
    }

    init(from decoder: Decoder) throws {
        guard let c = try? decoder.container(keyedBy: CodingKeys.self) else { return }
        type = (try? c.decodeIfPresent(String.self, forKey: .type)) ?? nil
        if type == "app.bsky.embed.recordWithMedia" {
            media = try? c.decode(Media.self, forKey: .media)
        } else if ["app.bsky.embed.images", "app.bsky.embed.gallery", "app.bsky.embed.video"].contains(type ?? "") {
            media = try? Media(from: decoder)
        }
        // Most photo and video embeds have no quote. Avoid throwing a
        // missing-key error for each one during feed decoding.
        guard c.contains(.record),
              let record = try? c.nestedContainer(keyedBy: RecordKeys.self, forKey: .record) else { return }
        recordUri = (try? record.decodeIfPresent(String.self, forKey: .uri)) ?? nil
        if recordUri == nil, record.contains(.record), let inner = try? record.nestedContainer(keyedBy: RecordKeys.self, forKey: .record) {
            recordUri = (try? inner.decodeIfPresent(String.self, forKey: .uri)) ?? nil
        }
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encodeIfPresent(type, forKey: .type)
        if type == "app.bsky.embed.recordWithMedia" {
            try c.encodeIfPresent(media, forKey: .media)
        } else {
            try media?.encode(to: encoder)
        }
        if let recordUri {
            var record = c.nestedContainer(keyedBy: RecordKeys.self, forKey: .record)
            try record.encode(recordUri, forKey: .uri)
        }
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
    // A post is passed to the title, media, actions and every row that
    // references it. Share the nested records until a copy actually changes.
    private struct Fields: Codable, Hashable, Sendable {
        var uri: String
        var cid: String
        var author: ProfileViewBasic
        var record: PostRecord?
        var embed: EmbedView?
        var replyCount: Int?
        var repostCount: Int?
        var likeCount: Int?
        var quoteCount: Int?
        var bookmarkCount: Int?
        var indexedAt: String?
        var editedAt: String?
        var labels: [ATLabel]?
        var viewer: ViewerState?
    }

    // Storage never escapes. All writes go through the uniqueness check
    // below, including nested mutations such as post.viewer?.like = uri.
    private final class Storage: @unchecked Sendable {
        var fields: Fields
        init(_ fields: Fields) { self.fields = fields }
    }

    private var storage: Storage
    private var fields: Fields {
        _read { yield storage.fields }
        _modify {
            if !isKnownUniquelyReferenced(&storage) { storage = Storage(storage.fields) }
            yield &storage.fields
        }
    }

    init(uri: String, cid: String, author: ProfileViewBasic,
         record: PostRecord? = nil, embed: EmbedView? = nil, replyCount: Int? = nil,
         repostCount: Int? = nil, likeCount: Int? = nil, quoteCount: Int? = nil,
         bookmarkCount: Int? = nil, indexedAt: String? = nil, editedAt: String? = nil,
         labels: [ATLabel]? = nil, viewer: ViewerState? = nil) {
        storage = Storage(Fields(
            uri: uri, cid: cid, author: author,
            record: record, embed: embed, replyCount: replyCount,
            repostCount: repostCount, likeCount: likeCount, quoteCount: quoteCount,
            bookmarkCount: bookmarkCount, indexedAt: indexedAt, editedAt: editedAt,
            labels: labels, viewer: viewer))
    }

    init(from decoder: Decoder) throws { storage = Storage(try Fields(from: decoder)) }
    func encode(to encoder: Encoder) throws { try fields.encode(to: encoder) }

    /// A retained snapshot forces a copy on any subsequent write, including nested edits.
    func sharesStorage(with other: Self) -> Bool { storage === other.storage }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.sharesStorage(with: rhs) || lhs.fields == rhs.fields
    }

    func hash(into hasher: inout Hasher) { hasher.combine(uri) }

    var uri: String {
        _read { yield fields.uri }
        _modify { yield &fields.uri }
    }
    var cid: String {
        _read { yield fields.cid }
        _modify { yield &fields.cid }
    }
    var author: ProfileViewBasic {
        _read { yield fields.author }
        _modify { yield &fields.author }
    }
    var record: PostRecord? {
        _read { yield fields.record }
        _modify { yield &fields.record }
    }
    var embed: EmbedView? {
        _read { yield fields.embed }
        _modify { yield &fields.embed }
    }
    var replyCount: Int? {
        _read { yield fields.replyCount }
        _modify { yield &fields.replyCount }
    }
    var repostCount: Int? {
        _read { yield fields.repostCount }
        _modify { yield &fields.repostCount }
    }
    var likeCount: Int? {
        _read { yield fields.likeCount }
        _modify { yield &fields.likeCount }
    }
    var quoteCount: Int? {
        _read { yield fields.quoteCount }
        _modify { yield &fields.quoteCount }
    }
    var bookmarkCount: Int? {
        _read { yield fields.bookmarkCount }
        _modify { yield &fields.bookmarkCount }
    }
    var indexedAt: String? {
        _read { yield fields.indexedAt }
        _modify { yield &fields.indexedAt }
    }
    var editedAt: String? {
        _read { yield fields.editedAt }
        _modify { yield &fields.editedAt }
    }
    var labels: [ATLabel]? {
        _read { yield fields.labels }
        _modify { yield &fields.labels }
    }
    var viewer: ViewerState? {
        _read { yield fields.viewer }
        _modify { yield &fields.viewer }
    }
    var id: String { uri }

    var text: String { record?.text ?? "" }
}

/// For paged lists of original posts only. Reposts in home feeds have
/// distinct slot IDs and must not be collapsed by URI.
struct PostPageIndex {
    private var seen = Set<String>()

    mutating func newPosts(_ page: [PostView], reset: Bool = false) -> [PostView] {
        if reset { seen.removeAll(keepingCapacity: true) }
        return page.filter { seen.insert($0.uri).inserted }
    }
}

struct FeedViewPost: Codable, Hashable, Identifiable, Sendable {
    // A hydrated feed row contains up to three full posts. Keep the array
    // compact and share immutable parts across filters, pages and SwiftUI.
    private final class Part<Value: Sendable>: Sendable {
        let value: Value
        init(_ value: Value) { self.value = value }
    }

    private var content: PostView
    private var context: Part<FeedReplyRef>?
    private var source: Part<FeedReason>?
    private(set) var id: String

    init(post: PostView, reply: FeedReplyRef? = nil, reason: FeedReason? = nil) {
        content = post
        context = reply.map(Part.init)
        source = reason.map(Part.init)
        id = Self.slot(post.uri, reason?.by?.did)
    }

    private static func slot(_ uri: String, _ did: String?) -> String {
        "\(uri)|\(did ?? "")"
    }

    var post: PostView {
        get { content }
        set {
            content = newValue
            id = Self.slot(newValue.uri, reason?.by?.did)
        }
    }
    var reply: FeedReplyRef? {
        get { context?.value }
        set { context = newValue.map(Part.init) }
    }
    var reason: FeedReason? {
        get { source?.value }
        set {
            source = newValue.map(Part.init)
            id = Self.slot(post.uri, newValue?.by?.did)
        }
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.content == rhs.content &&
        (lhs.context === rhs.context || lhs.reply == rhs.reply) &&
        (lhs.source === rhs.source || lhs.reason == rhs.reason)
    }

    func hash(into hasher: inout Hasher) { hasher.combine(id) }

    private enum CodingKeys: CodingKey { case post, reply, reason }

    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(post: fields.decode(PostView.self, forKey: .post),
                      reply: fields.decodeIfPresent(FeedReplyRef.self, forKey: .reply),
                      reason: fields.decodeIfPresent(FeedReason.self, forKey: .reason))
    }

    func encode(to encoder: Encoder) throws {
        var fields = encoder.container(keyedBy: CodingKeys.self)
        try fields.encode(post, forKey: .post)
        try fields.encodeIfPresent(reply, forKey: .reply)
        try fields.encodeIfPresent(reason, forKey: .reason)
    }
}

/// Thread membership comes from reply references, never from a quote or reply count.
struct FeedThreadContext: Equatable, Sendable {
    enum Kind: Sendable { case start, continuation, reply, nestedReply }
    let kind: Kind
    let handle: String?
    let parentURI: String?

    var title: String {
        switch kind {
        case .start: "Thread start"
        case .continuation: "In thread"
        case .reply: handle.map { "Replying to @\($0)" } ?? "Reply"
        case .nestedReply: handle.map { "Thread reply to @\($0)" } ?? "Thread reply"
        }
    }
}

extension FeedViewPost {
    private var parentURI: String? { post.record?.reply?.parent.uri ?? context?.value.parent?.uri }

    var threadRootURI: String? { post.record?.reply?.root.uri ?? context?.value.root?.uri }

    func threadContext(roots: Set<String>) -> FeedThreadContext? {
        guard post.record?.reply != nil || context?.value.parent != nil || context?.value.root != nil else {
            guard roots.contains(post.uri) else { return nil }
            return FeedThreadContext(kind: .start, handle: nil, parentURI: nil)
        }
        // Read only the metadata we display. The hydrated parent and root can each
        // contain an entire gallery and quoted post.
        let parent = parentURI
        let authorDID = context?.value.parent?.author?.did ?? parent.flatMap(ATUri.init)?.did
        let sameAuthor = authorDID == post.author.did
        let kind: FeedThreadContext.Kind
        if sameAuthor {
            kind = .continuation
        } else if context?.value.parent?.record?.reply != nil {
            kind = .nestedReply
        } else if let parent, let root = threadRootURI, parent != root {
            kind = .nestedReply
        } else {
            kind = .reply
        }
        return FeedThreadContext(kind: kind, handle: context?.value.parent?.author?.handle, parentURI: parent)
    }

    /// A downward line promises the very next visible row replies to this one.
    func hasDirectReply(_ next: FeedViewPost) -> Bool {
        next.parentURI == post.uri
    }

    /// Chronological feeds can show the child first. Siblings are separate conversations.
    func isConnected(to neighbor: FeedViewPost) -> Bool {
        hasDirectReply(neighbor) || neighbor.hasDirectReply(self)
    }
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
    var viewer: GeneratorViewerState?
    var id: String { uri }
}

struct GeneratorViewerState: Codable, Hashable, Sendable {
    /// at-uri of my like on this feed.
    var like: String?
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

/// A single snapshot for both the conversation and its reply previews.
struct ChatTranscript {
    let messages: [MessageView]
    private let offsets: [String: Int]

    init(_ messages: [MessageView] = []) {
        self.messages = messages
        offsets = Dictionary(messages.indices.lazy.map { (messages[$0].id, $0) },
                             uniquingKeysWith: { first, _ in first })
    }

    func message(id: String) -> MessageView? { offsets[id].map { messages[$0] } }
}

struct MessageView: Codable, Hashable, Identifiable, Sendable {
    var id: String
    var rev: String?
    var text: String?
    var facets: [Facet]?
    var sender: MessageSender?
    var sentAt: String?
    var type: String?
    /// Emoji reactions, oldest first.
    var reactions: [MessageReaction]?
    /// DMs can carry a quoted post — the lexicon allows no other kind of attachment.
    var embed: EmbedRecordView?
    var replyTo: MessageReplyRef?

    enum CodingKeys: String, CodingKey {
        case type = "$type"
        case id, rev, text, facets, sender, sentAt, reactions, embed, replyTo
    }

    var isDeleted: Bool { type?.hasSuffix("deletedMessageView") == true }
    struct MessageSender: Codable, Hashable, Sendable { var did: String }

    /// Reactions grouped by emoji, with a count and whether I'm one of them.
    func groupedReactions(mine did: String?) -> [(value: String, count: Int, isMine: Bool)] {
        guard let reactions, !reactions.isEmpty else { return [] }
        var order: [String] = []
        var counts: [String: Int] = [:]
        var mine: Set<String> = []
        for r in reactions {
            if counts[r.value] == nil { order.append(r.value) }
            counts[r.value, default: 0] += 1
            if r.sender?.did == did { mine.insert(r.value) }
        }
        return order.map { ($0, counts[$0] ?? 0, mine.contains($0)) }
    }
}

struct MessageReaction: Codable, Hashable, Sendable {
    var value: String
    var sender: ReactionSender?
    var createdAt: String?

    struct ReactionSender: Codable, Hashable, Sendable { var did: String }
}

struct MessageReplyRef: Codable, Hashable, Sendable {
    var root: String?
    var messageId: String?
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

    /// The same test for a quoted post, which arrives as a record view rather than a post view.
    static func isNsfw(_ record: EmbedRecordView) -> Bool {
        if record.labels?.contains(where: { nsfw.contains($0.val) }) == true { return true }
        if record.value?.labels?.values?.contains(where: { nsfw.contains($0.val) }) == true { return true }
        return record.author?.labels?.contains(where: { nsfw.contains($0.val) }) == true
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
