import Foundation
import Observation

/// Loads and paginates the home feed: a single source, a percentage mix of sources
/// (artsky's feed-mix), or the curated guest feed when logged out.
@MainActor
@Observable
final class FeedStore {
    private(set) var items: [FeedViewPost] = []
    private(set) var isLoading = false
    private(set) var isLoadingMore = false
    private(set) var error: String?
    private(set) var reachedEnd = false

    /// Per-source cursors (mix mode) or single cursor.
    private var cursors: [String: String] = [:]
    private var exhausted: Set<String> = []
    private var seenUris = Set<String>()

    let session: SessionStore
    let settings: AppSettings

    init(session: SessionStore, settings: AppSettings) {
        self.session = session
        self.settings = settings
    }

    private var mixEntries: [FeedMixEntry] {
        if settings.feedMixEnabled, !settings.feedMix.isEmpty { return settings.feedMix }
        return [FeedMixEntry(source: settings.selectedFeed, percent: 100)]
    }

    func refresh() async {
        guard !isLoading else { return }
        isLoading = true
        error = nil
        cursors = [:]
        exhausted = []
        seenUris = []
        reachedEnd = false
        defer { isLoading = false }
        do {
            items = try await loadPage()
        } catch is CancellationError {
        } catch {
            self.error = friendlyError(error)
        }
    }

    func loadMore() async {
        guard !isLoading, !isLoadingMore, !reachedEnd, !items.isEmpty else { return }
        isLoadingMore = true
        defer { isLoadingMore = false }
        do {
            let page = try await loadPage()
            if page.isEmpty { reachedEnd = true }
            items += page
        } catch is CancellationError {
        } catch {
            self.error = friendlyError(error)
        }
    }

    // MARK: Loading

    private func loadPage() async throws -> [FeedViewPost] {
        let raw: [FeedViewPost]
        if session.isLoggedIn {
            raw = try await loadMixedPage()
        } else if settings.selectedFeed.kind == .custom, let uri = settings.selectedFeed.uri {
            // Guests can browse public custom feeds via the AppView; feeds that require
            // auth (or error out) fall back to the curated artists feed.
            let key = uri
            guard !exhausted.contains(key) else { return [] }
            do {
                let page = try await BskyAPI.feed(session.transport, uri: uri, limit: 30, cursor: cursors[key])
                if let c = page.cursor { cursors[key] = c } else { exhausted.insert(key) }
                raw = page.feed
            } catch let e as XRPCError where e.status >= 500 || e.status == 401 || e.status == 403 {
                raw = try await loadGuestPage()
            }
        } else {
            raw = try await loadGuestPage()
        }
        return filter(raw)
    }

    /// Weighted interleave of all mix sources, one page per source per call (artsky getMixedFeed).
    private func loadMixedPage() async throws -> [FeedViewPost] {
        let entries = mixEntries.filter { $0.percent > 0 }
        guard !entries.isEmpty else { return [] }

        var buckets: [[FeedViewPost]] = []
        for entry in entries {
            let key = entry.source.uri ?? "timeline"
            if exhausted.contains(key) { buckets.append([]); continue }
            let fetchCount = max(10, 30 * entry.percent / 100)
            do {
                let page: BskyAPI.FeedPage = try await session.withAuthRetry { [cursor = cursors[key]] t in
                    if entry.source.kind == .timeline {
                        return try await BskyAPI.timeline(t, limit: fetchCount, cursor: cursor)
                    } else {
                        return try await BskyAPI.feed(t, uri: entry.source.uri ?? "", limit: fetchCount, cursor: cursor)
                    }
                }
                if let c = page.cursor { cursors[key] = c } else { exhausted.insert(key) }
                buckets.append(page.feed)
            } catch {
                if entries.count == 1 { throw error }
                buckets.append([]) // one failing source shouldn't sink the mix
            }
        }
        if buckets.allSatisfy(\.isEmpty) { reachedEnd = true; return [] }

        // Weighted round-robin interleave.
        var out: [FeedViewPost] = []
        var idx = Array(repeating: 0, count: buckets.count)
        var credit = entries.map { Double($0.percent) }
        while out.count < 60 {
            guard let best = (0..<buckets.count)
                .filter({ idx[$0] < buckets[$0].count })
                .max(by: { credit[$0] < credit[$1] }) else { break }
            out.append(buckets[best][idx[best]])
            idx[best] += 1
            credit[best] -= 100.0 / Double(max(entries[best].percent, 1))
        }
        return out
    }

    /// Logged-out feed: recent media posts from the curated artist accounts.
    private var guestPageIndex = 0
    private func loadGuestPage() async throws -> [FeedViewPost] {
        let pageSize = 6
        let start = guestPageIndex * pageSize
        let handles = GuestFeed.accounts.map(\.handle)
        guard start < handles.count else { reachedEnd = true; return [] }
        guestPageIndex += 1
        let slice = handles[start..<min(start + pageSize, handles.count)]
        let t = session.transport
        var all: [FeedViewPost] = []
        await withTaskGroup(of: [FeedViewPost].self) { group in
            for handle in slice {
                group.addTask {
                    (try? await BskyAPI.authorFeed(t, actor: handle, filter: "posts_with_media", limit: 10))?.feed ?? []
                }
            }
            for await feed in group { all += feed }
        }
        return all.sorted { ($0.post.indexedAt ?? "") > ($1.post.indexedAt ?? "") }
    }

    // MARK: Filtering (parity with artsky's client-side feed filters)

    private func filter(_ posts: [FeedViewPost]) -> [FeedViewPost] {
        posts.filter { item in
            let post = item.post
            // de-dup across pages and mix sources
            guard !seenUris.contains(item.id) else { return false }
            seenUris.insert(item.id)
            // hide reposts from chosen accounts
            if let by = item.reason?.by?.did, item.reason?.isRepost == true,
               settings.hideRepostsFromDids.contains(by) { return false }
            // muted / blocked authors
            if post.author.viewer?.muted == true || post.author.viewer?.blocking != nil { return false }
            // NSFW hard-hide in SFW mode
            if settings.nsfw == .sfw && ContentLabels.isNsfw(post) { return false }
            // media mode
            let media = PostMedia.from(post)
            switch settings.mediaMode {
            case .all: break
            case .media: if media == nil { return false }
            case .video: if media?.isVideo != true { return false }
            case .text: if media != nil { return false }
            }
            // hide-seen (Home re-tap)
            if settings.hideSeen && settings.seenPostUris.contains(post.uri) { return false }
            return true
        }
    }
}

func friendlyError(_ error: Error) -> String {
    if let e = error as? XRPCError {
        if e.code == "RateLimitExceeded" { return "Rate limited by Bluesky — try again in a moment." }
        return e.errorDescription ?? "Request failed"
    }
    if (error as? URLError) != nil { return "Network error — check your connection." }
    return error.localizedDescription
}

// MARK: - Media extraction (parity with getPostMediaInfo/getPostAllMedia)

struct PostMedia: Hashable, Sendable, Identifiable {
    var id: String { items.first?.thumbURL?.absoluteString ?? items.first?.playlistURL?.absoluteString ?? "media" }
    struct Item: Hashable, Sendable {
        var thumbURL: URL?
        var fullURL: URL?
        var alt: String?
        var aspect: Double  // width / height
        var isVideo: Bool
        var playlistURL: URL?
    }
    var items: [Item]
    var isVideo: Bool { items.first?.isVideo == true }
    var firstAspect: Double { items.first?.aspect ?? 1 }

    /// Media for a post: images, video, or a GIF external (Tenor) — nil for text posts.
    static func from(_ post: PostView) -> PostMedia? {
        from(embed: post.embed)
    }

    static func from(embed: EmbedView?) -> PostMedia? {
        guard let embed else { return nil }
        if let images = embed.images, !images.isEmpty {
            return PostMedia(items: images.map { img in
                Item(thumbURL: img.thumb.flatMap(URL.init(string:)),
                     fullURL: (img.fullsize ?? img.thumb).flatMap(URL.init(string:)),
                     alt: img.alt, aspect: img.aspectRatio?.ratio ?? 1, isVideo: false, playlistURL: nil)
            })
        }
        if embed.isVideo {
            return PostMedia(items: [Item(thumbURL: embed.thumbnail.flatMap(URL.init(string:)),
                                          fullURL: nil, alt: embed.alt,
                                          aspect: embed.aspectRatio?.ratio ?? (16.0 / 9),
                                          isVideo: true,
                                          playlistURL: embed.playlist.flatMap(URL.init(string:)))])
        }
        // recordWithMedia: use the media half
        if let media = embed.media {
            if let images = media.images, !images.isEmpty {
                return PostMedia(items: images.map { img in
                    Item(thumbURL: img.thumb.flatMap(URL.init(string:)),
                         fullURL: (img.fullsize ?? img.thumb).flatMap(URL.init(string:)),
                         alt: img.alt, aspect: img.aspectRatio?.ratio ?? 1, isVideo: false, playlistURL: nil)
                })
            }
            if media.type?.contains("embed.video") == true, let playlist = media.playlist {
                return PostMedia(items: [Item(thumbURL: media.thumbnail.flatMap(URL.init(string:)),
                                              fullURL: nil, alt: nil,
                                              aspect: media.aspectRatio?.ratio ?? (16.0 / 9),
                                              isVideo: true, playlistURL: URL(string: playlist))])
            }
        }
        // GIFs shared via Tenor external embeds (artsky isGifExternalUri parity)
        if let ext = embed.external, isGifExternal(ext.uri) {
            return PostMedia(items: [Item(thumbURL: URL(string: ext.uri), fullURL: URL(string: ext.uri),
                                          alt: ext.description, aspect: 1, isVideo: false, playlistURL: nil)])
        }
        return nil
    }

    static func isGifExternal(_ uri: String) -> Bool {
        uri.contains("media.tenor.com") || uri.lowercased().hasSuffix(".gif")
    }
}
