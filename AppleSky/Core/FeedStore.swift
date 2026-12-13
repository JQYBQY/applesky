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
    /// A missing page and message means the individual request was cancelled.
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
    /// Set access is for the refresh-merge tests; production code assigns pages internally.
    var items: [FeedViewPost] = []
    private(set) var isLoading = false
    private(set) var isLoadingMore = false
    private(set) var error: String?
    private(set) var reachedEnd = false

    /// How many posts a page aims for before it stops and shows what it has.
    private static let pageTarget = 60
    /// Fetch rounds per page. Filters (media-only, hide-seen) can wipe whole fetches, so a
    /// page keeps pulling instead of dead-ending the feed — but never forever.
    private static let maxRounds = 10
    /// Extra rounds when hide-seen is eating almost everything on each fetch.
    private static let maxRoundsHidingSeen = 20
    /// Posts asked of each source per round.
    private static let fetchLimit = 40
    /// A source is topped up once its buffer drops below this.
    private static let lowWater = 24
    /// How far ahead of the viewport we decode thumbs / warm video playlists.
    private static let mediaPrefetchCount = 24
    /// Consecutive failures before a source drops out of the mix until the next page. One
    /// blip shouldn't cost you a feed — and a page later, it gets another go.
    private static let failureLimit = 2
    /// How many posts behind its share a source may fall before the mix stops letting it slip.
    private static let maxCatchUp: Double = 2
    /// Posts kept in `items` after a pull-to-refresh that merges — scroll position and
    /// already-loaded history survive instead of paying for the whole feed again.
    static let maxLoadedItems = 600
    /// When a page lands empty without the feed being over, this many self-retries re-arm
    /// pagination. The grid's bottom sentinel only fires on *appear* — if nothing was
    /// appended it never re-appears, and the feed used to sit dead at the bottom.
    private static let maxEmptyRetries = 2

    /// Per-source pagination cursors.
    private var cursors: [String: String] = [:]
    /// Sources that are genuinely out of posts (no cursor left).
    /// internal: exercised directly by the paging tests.
    var exhausted: Set<String> = []
    /// Sources parked after repeated failures — unlike `exhausted`, they come back on the
    /// next page load.
    var dropped: Set<String> = []
    private var failures: [String: Int] = [:]
    /// Fetched and filtered, not yet handed out. A source's page almost never lands on an
    /// exact multiple of its share; the remainder belongs to the next page, not the bin.
    var pending: [String: [FeedViewPost]] = [:]
    /// Posts handed out per source, kept across pages so the split holds over a whole session of
    /// scrolling rather than restarting every page.
    var served: [String: Double] = [:]
    var seenUris = Set<String>()
    private var guestPageIndex = 0
    private var guestCatalog: DiscoveryCatalog?
    private var checkedCatalog = false
    private var guestOffset = 0
    /// The mix these cursors belong to. Changing what's switched on starts the feed over.
    private var loadedMix = ""
    /// The mix the posts currently in `items` were served under — a refresh may only merge
    /// into them when it's still the same feed set.
    private var itemsMix = ""
    /// Bumped by every reset; a page still in flight across one is discarded rather than
    /// landing on top of the feed that replaced it.
    private var generation = 0
    /// Consecutive pages that ended up serving nothing (see `maxEmptyRetries`).
    private var emptyRetryCount = 0
    /// Only the current generation can mark its page interrupted. Keep any
    /// successful siblings, but don't automatically re-request a cancelled source.
    private var pageInterrupted = false

    /// The account's saved feeds, for the switcher.
    private(set) var savedFeeds: [FeedSource] = []
    /// Feed pictures by URI, built-ins included, so a post's feed badge can show them.
    private(set) var feedAvatars: [String: String] = [:]
    /// Which feed each post was served from, by item id. Untracked: it's written as posts are
    /// handed out, and `items` changing is what redraws the feed anyway.
    @ObservationIgnored private var sourceIds: [String: String] = [:]
    /// Read posts taken out of the feed by "Hide read posts".
    private(set) var hiddenRead: Set<String> = []

    /// A store and its cursors, pending posts and visible history belong to one
    /// viewer. A guest and a signed-in viewer can have identical feed settings.
    private let viewerDid: String?
    var isCurrentViewer: Bool { session.active?.did == viewerDid }

    let session: SessionStore
    let settings: AppSettings
    /// Which set of feeds this store reads: Home's, or one post at a time's.
    let channel: FeedChannel

    init(session: SessionStore, settings: AppSettings, channel: FeedChannel = .home) {
        self.viewerDid = session.active?.did
        self.session = session
        self.settings = settings
        self.channel = channel
    }

    /// The feeds switched on for this store.
    private var entries: [FeedMixEntry] { settings.activeFeeds(for: channel) }

    private func key(_ source: FeedSource) -> String { source.uri ?? "timeline" }

    /// Identity of the current mix — which feeds, at what weights.
    private var mixSignature: String {
        entries.map { "\($0.source.id)@\($0.weight)" }.joined(separator: "|")
    }

    // MARK: Entry points

    /// Reloads the feed from the top. Pull-to-refresh passes `hidingRead: true` so everything
    /// already read drops out — same as the eye button, without needing a separate tap.
    /// `keepingLoaded` merges the fresh page ahead of the posts already served instead of
    /// replacing them, so a refresh never costs you your scroll history.
    func refresh(hidingRead: Bool = false, keepingLoaded: Bool = false) async {
        guard isCurrentViewer, !Task.isCancelled else { return }
        // Hiding the last visible card removes the refresh control and cancels
        // its task. Apply the visible snapshot only once the replacement arrives.
        let readSnapshot = hidingRead ? Set(settings.seenPostUris) : nil
        if hidingRead { settings.hideSeen = true }
        generation += 1
        let gen = generation
        isLoading = true
        error = nil
        resetPaging()
        do {
            let page = try await loadPage(gen)
            guard gen == generation else { return }
            if let readSnapshot, settings.hideSeen { hiddenRead = readSnapshot }
            let sameMix = itemsMix == mixSignature
            if keepingLoaded || pageInterrupted, sameMix, !items.isEmpty {
                items = mergedItems(page)
            } else {
                items = page
                itemsMix = mixSignature
            }
            InteractionStore.shared.reconcile(with: page.map(\.post))
            Self.prefetchMedia(page)
        } catch {
            guard gen == generation else { return }
            // resetPaging cleared the deduplication set, but the old page is
            // still visible. A subsequent bottom load can fetch those IDs again.
            if itemsMix == mixSignature { reserveVisibleHistory() }
            guard isCurrentViewer, let message = friendlyError(error), !Task.isCancelled else {
                isLoading = false
                isLoadingMore = false
                return
            }
            self.error = message
        }
        // Clear loading before any top-up: `loadMore` refuses to run while `isLoading`.
        // A refresh that has been superseded leaves the flags to the one that replaced it.
        guard gen == generation else { return }
        isLoading = false
        isLoadingMore = false
        guard !pageInterrupted, !Task.isCancelled, isCurrentViewer else { return }
        // Hiding can leave the first page thin (or empty); keep pulling until there's
        // something to show or every source is truly done.
        if hidingRead {
            while gen == generation, !reachedEnd, shownItems.count < 24 {
                let before = items.count
                await loadMore()
                if items.count == before || pageInterrupted { break }
            }
        } else if gen == generation, !reachedEnd, shownItems.count < Self.pageTarget {
            // Keep a full screenful-plus buffered so the first scrolls never hit a spinner.
            Task { await loadMore() }
        }
    }

    func loadMore() async {
        guard isCurrentViewer, !Task.isCancelled else { return }
        // The panel's − / + changed the mix under us: start over rather than paginating a
        // mix that no longer exists.
        guard loadedMix == mixSignature else { return await refresh() }
        guard !isLoading, !isLoadingMore, !reachedEnd else { return }
        // Sources parked after failures get another go on every new page — "dropped" is a
        // breather, not a sentence.
        if !dropped.isEmpty {
            dropped = []
            failures = failures.mapValues { _ in 0 }
        }
        let gen = generation
        isLoadingMore = true
        defer { if gen == generation { isLoadingMore = false } }
        do {
            let page = try await loadPage(gen)
            guard gen == generation else { return }
            items += page
            if page.isEmpty {
                // Nothing arrived and the feed isn't over: the bottom sentinel won't fire
                // again by itself, so take another swing at it ourselves.
                scheduleBottomRetry(gen)
            } else {
                emptyRetryCount = 0
                InteractionStore.shared.reconcile(with: page.map(\.post))
                Self.prefetchMedia(page)
            }
            error = nil
        } catch {
            guard gen == generation, isCurrentViewer, !Task.isCancelled, let message = friendlyError(error) else { return }
            self.error = message
            scheduleBottomRetry(gen)
        }
    }

    /// One more attempt at loading the bottom of the feed, briefly delayed — transient
    /// emptiness (a filter wiping a whole round, a source hiccup) usually clears in a beat.
    private func scheduleBottomRetry(_ gen: Int) {
        guard emptyRetryCount < Self.maxEmptyRetries, !reachedEnd else { return }
        emptyRetryCount += 1
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(1.5))
            guard let self, gen == self.generation, !self.isLoading, !self.isLoadingMore, !self.reachedEnd else { return }
            await self.loadMore()
        }
    }

    /// The fresh page ahead of the posts already served, old ids re-seeded into `seenUris`
    /// so later pages can't serve anything the merge kept.
    func mergedItems(_ page: [FeedViewPost]) -> [FeedViewPost] {
        let existingIds = reserveVisibleHistory()
        let fresh = page.filter { !existingIds.contains($0.id) }
        var out = fresh + items
        if out.count > Self.maxLoadedItems { out = Array(out.prefix(Self.maxLoadedItems)) }
        return out
    }

    @discardableResult
    private func reserveVisibleHistory() -> Set<String> {
        let ids = Set(items.map(\.id))
        seenUris.formUnion(ids)
        // A top-up may already have buffered some of the old page.
        for key in pending.keys {
            pending[key]?.removeAll { ids.contains($0.id) }
        }
        return ids
    }

    /// Decode upcoming thumbs and warm video playlists so cards arrive painted, not blank.
    private static func prefetchMedia(_ posts: [FeedViewPost]) {
        let slice = posts.suffix(mediaPrefetchCount)
        for item in slice {
            guard let media = PostMedia.from(item.post) else { continue }
            for part in media.items {
                if let thumb = part.thumbURL {
                    ImageLoader.shared.prefetch(thumb, targetWidth: 420)
                }
                if let full = part.fullURL, full != part.thumbURL {
                    ImageLoader.shared.prefetch(full, targetWidth: 420)
                }
                if let playlist = part.playlistURL {
                    VideoWarmup.shared.warm(playlist)
                }
            }
        }
    }

    private func resetPaging() {
        cursors = [:]
        exhausted = []
        dropped = []
        failures = [:]
        pending = [:]
        served = [:]
        seenUris = []
        guestPageIndex = 0
        guestCatalog = nil
        checkedCatalog = false
        guestOffset = 0
        reachedEnd = false
        emptyRetryCount = 0
        loadedMix = mixSignature
    }

    // MARK: Loading

    private func loadPage(_ gen: Int) async throws -> [FeedViewPost] {
        pageInterrupted = false
        let roundLimit = settings.hideSeen ? Self.maxRoundsHidingSeen : Self.maxRounds
        var out: [FeedViewPost] = []
        var rounds = 0
        var emptyStreak = 0
        while out.count < Self.pageTarget, rounds < roundLimit, !reachedEnd {
            rounds += 1
            try Task.checkCancellation()
            guard isCurrentViewer else { throw CancellationError() }
            let batch = try await nextBatch(gen)
            try Task.checkCancellation()
            guard gen == generation else { return [] }
            guard isCurrentViewer else { throw CancellationError() }
            if pageInterrupted {
                if batch.isEmpty && out.isEmpty { throw CancellationError() }
                out += batch
                break
            }
            if batch.isEmpty {
                // A filter-wiped fetch is not the end — keep asking until sources exhaust
                // or we burn the round budget. Breaking on the first empty batch used to
                // leave the feed stuck with posts still sitting in other sources' buffers.
                emptyStreak += 1
                if reachedEnd || emptyStreak >= 3 { break }
                continue
            }
            emptyStreak = 0
            out += batch
            // Render a full catalog batch without waiting for another two network trips.
            if guestCatalog != nil, out.count >= 20 { break }
        }
        return out
    }

    private func nextBatch(_ gen: Int) async throws -> [FeedViewPost] {
        guard session.isLoggedIn else { return try await guestBatch(gen) }
        return try await mixedBatch(gen, entries: entries)
    }

    /// One round of the mix: every source that has run low is topped up — all of them at
    /// once, so the slowest feed sets the pace instead of the sum of them — then the
    /// buffers are interleaved by weight.
    private func mixedBatch(_ gen: Int, entries: [FeedMixEntry]) async throws -> [FeedViewPost] {
        guard !entries.isEmpty else { reachedEnd = true; return [] }

        let hungry = entries.filter {
            let k = key($0.source)
            return !exhausted.contains(k) && !dropped.contains(k) && (pending[k]?.count ?? 0) < Self.lowWater
        }
        if !hungry.isEmpty {
            let fetched = await fetchConcurrently(hungry)
            try Task.checkCancellation()
            guard gen == generation else { return [] }
            guard isCurrentViewer else { throw CancellationError() }
            var anySuccess = false
            var lastMessage: String?
            for result in fetched {
                if let page = result.page {
                    anySuccess = true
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
                } else if let message = result.message {
                    lastMessage = message
                    failures[result.key, default: 0] += 1
                    if failures[result.key, default: 0] >= Self.failureLimit { dropped.insert(result.key) }
                } else {
                    pageInterrupted = true
                }
            }
            // Everything failed and there's nothing buffered: that's an error, not the end
            // of the feed. Say so rather than showing an empty "No posts".
            if !anySuccess, let lastMessage, pending.values.allSatisfy(\.isEmpty) {
                throw FeedLoadError(errorDescription: lastMessage)
            }
        }

        let out = interleave(entries)
        // Only genuinely exhausted sources make this the end — a source that merely failed
        // is parked in `dropped` and comes back with the next page.
        if out.isEmpty {
            if entries.allSatisfy({ exhausted.contains(key($0.source)) }) {
                reachedEnd = true
            } else if entries.allSatisfy({ exhausted.contains(key($0.source)) || dropped.contains(key($0.source)) }),
                      !dropped.isEmpty, pending.values.allSatisfy(\.isEmpty) {
                // Every source either ran dry or is failing — that second kind deserves a
                // message the feed can offer a retry for, not silence.
                throw FeedLoadError(errorDescription: "Some feeds aren't responding — try again in a moment.")
            }
        }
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
                        // A cancelled generator must not cancel Following. The parent
                        // task checks its own cancellation before applying any results.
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
        guard isCurrentViewer else { throw CancellationError() }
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

    /// Weighted fair queuing over the buffers: the next post comes from whichever ready
    /// source has had the least of the feed so far, measured against its weight. Two feeds
    /// switched on really do alternate.
    ///
    /// Sources with an empty buffer are skipped for this hand-out (they'll be topped up on
    /// the next fetch). Aborting the whole round when *any* source was empty used to strand
    /// posts in the other buffers and freeze the feed — especially with hide-seen wiping one
    /// feed's fetches while another still had plenty.
    func interleave(_ entries: [FeedMixEntry]) -> [FeedViewPost] {
        var out: [FeedViewPost] = []
        while out.count < Self.pageTarget {
            // A missing cursor ends fetching, not delivery. The final page of
            // Following must still compete with generators that have another page.
            let ready = entries.filter { !(pending[key($0.source)]?.isEmpty ?? true) }
            guard !ready.isEmpty else { break }
            guard let pick = ready.min(by: { servedRatio(of: $0) < servedRatio(of: $1) }) else { break }
            let k = key(pick.source)
            let post = pending[k, default: []].removeFirst()
            sourceIds[post.id] = k
            out.append(post)
            served[k, default: 0] += 1
            rebalance(ready)
        }
        return out
    }

    /// Posts handed out so far, per unit of weight. Lowest is furthest behind its share.
    private func servedRatio(of entry: FeedMixEntry) -> Double {
        served[key(entry.source), default: 0] / Double(max(entry.weight, 1))
    }

    /// Nothing falls more than a post or two behind. A source that was briefly empty catches up
    /// over the next couple of posts rather than banking a gap it later pays back as a run.
    private func rebalance(_ entries: [FeedMixEntry]) {
        guard let ahead = entries.map({ servedRatio(of: $0) }).max() else { return }
        for entry in entries where servedRatio(of: entry) < ahead - Self.maxCatchUp {
            served[key(entry.source)] = (ahead - Self.maxCatchUp) * Double(max(entry.weight, 1))
        }
    }

    // MARK: Feeds, sources and read posts

    /// The posts the grid and one-post mode actually show: nothing you've hidden, and no read
    /// posts once "Hide read posts" is on.
    var shownItems: [FeedViewPost] {
        guard isCurrentViewer else { return [] }
        let interactions = InteractionStore.shared
        return items.filter { !interactions.isHidden($0.post.uri) && !hiddenRead.contains($0.post.uri) }
    }

    /// Every feed the switcher offers — the built-ins, then the account's saved feeds — with their
    /// pictures once those have loaded.
    var allFeeds: [FeedSource] {
        var feeds = BuiltinFeeds.guestSources
        for f in savedFeeds where !feeds.contains(where: { $0.id == f.id }) {
            feeds.append(f)
        }
        // Anything switched on that isn't in either list — a feed added while signed out, say —
        // still belongs in the switcher.
        for entry in settings.activeFeeds(for: .home) + settings.activeFeeds(for: .onePost)
        where !feeds.contains(where: { $0.id == entry.source.id }) {
            feeds.append(entry.source)
        }
        return feeds.map { withAvatar($0) }
    }

    /// Which feed a post was served from. Nil for the logged-out curated feed, which isn't one.
    func source(of item: FeedViewPost) -> FeedSource? {
        guard let id = sourceIds[item.id] else { return nil }
        let source = savedFeeds.first { $0.id == id }
            ?? BuiltinFeeds.guestSources.first { $0.id == id }
            ?? entries.first { $0.source.id == id }?.source
        return source.map { withAvatar($0) }
    }

    private func withAvatar(_ feed: FeedSource) -> FeedSource {
        guard feed.avatar == nil, let uri = feed.uri, let avatar = feedAvatars[uri] else { return feed }
        var feed = feed
        feed.avatar = avatar
        return feed
    }

    /// "Hide read posts": everything read so far leaves the feed now, and pages loaded from here on
    /// skip read posts too. It's a snapshot, so a post you scroll past afterwards doesn't vanish
    /// out from under your finger.
    func hideRead() {
        settings.hideSeen = true
        hiddenRead = Set(settings.seenPostUris)
        if shownItems.count < 24 { Task { await loadMore() } }
    }

    /// Brings them back. They never left `items`, so it's instant.
    func showRead() {
        settings.hideSeen = false
        hiddenRead = []
    }

    /// The account's saved feeds for the switcher, and pictures for every feed it lists.
    func loadSavedFeeds() async {
        guard isCurrentViewer, !Task.isCancelled else { return }
        if session.isLoggedIn {
            await loadSaved()
        } else {
            savedFeeds = []
        }
        let missing = BuiltinFeeds.guestSources.compactMap(\.uri).filter { feedAvatars[$0] == nil }
        guard !missing.isEmpty else { return }
        let views: [GeneratorView]?
        guard isCurrentViewer, !Task.isCancelled else { return }
        if session.isLoggedIn {
            views = try? await session.withAuthRetry { t in try await BskyAPI.feedGenerators(t, uris: missing) }
        } else {
            views = try? await BskyAPI.feedGenerators(session.transport, uris: missing)
        }
        for view in views ?? [] {
            if let avatar = view.avatar { feedAvatars[view.uri] = avatar }
        }
    }

    private func loadSaved() async {
        // Saved feed URIs live in Bluesky preferences (savedFeedsPrefV2).
        guard let prefs = try? await session.withAuthRetry({ t in try await BskyAPI.preferences(t) }) else { return }
        guard isCurrentViewer, !Task.isCancelled else { return }
        var found: [String] = []
        for p in prefs where p["$type"]?.stringValue == "app.bsky.actor.defs#savedFeedsPrefV2" {
            for item in p["items"]?.arrayValue ?? []
            where item["type"]?.stringValue == "feed" {
                if let v = item["value"]?.stringValue { found.append(v) }
            }
        }
        let uris = Array(found.prefix(25))
        guard !uris.isEmpty else { return }
        var views: [GeneratorView] = []
        if let batch = try? await session.withAuthRetry({ t in try await BskyAPI.feedGenerators(t, uris: uris) }) {
            views = batch
        } else {
            guard isCurrentViewer, !Task.isCancelled else { return }
            // One bad URI can sink the whole batch; ask one at a time instead — all at
            // once, so one slow generator doesn't stall the switcher.
            let byUri = await withTaskGroup(of: (String, GeneratorView?).self) { group in
                for uri in uris {
                    group.addTask { [session] in
                        (uri, try? await session.withAuthRetry { t in try await BskyAPI.feedGenerator(t, uri: uri) })
                    }
                }
                var out: [String: GeneratorView] = [:]
                for await (uri, view) in group {
                    if let view { out[uri] = view }
                }
                return out
            }
            views = uris.compactMap { byUri[$0] }
        }
        let byUri = Dictionary(views.map { ($0.uri, $0) }, uniquingKeysWith: { first, _ in first })
        savedFeeds = uris.compactMap { uri in
            byUri[uri].map {
                FeedSource.fromGenerator($0)
            }
        }
        for view in views {
            if let avatar = view.avatar { feedAvatars[view.uri] = avatar }
        }
    }

    // MARK: Logged out

    /// Guests can only read public custom feeds — the timeline needs auth — so the mix is
    /// narrowed to those, and the curated artists feed covers everything else.
    private func guestBatch(_ gen: Int) async throws -> [FeedViewPost] {
        let publicFeeds = entries.filter { $0.source.kind == .custom && $0.source.uri != nil }
        if !checkedCatalog, !publicFeeds.isEmpty, !publicFeeds.allSatisfy({ exhausted.contains(key($0.source)) }) {
            do {
                let batch = try await mixedBatch(gen, entries: publicFeeds)
                guard gen == generation else { return [] }
                if pageInterrupted || !batch.isEmpty { return batch }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                // Feeds that need auth, or that are simply down, fall through to the
                // curated feed rather than leaving a signed-out visitor with nothing.
            }
            guard gen == generation else { return [] }
            reachedEnd = false
        }
        guard gen == generation, !session.isLoggedIn else { return [] }
        // Pin the index for a paging session so a refresh cannot shift page boundaries.
        if !checkedCatalog {
            let snapshot = await DiscoveryService.shared.catalog()
            try Task.checkCancellation()
            guard gen == generation, !session.isLoggedIn else { return [] }
            guestCatalog = snapshot
            checkedCatalog = true
        }
        if let snapshot = guestCatalog {
            let ids = Array(snapshot.posts.dropFirst(guestOffset).prefix(25))
            guard !ids.isEmpty else { reachedEnd = true; return [] }
            let posts = try? await BskyAPI.posts(session.transport, uris: ids)
            try Task.checkCancellation()
            guard gen == generation, !session.isLoggedIn else { return [] }
            if let posts, !posts.isEmpty {
                guestOffset += ids.count
                reachedEnd = guestOffset == snapshot.posts.count
                let ordered = ids.compactMap { uri in posts.first { $0.uri == uri } }
                return filter(ordered.map { FeedViewPost(post: $0) })
            }
            // The index may point entirely at unavailable posts. Resume live discovery.
            guestCatalog = nil
        }
        return try await curatedBatch(gen)
    }

    /// Logged-out feed: recent media posts from the curated artist accounts.
    private func curatedBatch(_ gen: Int) async throws -> [FeedViewPost] {
        let pageSize = 6
        let start = guestPageIndex * pageSize
        let artists = DiscoveryCatalog.bundledArtists
        guard start < artists.count else { reachedEnd = true; return [] }
        guestPageIndex += 1
        let slice = artists[start..<min(start + pageSize, artists.count)]
        let t = session.transport
        var all: [FeedViewPost] = []
        await withTaskGroup(of: [FeedViewPost].self) { group in
            for did in slice {
                group.addTask {
                    (try? await BskyAPI.authorFeed(t, actor: did, filter: "posts_with_media", limit: 10))?.feed ?? []
                }
            }
            for await feed in group { all += feed }
        }
        try Task.checkCancellation()
        guard gen == generation, !session.isLoggedIn else { return [] }
        return filter(all.sorted { ($0.post.indexedAt ?? "") > ($1.post.indexedAt ?? "") })
    }

    // MARK: Filtering (parity with artsky's client-side feed filters)

    func filter(_ posts: [FeedViewPost]) -> [FeedViewPost] {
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

/// URLSession can return a new NSError with the Swift cancellation domain
/// and code. A type cast alone misses that round trip through Foundation.
private func isCancellation(_ error: Error) -> Bool {
    if error is CancellationError { return true }
    let cancellation = CancellationError() as NSError
    var current = error as NSError
    // Bound the traversal in case an underlying-error chain contains a cycle.
    for _ in 0..<8 {
        switch (current.domain, current.code) {
        case (cancellation.domain, cancellation.code),
             (NSURLErrorDomain, NSURLErrorCancelled),
             (NSCocoaErrorDomain, NSUserCancelledError):
            return true
        default:
            guard let cause = current.userInfo[NSUnderlyingErrorKey] as? NSError else { return false }
            current = cause
        }
    }
    return false
}

/// A cancelled task or dismissed user interaction has no error to present.
func friendlyError(_ error: Error) -> String? {
    if isCancellation(error) { return nil }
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
