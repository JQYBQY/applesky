import Foundation
import Observation

/// A source failed and there is no underlying error worth surfacing verbatim.
struct FeedLoadError: LocalizedError {
    var errorDescription: String?
}

/// One source's result from a round of concurrent fetching. Top level, not nested in
/// `FeedStore`: a type nested in a `@MainActor` class inherits that isolation and couldn't
/// be built inside the task group.
private struct SourceFetch: Sendable {
    var key: String
    var page: BskyAPI.FeedPage?
    var message: String?
}

/// Loads and paginates the home feed: a weighted mix of sources (artsky's feed-mix), or the
/// curated guest feed when logged out.
///
/// The mix is served from per-source buffers rather than page-at-a-time. Every source is
/// topped up concurrently once it runs low, and posts are handed out by smooth weighted
/// round-robin, so an even mix really does alternate between feeds and nothing that was
/// fetched is thrown away at a page boundary.
@MainActor
@Observable
final class FeedStore {
    private(set) var items: [FeedViewPost] = []
    private(set) var isLoading = false
    private(set) var isLoadingMore = false
    private(set) var error: String?
    private(set) var reachedEnd = false

    /// How many posts a page aims for before it stops and shows what it has.
    private static let pageTarget = 40
    /// Fetch rounds per page. Filters (media-only, hide-seen) can eat a whole round, so a
    /// page keeps pulling instead of dead-ending the feed — but never forever.
    private static let maxRounds = 4
    /// Posts asked of each source per round.
    private static let fetchLimit = 30
    /// A source is topped up once its buffer drops below this.
    private static let lowWater = 8
    /// Consecutive failures before a source drops out of the mix for this session. One
    /// blip shouldn't cost you a feed.
    private static let failureLimit = 2

    /// Per-source pagination cursors.
    private var cursors: [String: String] = [:]
    private var exhausted: Set<String> = []
    private var failures: [String: Int] = [:]
    /// Fetched and filtered, not yet handed out. A source's page almost never lands on an
    /// exact multiple of its share; the remainder belongs to the next page, not the bin.
    private var pending: [String: [FeedViewPost]] = [:]
    /// Round-robin credit, kept across pages so the split holds over a whole session of
    /// scrolling rather than restarting every page.
    private var credit: [String: Double] = [:]
    private var seenUris = Set<String>()
    private var guestPageIndex = 0
    /// The mix these cursors belong to. Changing what's switched on starts the feed over.
    private var loadedMix = ""
    /// Bumped by every reset; a page still in flight across one is discarded rather than
    /// landing on top of the feed that replaced it.
    private var generation = 0

    let session: SessionStore
    let settings: AppSettings

    init(session: SessionStore, settings: AppSettings) {
        self.session = session
        self.settings = settings
    }

    private func key(_ source: FeedSource) -> String { source.uri ?? "timeline" }

    /// Identity of the current mix — which feeds, at what weights.
    private var mixSignature: String {
        settings.activeFeeds.map { "\($0.source.id)@\($0.weight)" }.joined(separator: "|")
    }

    // MARK: Entry points

    func refresh() async {
        generation += 1
        let gen = generation
        isLoading = true
        error = nil
        resetPaging()
        // A refresh that has been superseded leaves the flags to the one that replaced it.
        defer { if gen == generation { isLoading = false; isLoadingMore = false } }
        do {
            let page = try await loadPage(gen)
            guard gen == generation else { return }
            items = page
        } catch is CancellationError {
        } catch {
            guard gen == generation else { return }
            self.error = friendlyError(error)
        }
    }

    func loadMore() async {
        // The panel's − / + changed the mix under us: start over rather than paginating a
        // mix that no longer exists.
        guard loadedMix == mixSignature else { return await refresh() }
        guard !isLoading, !isLoadingMore, !reachedEnd else { return }
        let gen = generation
        isLoadingMore = true
        defer { if gen == generation { isLoadingMore = false } }
        do {
            let page = try await loadPage(gen)
            guard gen == generation else { return }
            items += page
            error = nil
        } catch is CancellationError {
        } catch {
            guard gen == generation else { return }
            self.error = friendlyError(error)
        }
    }

    private func resetPaging() {
        cursors = [:]
        exhausted = []
        failures = [:]
        pending = [:]
        credit = [:]
        seenUris = []
        guestPageIndex = 0
        reachedEnd = false
        loadedMix = mixSignature
    }

    // MARK: Loading

    private func loadPage(_ gen: Int) async throws -> [FeedViewPost] {
        var out: [FeedViewPost] = []
        var rounds = 0
        while out.count < Self.pageTarget, rounds < Self.maxRounds, !reachedEnd {
            rounds += 1
            let batch = try await nextBatch(gen)
            guard gen == generation else { return [] }
            if batch.isEmpty { break }
            out += batch
        }
        return out
    }

    private func nextBatch(_ gen: Int) async throws -> [FeedViewPost] {
        guard session.isLoggedIn else { return try await guestBatch(gen) }
        return try await mixedBatch(gen, entries: settings.activeFeeds)
    }

    /// One round of the mix: every source that has run low is topped up — all of them at
    /// once, so the slowest feed sets the pace instead of the sum of them — then the
    /// buffers are interleaved by weight.
    private func mixedBatch(_ gen: Int, entries: [FeedMixEntry]) async throws -> [FeedViewPost] {
        guard !entries.isEmpty else { reachedEnd = true; return [] }

        let hungry = entries.filter {
            let k = key($0.source)
            return !exhausted.contains(k) && (pending[k]?.count ?? 0) < Self.lowWater
        }
        if !hungry.isEmpty {
            let fetched = await fetchConcurrently(hungry)
            guard gen == generation else { return [] }
            var failed = 0
            var lastMessage: String?
            for result in fetched {
                if let page = result.page {
                    failures[result.key] = 0
                    // Filtering on the way *in* means the weights govern posts you can
                    // actually see: a feed that's mostly text still pulls its share under
                    // a media-only filter instead of quietly shrinking.
                    pending[result.key, default: []] += filter(page.feed)
                    // No cursor, or a page with nothing in it, is the end of that source.
                    if let cursor = page.cursor, !page.feed.isEmpty {
                        cursors[result.key] = cursor
                    } else {
                        exhausted.insert(result.key)
                    }
                } else {
                    failed += 1
                    lastMessage = result.message
                    failures[result.key, default: 0] += 1
                    if failures[result.key, default: 0] >= Self.failureLimit { exhausted.insert(result.key) }
                }
            }
            // Everything failed and there's nothing buffered: that's an error, not the end
            // of the feed. Say so rather than showing an empty "No posts".
            if failed == fetched.count, pending.values.allSatisfy(\.isEmpty) {
                throw FeedLoadError(errorDescription: lastMessage ?? "Couldn't load the feed")
            }
        }

        let out = interleave(entries)
        // Only really the end when every source has run dry — a source that merely failed
        // this round gets another go on the next scroll.
        if out.isEmpty, entries.allSatisfy({ exhausted.contains(key($0.source)) }) { reachedEnd = true }
        return out
    }

    private func fetchConcurrently(_ entries: [FeedMixEntry]) async -> [SourceFetch] {
        await withTaskGroup(of: SourceFetch.self) { group in
            for entry in entries {
                let k = key(entry.source)
                let source = entry.source
                let cursor = cursors[k]
                group.addTask {
                    do {
                        return SourceFetch(key: k, page: try await self.page(source, cursor: cursor))
                    } catch {
                        return SourceFetch(key: k, message: friendlyError(error))
                    }
                }
            }
            var out: [SourceFetch] = []
            for await result in group { out.append(result) }
            return out
        }
    }

    private func page(_ source: FeedSource, cursor: String?) async throws -> BskyAPI.FeedPage {
        let limit = Self.fetchLimit
        if session.isLoggedIn {
            return try await session.withAuthRetry { t in
                if source.kind == .timeline {
                    return try await BskyAPI.timeline(t, limit: limit, cursor: cursor)
                }
                return try await BskyAPI.feed(t, uri: source.uri ?? "", limit: limit, cursor: cursor)
            }
        }
        guard let uri = source.uri else {
            throw FeedLoadError(errorDescription: "Sign in to read this feed")
        }
        return try await BskyAPI.feed(session.transport, uri: uri, limit: limit, cursor: cursor)
    }

    /// Smooth weighted round-robin over the buffers: each source ready to serve builds
    /// credit at its weight, and the one holding the most credit hands over the next post.
    /// A 50/50 mix genuinely alternates instead of running one feed dry before the other
    /// starts, and a source with an empty buffer banks no credit — so it can't come back
    /// and dump a run of posts to "catch up".
    private func interleave(_ entries: [FeedMixEntry]) -> [FeedViewPost] {
        var out: [FeedViewPost] = []
        while out.count < Self.pageTarget {
            let ready = entries.filter { !(pending[key($0.source)]?.isEmpty ?? true) }
            guard !ready.isEmpty else { break }
            let total = Double(ready.reduce(0) { $0 + $1.weight })
            for entry in ready { credit[key(entry.source), default: 0] += Double(entry.weight) }
            guard let pick = ready.max(by: {
                credit[key($0.source), default: 0] < credit[key($1.source), default: 0]
            }) else { break }
            let k = key(pick.source)
            out.append(pending[k, default: []].removeFirst())
            credit[k, default: 0] -= total
        }
        return out
    }

    // MARK: Logged out

    /// Guests can only read public custom feeds — the timeline needs auth — so the mix is
    /// narrowed to those, and the curated artists feed covers everything else.
    private func guestBatch(_ gen: Int) async throws -> [FeedViewPost] {
        let publicFeeds = settings.activeFeeds.filter { $0.source.kind == .custom && $0.source.uri != nil }
        if !publicFeeds.isEmpty, !publicFeeds.allSatisfy({ exhausted.contains(key($0.source)) }) {
            do {
                let batch = try await mixedBatch(gen, entries: publicFeeds)
                if !batch.isEmpty { return batch }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                // Feeds that need auth, or that are simply down, fall through to the
                // curated feed rather than leaving a signed-out visitor with nothing.
            }
            reachedEnd = false
        }
        return try await curatedBatch()
    }

    /// Logged-out feed: recent media posts from the curated artist accounts.
    private func curatedBatch() async throws -> [FeedViewPost] {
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
        return filter(all.sorted { ($0.post.indexedAt ?? "") > ($1.post.indexedAt ?? "") })
    }

    // MARK: Filtering (parity with artsky's client-side feed filters)

    private func filter(_ posts: [FeedViewPost]) -> [FeedViewPost] {
        // Built once per batch: `seenPostUris` runs to 2000 entries, and scanning it as an
        // array for every post is what makes a big page feel like a stall.
        let seen = settings.hideSeen ? Set(settings.seenPostUris) : []
        return posts.filter { item in
            let post = item.post
            // de-dup across pages and mix sources
            guard seenUris.insert(item.id).inserted else { return false }
            // hide reposts from chosen accounts
            if let by = item.reason?.by?.did, item.reason?.isRepost == true,
               settings.hideRepostsFromDids.contains(by) { return false }
            // muted / blocked authors
            if post.author.viewer?.muted == true || post.author.viewer?.blocking != nil { return false }
            // The eye panel's Posts and Content choices.
            if !settings.shows(post) { return false }
            // hide-seen (Home re-tap)
            if settings.hideSeen && seen.contains(post.uri) { return false }
            return true
        }
    }
}

extension AppSettings {
    /// The eye panel's Posts and Content choices for one post: hidden outright in SFW mode, and
    /// filtered by kind. Home's feed and any grid offering the same panel go through this, so
    /// the same setting means the same thing everywhere.
    func shows(_ post: PostView) -> Bool {
        !hidesAsNsfw(post) && showsPostType(post)
    }

    /// The Content choice: in SFW mode a flagged post isn't shown at all. Blurred mode still
    /// shows it, blurred by the card.
    func hidesAsNsfw(_ post: PostView) -> Bool {
        nsfw == .sfw && ContentLabels.isNsfw(post)
    }

    /// The Posts choice: all posts, only ones with media, or only videos.
    func showsPostType(_ post: PostView) -> Bool {
        let media = PostMedia.from(post)
        switch mediaMode {
        case .all: return true
        case .media: return media != nil
        case .video: return media?.isVideo == true
        case .text: return media == nil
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

    /// Media for a post: images, video, or a GIF external — nil for text posts.
    static func from(_ post: PostView) -> PostMedia? {
        from(embed: post.embed)
    }

    static func from(embed: EmbedView?) -> PostMedia? {
        guard let embed else { return nil }
        // `embed.images` and the newer `embed.gallery` both land here.
        let images = embed.allImages
        if !images.isEmpty {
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
            let images = media.allImages
            if !images.isEmpty {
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
        // A GIF posted by anyone, in any client, arrives as an external embed pointing at
        // the image itself (artsky isGifExternalUri parity).
        if let ext = embed.external, isGifExternal(ext.uri) {
            return PostMedia(items: [Item(thumbURL: URL(string: ext.uri), fullURL: URL(string: ext.uri),
                                          alt: ext.description, aspect: 1, isVideo: false, playlistURL: nil)])
        }
        return nil
    }

    /// An external embed that is really a GIF, judged by the URL's own path rather than by
    /// naming any particular host: GIF CDNs hang sizing on the query string
    /// (`…/name.gif?hh=280&ww=498`), which a plain `hasSuffix(".gif")` would miss.
    static func isGifExternal(_ uri: String) -> Bool {
        guard let url = URL(string: uri) else { return uri.lowercased().hasSuffix(".gif") }
        return url.path().lowercased().hasSuffix(".gif")
    }
}
