import Foundation

extension NotificationView {
    var isPostReaction: Bool {
        switch reason {
        case "like", "repost", "like-via-repost", "repost-via-repost": true
        default: false
        }
    }

    /// Reactions point at another record. Replies, quotes and subscriptions
    /// describe the post itself. Never send a like or follow record to getPosts.
    var postURI: String? {
        if Self.isPostURI(uri) { return uri }
        if let reasonSubject, Self.isPostURI(reasonSubject) { return reasonSubject }
        return nil
    }

    // Rows check this repeatedly while scrolling. Validate the three parts
    // in place instead of splitting and reconstructing an ATUri each time.
    private static func isPostURI(_ value: String) -> Bool {
        let bytes = value.utf8
        guard bytes.starts(with: "at://".utf8) else { return false }
        let path = bytes.dropFirst(5)
        guard let slash = path.firstIndex(of: UInt8(ascii: "/")), slash != path.startIndex else { return false }
        let collection = "/app.bsky.feed.post/".utf8
        guard path[slash...].starts(with: collection) else { return false }
        let key = path[slash...].dropFirst(collection.count)
        return !key.isEmpty && !key.contains(UInt8(ascii: "/"))
    }

    static func previewURIs(_ items: [Self], bundlePosts: Bool = false,
                            excluding known: (String, Self) -> Bool = { _, _ in false }) -> [String] {
        var seen = Set<String>()
        return items.compactMap { item in
            guard !bundlePosts || item.reason != "subscribed-post", let uri = item.postURI,
                  !known(uri, item), seen.insert(uri).inserted else { return nil }
            return uri
        }
    }
}

/// Fill a short viewport first. Once it scrolls, only a forward gesture
/// near the bottom requests another page.
struct NotificationPaging {
    struct Viewport: Equatable {
        let position: Int
        let needsMore: Bool

        init(offset: CGFloat, remaining: CGFloat, content: CGFloat, available: CGFloat) {
            position = NotificationPaging.position(offset: offset, remaining: remaining, lead: max(200, available * 1.5))
            needsMore = available > 0 && content > 0 && content <= available + 1
        }
    }

    private var armed = false
    private var requested = Set<String>()

    mutating func nextCursor(after current: String?, returned: String?) -> String? {
        if let current { requested.insert(current) }
        else { requested.removeAll(); armed = false }
        guard let returned, !returned.isEmpty, !requested.contains(returned) else { return nil }
        return returned
    }

    mutating func beginScroll() { armed = true }
    mutating func endScroll() { armed = false }

    static func position(offset: CGFloat, remaining: CGFloat, lead: CGFloat = 200) -> Int {
        guard offset > 0, remaining < lead else { return 0 }
        return Int(offset / 8)
    }

    mutating func advance(from previous: Int, to next: Int) -> Bool {
        guard armed, next > previous else { return false }
        armed = false
        return true
    }
}

/// Preserve the newest-first server order, including across overlapping pages.
struct NotificationGroup: Identifiable {
    var id: String { first.id }
    let first: NotificationView
    private(set) var items: [NotificationView]
    // Both reaction and subscription bundles keep a stable roster on read.
    private var groupedAuthors: [ProfileViewBasic]?
    private var groupedDIDs: Set<String>?

    private mutating func appendGrouped(_ event: NotificationView) {
        if groupedDIDs == nil {
            groupedDIDs = [first.author.did]
            groupedAuthors = [first.author]
        }
        if groupedDIDs?.insert(event.author.did).inserted == true {
            groupedAuthors?.append(event.author)
        }
        items.append(event)
    }

    static func group(_ notifications: [NotificationView], bundlePosts: Bool = false) -> [Self] {
        var index = Index()
        index.append(notifications, bundlePosts: bundlePosts)
        return index.groups
    }

    /// Hold only grouped events and their insertion points. Loading another page
    /// may extend an earlier row, but never changes where that row started.
    struct Index {
        private var reactions: [String: Int] = [:]
        private var bundleIndex: Int?
        private(set) var groups: [NotificationGroup] = []
        private var seen = Set<String>()

        func contains(_ item: NotificationView) -> Bool { seen.contains(item.id) }

        mutating func append(_ notifications: [NotificationView], bundlePosts: Bool) {
            for n in notifications where seen.insert(n.id).inserted {
                if bundlePosts, n.reason == "subscribed-post" {
                    // Keep the bundle where its newest event landed, even across pages.
                    if let bundleIndex {
                        groups[bundleIndex].appendGrouped(n)
                    } else {
                        bundleIndex = groups.count
                        groups.append(NotificationGroup(first: n, items: [n]))
                    }
                } else if n.isPostReaction, let uri = n.postURI {
                    // Different people reacting to the same post share one row.
                    // Keep its newest position even if another event intervened.
                    let key = n.reason + "|" + uri
                    if let index = reactions[key] {
                        groups[index].appendGrouped(n)
                    } else {
                        reactions[key] = groups.count
                        groups.append(NotificationGroup(first: n, items: [n]))
                    }
                } else if !n.isPostReaction, let previous = groups.last?.first,
                   previous.author.did == n.author.did, previous.reason == n.reason {
                    groups[groups.count - 1].items.append(n)
                } else {
                    groups.append(NotificationGroup(first: n, items: [n]))
                }
            }
        }
    }

    var authors: [ProfileViewBasic] { groupedAuthors ?? [first.author] }

    var hasUnread: Bool { items.contains { $0.isRead == false } }

    var summary: String {
        let count = first.isPostReaction ? 1 : items.count
        switch first.reason {
        case "subscribed-post": return count == 1 ? "posted" : "posted \(count) times"
        case "like": return count == 1 ? "liked your post" : "liked \(count) posts"
        case "repost": return count == 1 ? "reposted your post" : "reposted \(count) posts"
        case "like-via-repost": return count == 1 ? "liked your repost" : "liked \(count) reposts"
        case "repost-via-repost": return count == 1 ? "shared your repost" : "shared \(count) reposts"
        case "follow": return "followed you"
        case "mention": return count == 1 ? "mentioned you" : "mentioned you \(count) times"
        case "reply": return count == 1 ? "replied to your post" : "replied \(count) times"
        case "quote": return count == 1 ? "quoted your post" : "quoted \(count) posts"
        case "starterpack-joined": return "joined via your starter pack"
        case "verified": return "verified you"
        case "unverified": return "removed your verification"
        default: return first.reason.replacingOccurrences(of: "-", with: " ")
        }
    }
}

enum NotificationPage: String, CaseIterable {
    case all, mentions

    static func restored(_ value: String?) -> Self {
        if value == "replies" { return .mentions }
        return value.flatMap(Self.init(rawValue:)) ?? .all
    }

    var title: String {
        switch self {
        case .all: "All"
        case .mentions: "Mentions"
        }
    }
}

enum NotificationStream {
    case all, mentions, newPosts

    var reasons: [String] {
        switch self {
        case .all: []
        case .mentions: ["mention", "reply", "quote"]
        case .newPosts: ["subscribed-post"]
        }
    }
}

/// A fresh screen can display the previous result synchronously. Keep the
/// server order as well as the grouped index so a new first page can join
/// the already paged-in tail without losing its cursor.
struct NotificationSnapshot {
    private(set) var events: [NotificationView] = []
    private(set) var index = NotificationGroup.Index()
    private(set) var subjects: [String: PostView] = [:]
    private(set) var cursor: String?
    private(set) var lastRefresh: Date?
    private var fullRefresh: Date?
    private var version = 0
    var paging = NotificationPaging()

    func needsRefresh(version: Int, now: Date = .now) -> Bool {
        guard let lastRefresh else { return true }
        return self.version != version || now.timeIntervalSince(lastRefresh) >= 60
    }

    func canReusePreviews(now: Date = .now) -> Bool {
        guard let fullRefresh else { return false }
        return now.timeIntervalSince(fullRefresh) < 300
    }

    func missing(_ fresh: [NotificationView], stream: NotificationStream, reuse: Bool) -> [String] {
        NotificationView.previewURIs(fresh, bundlePosts: stream == .all) { uri, item in
            guard reuse, let post = subjects[uri] else { return false }
            return uri != item.uri || item.cid == post.cid
        }
    }

    mutating func apply(_ fresh: [NotificationView], posts: [PostView], stream: NotificationStream,
                        next: String?, returned: String?, reuse: Bool, version: Int, now: Date = .now) {
        let bundle = stream == .all
        if next == nil {
            self.version = version
            lastRefresh = now
            var merged = fresh
            // Only keep a continuous tail. A gap needs the new server cursor.
            if reuse, returned?.isEmpty == false, let last = fresh.last,
               let join = events.firstIndex(where: { $0.id == last.id }), join + 1 < events.count {
                let ids = Set(fresh.map(\.id))
                merged.append(contentsOf: events[(join + 1)...].filter { !ids.contains($0.id) })
            } else {
                cursor = paging.nextCursor(after: nil, returned: returned)
            }
            if !reuse {
                fullRefresh = now
                subjects.removeAll(keepingCapacity: true)
            }
            if events != merged {
                events = merged
                index = NotificationGroup.Index()
                index.append(merged, bundlePosts: bundle)
                if reuse {
                    let current = Set(merged.compactMap(\.postURI))
                    subjects = subjects.filter { current.contains($0.key) }
                    for item in fresh {
                        if let cached = subjects[item.uri], cached.cid != item.cid { subjects[item.uri] = nil }
                    }
                }
            }
        } else {
            events.append(contentsOf: fresh)
            index.append(fresh, bundlePosts: bundle)
            cursor = paging.nextCursor(after: next, returned: returned)
        }
        for post in posts { subjects[post.uri] = post }
    }
}

@MainActor final class NotificationCache {
    private var snapshots: [NotificationStream: NotificationSnapshot] = [:]
    private(set) var version = 0
    var pendingSeenAt: String?

    func invalidate() { version &+= 1 }

    func snapshot(for stream: NotificationStream) -> NotificationSnapshot {
        snapshots[stream] ?? NotificationSnapshot()
    }

    func remember(_ snapshot: NotificationSnapshot, for stream: NotificationStream) {
        // Bound retained history, while allowing unlimited paging on screen.
        guard snapshot.events.count <= 150 else { return }
        snapshots[stream] = snapshot
        snapshots[stream]?.paging.endScroll()
    }
}

/// Rank only the signed-in Following timeline. A repost brings the original into
/// consideration without resetting its age or counting the same post twice.
enum OrbitTrending {
    @MainActor
    static func visible(_ items: [FeedViewPost], settings: AppSettings) -> [FeedViewPost] {
        let hiddenReposts = Set(settings.hideRepostsFromDids)
        let hidden = InteractionStore.shared.hiddenURIs
        let preference = settings.nsfw
        return items.filter { item in
            if let by = item.reason?.by, hiddenReposts.contains(by.did) { return false }
            let post = item.post
            guard !hidden.contains(post.uri) else { return false }
            guard preference != .nsfw, ContentLabels.isNsfw(post) else { return true }
            return NotificationPreviewPolicy.decide(
                restricted: false, sensitive: true, preference: preference,
                hasMedia: PostMedia.source(post.embed) != nil) != .hidden
        }
    }

    @MainActor
    static func load(session: SessionStore, settings: AppSettings) async throws -> [FeedViewPost] {
        guard let viewer = session.activeDid else { throw CancellationError() }
        let sample = try await session.trendingSample()
        try Task.checkCancellation()
        guard session.activeDid == viewer else { throw CancellationError() }
        return ranked(sample, viewer: viewer, hiddenReposts: Set(settings.hideRepostsFromDids))
    }

    static func ranked(_ feed: [FeedViewPost], viewer: String, now: Date = .now,
                       hiddenReposts: Set<String> = []) -> [FeedViewPost] {
        var seen = Set<String>()
        var scored: [(item: FeedViewPost, score: Double, date: Date)] = []
        for item in feed {
            let post = item.post
            guard post.author.did != viewer, allowed(post.author),
                  post.viewer?.threadMuted != true else { continue }
            if let by = item.reason?.by, item.reason?.isRepost == true {
                guard by.did != viewer, allowed(by), !hiddenReposts.contains(by.did) else { continue }
            }
            guard let date = post.record?.createdAt.flatMap(parseISODate) ?? post.indexedAt.flatMap(parseISODate)
            else { continue }
            let hours = now.timeIntervalSince(date) / 3600
            guard hours >= 0, hours <= 48 else { continue }
            let likes = Double(max(0, post.likeCount ?? 0))
            let replies = Double(max(0, post.replyCount ?? 0))
            let shares = Double(max(0, post.repostCount ?? 0)) + Double(max(0, post.quoteCount ?? 0))
            let engagement = likes + 2 * replies + 3 * shares
            guard engagement > 0, seen.insert(post.uri).inserted else { continue }
            // A six-hour buffer stops a single immediate like from dominating.
            scored.append((item, engagement / pow(6 + hours, 1.25), date))
        }
        return scored.sorted {
            if $0.score != $1.score { return $0.score > $1.score }
            if $0.date != $1.date { return $0.date > $1.date }
            return $0.item.post.uri < $1.item.post.uri
        }.map(\.item)
    }

    private static func allowed(_ author: ProfileViewBasic) -> Bool {
        author.viewer?.muted != true && author.viewer?.blockedBy != true && author.viewer?.blocking == nil
    }
}
