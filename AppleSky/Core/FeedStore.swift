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
    var error: Error?
}

/// Failed reads keep their original cursor. Only transient failures get a timer.
struct FeedFailure {
    let message: String
    let attempts: Int
    let retryAt: ContinuousClock.Instant?

    init?(error: Error, previous: FeedFailure?, now: ContinuousClock.Instant = .now) {
        guard let reason = friendlyError(error) else { return nil }
        message = reason
        attempts = (previous?.attempts ?? 0) + 1
        let http = error as? XRPCError
        let transient = http.map { (500...599).contains($0.status) || $0.status == 408 ||
            ($0.status == 429 && $0.retryAfterMs != nil) }
            ?? (error as? URLError).map(XRPCRetryPolicy.isTransient) ?? false
        let minimum = http?.retryAfterMs ?? 0
        if transient, attempts <= 5, minimum != Int.max {
            retryAt = now + .milliseconds(max(minimum, 2_000 << (attempts - 1)))
        } else {
            retryAt = nil
        }
    }
}

/// Shared by Home and Reels. Reposts have distinct row IDs but share a post URI.
/// Record the first occurrence of each, matching the original first(where:) lookups.
struct FeedPositions {
    private(set) var byID: [String: Int] = [:]
    private(set) var byURI: [String: Int] = [:]
    private(set) var roots = Set<String>()

    init(_ rows: [FeedViewPost]) {
        byID.reserveCapacity(rows.count)
        byURI.reserveCapacity(rows.count)
        append(rows, startingAt: 0)
    }

    mutating func append(_ rows: [FeedViewPost], startingAt start: Int) {
        for (offset, row) in rows.enumerated() {
            let index = start + offset
            let id = row.id
            if byID[id] == nil { byID[id] = index }
            if byURI[row.post.uri] == nil { byURI[row.post.uri] = index }
            if let root = row.threadRootURI { roots.insert(root) }
        }
    }

    func firstVisible(in uris: Set<String>) -> Int? {
        uris.lazy.compactMap { byURI[$0] }.min()
    }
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
    var items: [FeedViewPost] = [] {
        didSet {
            visibleCache = nil
            positionCache = nil
            if !appendingPage { layoutID = UUID() }
        }
    }
    @ObservationIgnored private var visibleCache: (hidden: Set<String>, rows: [FeedViewPost])?
    private(set) var isLoading = false
    private(set) var isLoadingMore = false
    private(set) var refreshingPlaceholder = false
    private(set) var error: String?
    private(set) var reachedEnd = false

    /// How many posts a page aims for before it stops and shows what it has.
    private static let pageTarget = 60
    // Publish a usable batch promptly. Sparse filters must not scan a whole
    // history in one pull, even when many of the recent posts are already read.
    private static let displayTarget = 20
    private static let maxRounds = 3
    private static let maxConcurrentSources = 3
    /// Posts asked of each source per round.
    private static let fetchLimit = 40
    /// A source is topped up once its buffer drops below this.
    private static let lowWater = 8
    /// Bound speculative work to the next screen or two of previews.
    private static let mediaPrefetchCount = 10
    /// How many posts behind its share a source may fall before the mix stops letting it slip.
    private static let maxCatchUp: Double = 2
    /// Posts kept in `items` after a pull-to-refresh that merges — scroll position and
    /// already-loaded history survive instead of paying for the whole feed again.
    static let maxLoadedItems = 600
    /// When a page lands empty without the feed being over, this many self-retries re-arm
    /// pagination. The grid's bottom sentinel only fires on *appear* — if nothing was
    /// appended it never re-appears, and the feed used to sit dead at the bottom.
    private static let maxEmptyRetries = 1

    /// Per-source pagination cursors.
    private var cursors: [String: String] = [:]
    /// Sources that are genuinely out of posts (no cursor left).
    /// internal: exercised directly by the paging tests.
    var exhausted: Set<String> = []
    @ObservationIgnored private var failures: [String: FeedFailure] = [:]
    @ObservationIgnored private var recovery: Task<Void, Never>?
    @ObservationIgnored private var recovering = false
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
    @ObservationIgnored private var skippedReadPosts = false
    private var guestOffset = 0
    /// The mix these cursors belong to. Changing what's switched on starts the feed over.
    private var loadedMix = ""
    /// The mix the posts currently in `items` were served under — a refresh may only merge
    /// into them when it's still the same feed set.
    private var itemsMix = ""
    /// Bumped by every reset; a page still in flight across one is discarded rather than
    /// landing on top of the feed that replaced it.
    private var generation = 0
    // A refreshed row can have the same ID but a new image or text length.
    // Only page appends may reuse the previous column heights.
    @ObservationIgnored private var appendingPage = false
    @ObservationIgnored private var layoutID = UUID()
    @ObservationIgnored private var layoutHidden: Set<String> = []
    var packingScope: UUID {
        let hidden = InteractionStore.shared.hiddenURIs
        if layoutHidden != hidden {
            layoutHidden = hidden
            layoutID = UUID()
        }
        return layoutID
    }
    /// Consecutive pages that ended up serving nothing (see `maxEmptyRetries`).
    private var emptyRetryCount = 0
    private var bottomRetryPending = false

    /// Includes the gap before the initial task starts and the delayed retry
    /// when filtering hid a whole page.
    var awaitingFirstPage: Bool {
        generation == 0 || isLoading || isLoadingMore || bottomRetryPending
    }
    /// Only the current generation can mark its page interrupted. Keep any
    /// successful siblings, but don't automatically re-request a cancelled source.
    private var pageInterrupted = false

    /// The account's saved feeds, for the switcher.
    private(set) var savedFeeds: [FeedSource] = [] {
        didSet {
            savedByID = Dictionary(savedFeeds.lazy.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        }
    }
    private var savedByID: [String: FeedSource] = [:]
    /// Feed pictures by URI, built-ins included, so a post's feed badge can show them.
    private(set) var feedAvatars: [String: String] = [:]
    /// Which feed each post was served from, by item id. Untracked: it's written as posts are
    /// handed out, and `items` changing is what redraws the feed anyway.
    @ObservationIgnored private var sourceIds: [String: String] = [:]
    /// Read posts taken out of the feed by "Hide read posts".
    private(set) var hiddenRead: Set<String> = [] {
        didSet {
            visibleCache = nil
            positionCache = nil
            layoutID = UUID()
        }
    }

    /// A store and its cursors, pending posts and visible history belong to one
    /// viewer. A guest and a signed-in viewer can have identical feed settings.
    private let viewerDid: String?
    var isCurrentViewer: Bool { session.active?.did == viewerDid }

    let session: SessionStore
    let settings: AppSettings
    /// Which set of feeds this store reads: Home's, or one post at a time's.
    let channel: FeedChannel

    typealias SourceLoader = @MainActor (FeedSource, String?) async throws -> BskyAPI.FeedPage
    private let sourceLoader: SourceLoader?

    init(session: SessionStore, settings: AppSettings, channel: FeedChannel = .home,
         sourceLoader: SourceLoader? = nil) {
        self.sourceLoader = sourceLoader
        self.viewerDid = session.active?.did
        self.session = session
        self.settings = settings
        self.channel = channel
    }

    /// The feeds switched on for this store.
    private static let ideasID = "local:followed-ideas"
    private var queries: [String] = []
    private var ideaCursors: [String: String] = [:]
    private var finishedIdeas: Set<String> = []
    private var entries: [FeedMixEntry] {
        var result = settings.activeFeeds(for: channel)
        if !queries.isEmpty {
            let local = FeedSource(kind: .custom, label: "Your interests", uri: Self.ideasID)
            result.append(FeedMixEntry(source: local, weight: DiscoveryLibrary.shared.prefs.strength))
        }
        return result
    }

    private func key(_ source: FeedSource) -> String { source.id }

    /// Identity of the current mix — which feeds, at what weights.
    private var mixSignature: String {
        entries.map { "\($0.source.id)@\($0.weight)" }.joined(separator: "|")
    }

    // MARK: Entry points

    // A deliberate pull finishes reading the cards in view. The usual scroll
    // tracker only marks them once they leave the viewport, which the top row
    // never does during a pull. Never mark prefetched or partially glimpsed rows.
    func applyPullReadFilter(visible: Set<String>) {
        guard isCurrentViewer, settings.hideSeen else { return }
        for item in items where visible.contains(item.post.uri) {
            settings.markSeen(item.post.uri)
        }
        updateReadSnapshot()
    }

    func pullToRefresh(visible: Set<String>, fromPlaceholder: Bool = false) async {
        guard isCurrentViewer, !Task.isCancelled else { return }
        applyPullReadFilter(visible: visible)
        guard !isLoading else { return }
        refreshingPlaceholder = fromPlaceholder
        defer { refreshingPlaceholder = false }
        await refresh(keepingLoaded: true)
    }

    /// Refresh respects the current read filter, including changes during the fetch.
    /// `keepingLoaded` merges the fresh page ahead of the posts already served instead of
    /// replacing them, so a refresh never costs you your scroll history.
    func refresh(keepingLoaded: Bool = false) async {
        guard isCurrentViewer, !Task.isCancelled else { return }
        generation += 1
        let gen = generation
        isLoading = true
        error = nil
        resetPaging()
        defer { scheduleRecovery(gen) }
        let startedEmpty = items.isEmpty
        do {
            let page = try await loadPage(gen)
            guard gen == generation else { return }
            let sameMix = itemsMix == mixSignature
            if startedEmpty && !items.isEmpty {
                // The first few rows were already displayed while a sibling was slow.
                appendPage(page)
            } else if keepingLoaded || pageInterrupted || !failures.isEmpty, sameMix, !items.isEmpty {
                items = mergedItems(page).filter { settings.shows($0.post) }
            } else {
                items = page
                itemsMix = mixSignature
            }
            prepare(page)
        } catch {
            guard gen == generation else { return }
            // resetPaging cleared the deduplication set, but the old page is
            // still visible. A subsequent bottom load can fetch those IDs again.
            if itemsMix == mixSignature {
                items = items.filter { settings.shows($0.post) }
                reserveVisibleHistory()
            } else {
                items = []
                itemsMix = mixSignature
            }
            guard isCurrentViewer, let message = friendlyError(error), !Task.isCancelled else {
                isLoading = false
                isLoadingMore = false
                return
            }
            self.error = message
        }
        guard gen == generation else { return }
        // Keep the scroll view alive until loading finishes, even when every
        // cached post is read. Include posts marked read while the request ran.
        if isCurrentViewer && !Task.isCancelled { updateReadSnapshot() }
        isLoading = false
        isLoadingMore = false
        // Empty filtered pages and failed sources use independent retry paths.
        if error == nil, !pageInterrupted, !Task.isCancelled, isCurrentViewer, items.isEmpty || (settings.hideSeen && shownItems.isEmpty) {
            scheduleBottomRetry(gen)
        }
    }

    func retry() async {
        if failures.isEmpty || loadedMix != mixSignature {
            await refresh()
        } else {
            await retrySources(generation, manual: true)
        }
    }

    func loadMore() async {
        guard isCurrentViewer, !Task.isCancelled, error == nil else { return }
        // The panel's − / + changed the mix under us: start over rather than paginating a
        // mix that no longer exists.
        guard loadedMix == mixSignature else { return await refresh() }
        guard !isLoading, !isLoadingMore, !reachedEnd else { return }
        let gen = generation
        isLoadingMore = true
        defer { finishPaging(gen) }
        do {
            let page = try await loadPage(gen)
            guard gen == generation else { return }
            appendPage(page)
            prepare(page)
            if page.isEmpty && !pageInterrupted {
                // Nothing arrived and the feed isn't over: the bottom sentinel won't fire
                // again by itself, so take another swing at it ourselves.
                scheduleBottomRetry(gen)
            } else {
                emptyRetryCount = 0
            }
            error = nil
        } catch {
            guard gen == generation, isCurrentViewer, !Task.isCancelled, let message = friendlyError(error) else { return }
            self.error = message
        }
    }

    /// One more attempt at loading the bottom of the feed, briefly delayed — transient
    /// emptiness (a filter wiping a whole round, a source hiccup) usually clears in a beat.
    private func scheduleBottomRetry(_ gen: Int) {
        guard emptyRetryCount < Self.maxEmptyRetries, !reachedEnd else { return }
        emptyRetryCount += 1
        bottomRetryPending = true
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(1.5))
            guard let self, gen == self.generation else { return }
            self.bottomRetryPending = false
            guard !self.isLoading, !self.isLoadingMore, !self.reachedEnd else { return }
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

    // Use the same decode bucket as the visible grid. A 220pt prefetch
    // otherwise misses both 189pt grid cells and 304pt timeline photos.
    @ObservationIgnored var previewWidth: CGFloat = 220

    private func prefetchMedia(_ posts: [FeedViewPost]) {
        guard channel == .home, NetworkMonitor.shared.canPreloadImages,
              !Task.isCancelled else { return }
        for url in Self.pagePreviews(posts, width: previewWidth, allowSensitive: settings.nsfw == .nsfw) {
            ImageLoader.shared.prefetch(url, targetWidth: previewWidth)
        }
    }

    // Charge only distinct, eligible previews against the decode budget.
    // A text-heavy page should still start its first photos before layout.
    static func pagePreviews(_ posts: [FeedViewPost], width: CGFloat, allowSensitive: Bool) -> [URL] {
        let ratio = 220.0 / Double(max(width, 220))
        let budget = max(1, Int(Double(mediaPrefetchCount) * ratio * ratio))
        var urls: [URL] = []
        for item in posts.prefix(22) {
            guard let preview = PostMedia.source(item.post.embed)?.previewURL,
                  MediaWindow.eligible(item.post, allowSensitive: allowSensitive),
                  !urls.contains(preview) else { continue }
            urls.append(preview)
            if urls.count == budget { break }
        }
        return urls
    }

    private func resetPaging() {
        cursors = [:]
        exhausted = []
        recovery?.cancel()
        recovery = nil
        recovering = false
        failures = [:]
        pending = [:]
        served = [:]
        seenUris = []
        guestPageIndex = 0
        guestCatalog = nil
        checkedCatalog = false
        skippedReadPosts = false
        guestOffset = 0
        reachedEnd = false
        emptyRetryCount = 0
        bottomRetryPending = false
        let library = DiscoveryLibrary.shared
        ideaCursors = [:]
        finishedIdeas = []
        queries = channel == .home && viewerDid != nil && viewerDid == library.viewer ? library.nextRotation() : []
        loadedMix = mixSignature
    }

    // MARK: Loading

    private func loadPage(_ gen: Int) async throws -> [FeedViewPost] {
        pageInterrupted = false
        let initiallyEmpty = items.isEmpty
        var out: [FeedViewPost] = []
        var rounds = 0
        while out.count < Self.displayTarget, rounds < Self.maxRounds, !reachedEnd {
            rounds += 1
            try Task.checkCancellation()
            guard isCurrentViewer else { throw CancellationError() }
            let batch: [FeedViewPost]
            do {
                batch = try await nextBatch(gen)
            } catch {
                // A later source failure must not discard an earlier usable page.
                guard gen == generation, isCurrentViewer, !Task.isCancelled,
                      !out.isEmpty || (initiallyEmpty && !items.isEmpty) else { throw error }
                pageInterrupted = true
                break
            }
            try Task.checkCancellation()
            guard gen == generation else { return [] }
            guard isCurrentViewer else { throw CancellationError() }
            if pageInterrupted {
                if batch.isEmpty && out.isEmpty { throw CancellationError() }
                out += batch
                break
            }
            // Filtering can wipe out an entire batch. The round limit still
            // applies when nothing passes, so this cannot spin indefinitely.
            out += batch
        }
        return out
    }

    private func nextBatch(_ gen: Int) async throws -> [FeedViewPost] {
        guard session.isLoggedIn || sourceLoader != nil else { return try await guestBatch(gen) }
        return try await mixedBatch(gen, entries: entries)
    }

    /// Limit simultaneous reads across a large mix and serve existing buffers first.
    private func mixedBatch(_ gen: Int, entries: [FeedMixEntry]) async throws -> [FeedViewPost] {
        guard !entries.isEmpty else { reachedEnd = true; return [] }

        if entries.allSatisfy({ !(pending[key($0.source)]?.isEmpty ?? true) || exhausted.contains(key($0.source)) }),
           pending.values.reduce(0, { $0 + $1.count }) >= Self.displayTarget {
            return interleave(entries)
        }
        let hungry = entries.filter {
            let k = key($0.source)
            return !exhausted.contains(k) && failures[k] == nil && (pending[k]?.count ?? 0) < Self.lowWater
        }
        if !hungry.isEmpty {
            try await fetchConcurrently(hungry, generation: gen)
            guard gen == generation, isCurrentViewer, loadedMix == mixSignature else { throw CancellationError() }
        }

        let out = interleave(entries)
        if out.isEmpty {
            reachedEnd = entries.allSatisfy { exhausted.contains($0.source.id) }
            if !failures.isEmpty, entries.allSatisfy({ exhausted.contains($0.source.id) || failures[$0.source.id] != nil }) {
                throw FeedLoadError(errorDescription: failureMessage)
            }
        }
        return out
    }

    private var failureMessage: String {
        if failures.values.contains(where: { $0.retryAt != nil }) {
            return "Feeds temporarily unavailable. Retrying automatically…"
        }
        return failures.values.first?.message ?? "Couldn’t load feeds. Try again."
    }

    private func prepare(_ page: [FeedViewPost]) {
        guard !page.isEmpty else { return }
        if !settings.textOnly { prefetchMedia(page) }
        if !Notebook.shared.data.boards.isEmpty { Notebook.shared.collect(page.map(\.post), for: viewerDid) }
        InteractionStore.shared.reconcile(with: page.lazy.map(\.post))
        TranslationStore.shared.prefetch(page.lazy.map(\.post), allowSensitive: settings.nsfw != .sfw)
    }

    private func finishPaging(_ gen: Int) {
        guard gen == generation else { return }
        isLoadingMore = false
        scheduleRecovery(gen)
    }

    /// One wake-up per store. If pagination beats the timer, its completion re-arms it.
    private func scheduleRecovery(_ gen: Int) {
        guard gen == generation, isCurrentViewer, loadedMix == mixSignature, !recovering else { return }
        recovery?.cancel()
        recovery = nil
        guard let deadline = failures.values.compactMap(\.retryAt).min() else { return }
        recovery = Task { [weak self] in
            do { try await Task.sleep(until: deadline, clock: .continuous) }
            catch { return }
            await self?.retrySources(gen)
        }
    }

    private func retrySources(_ gen: Int, manual: Bool = false) async {
        guard !Task.isCancelled, gen == generation, isCurrentViewer, loadedMix == mixSignature,
              !isLoading, !isLoadingMore, !recovering else { return }
        let now = ContinuousClock.now
        let due = entries.filter { entry in
            guard let failure = failures[entry.source.id] else { return false }
            return manual || failure.retryAt.map { $0 <= now } == true
        }
        guard !due.isEmpty else { return }
        // Failed keys stay parked during these reads, so scrolling can
        // continue paging healthy siblings without requesting a page twice.
        recovering = true
        defer {
            if gen == generation {
                recovering = false
                scheduleRecovery(gen)
            }
        }
        do {
            try await fetchConcurrently(due, generation: gen)
        } catch { return }
        guard gen == generation, isCurrentViewer, loadedMix == mixSignature else { return }
        // Only draw from the recovering sources. Healthy feeds keep both their
        // cursors and their buffered rows until the next regular page.
        let rows = interleave(due)
        if !rows.isEmpty {
            reachedEnd = false
            appendPage(rows)
            prepare(rows)
            emptyRetryCount = 0
            error = nil
        } else if due.contains(where: { failures[$0.source.id] == nil }) {
            error = nil
            if shownItems.isEmpty || !due.allSatisfy({ exhausted.contains($0.source.id) }) {
                scheduleBottomRetry(gen)
            }
        } else if error != nil {
            error = failureMessage
        }
    }

    private func accept(_ results: [SourceFetch]) {
        // Give ranked posts first claim on overlapping Following rows in each batch.
        let orbit = BuiltinFeeds.trendingPosts.id
        for result in results.sorted(by: { $0.key == orbit && $1.key != orbit }) {
            let id = result.key
            if let page = result.page {
                failures[id] = nil
                pending[id, default: []] += filter(page.feed)
                if let cursor = page.cursor, cursor != cursors[id], !page.feed.isEmpty || id == Self.ideasID {
                    cursors[id] = cursor
                } else {
                    exhausted.insert(id)
                }
            } else if let error = result.error, let failure = FeedFailure(error: error, previous: failures[id]) {
                failures[id] = failure
            } else {
                failures[id] = nil
                pageInterrupted = true
            }
        }
    }

    private func fetchConcurrently(_ sources: [FeedMixEntry], generation gen: Int) async throws {
        try await withThrowingTaskGroup(of: SourceFetch?.self) { group in
            // Give a fast mix the usual weighted ordering. After a short grace
            // period, commit a stable prefix without waiting for slow siblings.
            let preview = isLoading && items.isEmpty && sources.count > 1
            if preview {
                group.addTask {
                    try await Task.sleep(for: .milliseconds(180))
                    return nil
                }
            }
            var ready: [SourceFetch] = []
            var graceElapsed = false
            var started = 0
            var completed = 0
            while completed < sources.count {
                try Task.checkCancellation()
                guard gen == generation, isCurrentViewer, loadedMix == mixSignature else { throw CancellationError() }
                while started < sources.count && started - completed < Self.maxConcurrentSources {
                    let source = sources[started].source
                    started += 1
                    let cursor = cursors[source.id]
                    group.addTask {
                        do {
                            return SourceFetch(key: source.id, page: try await self.page(source, cursor: cursor))
                        } catch {
                            return SourceFetch(key: source.id, error: error)
                        }
                    }
                }
                guard let event = try await group.next() else { break }
                try Task.checkCancellation()
                guard gen == generation, isCurrentViewer, loadedMix == mixSignature else { throw CancellationError() }
                if let result = event {
                    ready.append(result)
                    completed += 1
                } else {
                    graceElapsed = true
                }
                if graceElapsed, items.isEmpty, completed < sources.count, !ready.isEmpty {
                    accept(ready)
                    ready.removeAll()
                    let first = interleave(sources, limit: 12)
                    if !first.isEmpty {
                        itemsMix = loadedMix
                        items = first
                        prepare(first)
                    }
                }
            }
            group.cancelAll()
            accept(ready)
        }
    }

    private func page(_ source: FeedSource, cursor: String?) async throws -> BskyAPI.FeedPage {
        guard isCurrentViewer else { throw CancellationError() }
        if let sourceLoader { return try await sourceLoader(source, cursor) }
        let limit = Self.fetchLimit
        if source.id == Self.ideasID {
            // A higher frequency earns another page of matches, never the same page twice.
            let start = Int(cursor ?? "") ?? 0
            guard let index = queries.indices.dropFirst(start).first(where: { !finishedIdeas.contains(queries[$0]) }) else {
                return BskyAPI.FeedPage(cursor: nil, feed: [])
            }
            let token = generation
            let query = queries[index]
            let last = ideaCursors[query]
            let result = try await DiscoverySearch.page(query, session: session, settings: settings, cursor: last)
            guard token == generation, isCurrentViewer, !Task.isCancelled else { throw CancellationError() }
            if let after = result.cursor, after != last { ideaCursors[query] = after }
            else { finishedIdeas.insert(query) }
            let next = queries.indices.dropFirst(index + 1).first { !finishedIdeas.contains(queries[$0]) }
            return BskyAPI.FeedPage(cursor: next.map(String.init), feed: result.posts.map { FeedViewPost(post: $0) })
        }
        if source.kind == .orbit {
            let ranked = try await OrbitTrending.load(session: session, settings: settings)
            let visible = OrbitTrending.visible(ranked, settings: settings)
            // Keep the best of the sample for the mix, leaving the rest for Following.
            let posts = entries.contains { $0.source.kind == .timeline } ? Array(visible.prefix(limit)) : visible
            return BskyAPI.FeedPage(cursor: nil, feed: posts)
        }
        if session.isLoggedIn {
            return try await session.withAuthRetry { t in
                let t = t.forFeedPage
                if source.kind == .timeline {
                    return try await BskyAPI.timeline(t, limit: limit, cursor: cursor)
                }
                return try await BskyAPI.feed(t, uri: source.uri ?? "", limit: limit, cursor: cursor)
            }
        }
        guard let uri = source.uri else {
            throw FeedLoadError(errorDescription: "Sign in to read this feed")
        }
        return try await BskyAPI.feed(session.transport.forFeedPage, uri: uri, limit: limit, cursor: cursor)
    }

    /// Weighted fair queuing over the buffers: the next post comes from whichever ready
    /// source has had the least of the feed so far, measured against its weight. Two feeds
    /// switched on really do alternate.
    ///
    /// Sources with an empty buffer are skipped for this hand-out (they'll be topped up on
    /// the next fetch). Aborting the whole round when *any* source was empty used to strand
    /// posts in the other buffers and freeze the feed — especially with hide-seen wiping one
    /// feed's fetches while another still had plenty.
    func interleave(_ entries: [FeedMixEntry], limit: Int = FeedStore.pageTarget) -> [FeedViewPost] {
        struct Queue {
            let key: String
            let weight: Double
            let posts: [FeedViewPost]
            var score: Double
            var offset = 0
            var ratio: Double { score / weight }
        }
        // Local offsets keep each hand-out O(1) in the size of the buffer.
        // Preserve the mix order for ties and commit each source only once.
        var keys = Set<String>()
        var queues: [Queue] = entries.compactMap { entry in
            let id = key(entry.source)
            guard let posts = pending[id], !posts.isEmpty, keys.insert(id).inserted else { return nil }
            return Queue(key: id, weight: Double(max(1, entry.weight)) * (id == Self.ideasID ? 0.2 : 1), posts: posts, score: served[id] ?? 0)
        }
        var out: [FeedViewPost] = []
        out.reserveCapacity(Self.pageTarget)
        while out.count < limit {
            var pick: Int?
            var lowest = Double.infinity
            var ahead = -Double.infinity
            for i in queues.indices where queues[i].offset < queues[i].posts.count {
                let ratio = queues[i].ratio
                if ratio < lowest { lowest = ratio; pick = i }
                ahead = max(ahead, ratio)
            }
            guard let i = pick else { break }
            let post = queues[i].posts[queues[i].offset]
            sourceIds[post.id] = queues[i].key
            out.append(post)
            queues[i].score += 1
            // Include the winning source in catch-up even on its final item.
            let floor = max(ahead, queues[i].ratio) - Self.maxCatchUp
            for j in queues.indices where queues[j].offset < queues[j].posts.count && queues[j].ratio < floor {
                queues[j].score = floor * queues[j].weight
            }
            queues[i].offset += 1
        }
        for queue in queues {
            if queue.offset > 0 { pending[queue.key] = Array(queue.posts.dropFirst(queue.offset)) }
            if queue.offset > 0 || queue.score != (served[queue.key] ?? 0) { served[queue.key] = queue.score }
        }
        return out
    }

    // Only pagination guarantees an unchanged prefix. Ordinary writes and
    // refreshes still discard both caches, including edits with identical IDs.
    func appendPage(_ page: [FeedViewPost]) {
        guard !page.isEmpty else { return }
        let hidden = InteractionStore.shared.hiddenURIs
        let filtered = !hidden.isEmpty || !hiddenRead.isEmpty
        var visible = visibleCache
        var positions = positionCache
        let start = filtered ? (visible?.rows.count ?? 0) : items.count
        appendingPage = true
        items += page
        appendingPage = false
        guard visible != nil || positions != nil else { return }
        // A hide/unhide may have occurred since either snapshot was consumed.
        if filtered && visible?.hidden != hidden { return }
        let read = hiddenRead
        let newRows = filtered ? page.filter { !hidden.contains($0.post.uri) && !read.contains($0.post.uri) } : page
        if filtered {
            visible?.rows += newRows
            visibleCache = visible
        }
        if positions?.hidden == hidden {
            positions?.index.append(newRows, startingAt: start)
            positionCache = positions
        }
    }

    // MARK: Feeds, sources and read posts

    /// The posts the grid and one-post mode actually show: nothing you've hidden, and no read
    /// posts once "Hide read posts" is on.
    var shownItems: [FeedViewPost] {
        guard isCurrentViewer else { return [] }
        // Access every observable input even on a cache hit. The two local
        // setters discard the snapshot, while hides live in InteractionStore.
        let all = items
        let read = hiddenRead
        let hidden = InteractionStore.shared.hiddenURIs
        if hidden.isEmpty && read.isEmpty { return all }
        if let visibleCache, visibleCache.hidden == hidden { return visibleCache.rows }
        let rows = all.filter { !hidden.contains($0.post.uri) && !read.contains($0.post.uri) }
        visibleCache = (hidden, rows)
        return rows
    }

    @ObservationIgnored private var positionCache: (hidden: Set<String>, index: FeedPositions)?

    @ObservationIgnored private var collapsed: HomeGroups?
    @ObservationIgnored private var collapsedScope: UUID?
    var groupedHome: HomeGroups {
        let rows = shownItems
        let scope = packingScope
        if collapsedScope != scope {
            collapsed = HomeGroups()
            collapsedScope = scope
        }
        collapsed?.update(rows)
        return collapsed ?? HomeGroups()
    }

    var positions: FeedPositions {
        guard isCurrentViewer else { return FeedPositions([]) }
        // Register both observable inputs even when the lookup is already built.
        let rows = shownItems
        let hidden = InteractionStore.shared.hiddenURIs
        if let positionCache, positionCache.hidden == hidden { return positionCache.index }
        let index = FeedPositions(rows)
        positionCache = (hidden, index)
        return index
    }

    func shownItem(id: String?) -> FeedViewPost? {
        guard let id, let index = positions.byID[id] else { return nil }
        return shownItems[index]
    }

    func firstVisible(in uris: Set<String>) -> FeedViewPost? {
        guard let index = positions.firstVisible(in: uris) else { return nil }
        return shownItems[index]
    }

    /// Every feed the switcher offers — the built-ins, then the account's saved feeds — with their
    /// pictures once those have loaded.
    var allFeeds: [FeedSource] {
        var feeds = BuiltinFeeds.guestSources
        if session.isLoggedIn { feeds.insert(BuiltinFeeds.trendingPosts, at: 1) }
        var ids = Set(feeds.map(\.id))
        for f in savedFeeds where ids.insert(f.id).inserted {
            feeds.append(f)
        }
        // Anything switched on that isn't in either list — a feed added while signed out, say —
        // still belongs in the switcher.
        for entry in settings.activeFeeds(for: .home) + settings.activeFeeds(for: .onePost)
        where ids.insert(entry.source.id).inserted {
            feeds.append(entry.source)
        }
        return feeds.map { withAvatar($0) }
    }

    /// Which feed a post was served from. Nil for the logged-out curated feed, which isn't one.
    func source(of item: FeedViewPost) -> FeedSource? {
        guard let id = sourceIds[item.id] else { return nil }
        let source = savedByID[id]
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

    func updateReadSnapshot() {
        hiddenRead = settings.hideSeen ? settings.seenSnapshot : []
    }

    /// "Hide read posts": everything read so far leaves the feed now, and pages loaded from here on
    /// skip read posts too. It's a snapshot, so a post you scroll past afterwards doesn't vanish
    /// out from under your finger.
    func hideRead() {
        settings.hideSeen = true
        updateReadSnapshot()
        if shownItems.count < 24 { Task { await loadMore() } }
    }

    /// Restore locally hidden rows immediately. If a fetch filtered out read
    /// posts before they reached the feed, refill from the top as well.
    func showRead() {
        settings.hideSeen = false
        updateReadSnapshot()
        guard skippedReadPosts else { return }
        Task { [weak self] in
            guard let self, !settings.hideSeen, skippedReadPosts else { return }
            await refresh(keepingLoaded: true)
        }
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
        var seen = Set<String>()
        let uris = Array(found.filter { seen.insert($0).inserted }.prefix(25))
        guard !uris.isEmpty else { savedFeeds = []; return }
        var views: [GeneratorView] = []
        do {
            views = try await session.withAuthRetry { t in try await BskyAPI.feedGenerators(t, uris: uris) }
        } catch let error as XRPCError where error.status == 400 && uris.count > 1 {
            // Isolate invalid input in small batches. Never fan out on service
            // errors, cancellation or throttling.
            for start in stride(from: 0, to: uris.count, by: 5) {
                guard isCurrentViewer, !Task.isCancelled else { return }
                let chunk = Array(uris.dropFirst(start).prefix(5))
                do {
                    views += try await session.withAuthRetry { t in try await BskyAPI.feedGenerators(t, uris: chunk) }
                } catch let error as XRPCError where error.status == 400 { continue }
                catch { return }
            }
        } catch { return }
        guard isCurrentViewer, !Task.isCancelled else { return }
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
        if publicFeeds.contains(where: { !exhausted.contains($0.source.id) && failures[$0.source.id] == nil }) {
            do {
                let batch = try await mixedBatch(gen, entries: publicFeeds)
                guard gen == generation else { return [] }
                if pageInterrupted || !batch.isEmpty { return batch }
            } catch is CancellationError {
                throw CancellationError()
            } catch where pageInterrupted {
                throw error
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
        let hideSeen = settings.hideSeen
        let hiddenReposts = Set(settings.hideRepostsFromDids)
        return posts.filter { item in
            let post = item.post
            // de-dup across pages and mix sources
            guard seenUris.insert(item.id).inserted else { return false }
            // hide reposts from chosen accounts
            if let by = item.reason?.by?.did, item.reason?.isRepost == true,
               hiddenReposts.contains(by) { return false }
            // muted / blocked authors
            if post.author.viewer?.muted == true || post.author.viewer?.blocking != nil { return false }
            // The eye panel's Posts and Content choices.
            if !settings.shows(post) { return false }
            if channel == .home && viewerDid == DiscoveryLibrary.shared.viewer &&
                DiscoveryLibrary.shared.excluded(post) { return false }
            // Skip previously read posts when the filter is enabled.
            if hideSeen && settings.hasSeen(post.uri) {
                skippedReadPosts = true
                return false
            }
            return true
        }
    }
}

extension PostView {
    /// Keep the original record for actions, moderation, and UTF-8 facet offsets.
    func displayText(textOnly: Bool) -> String {
        guard textOnly, text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return text }
        if let media = PostMedia.source(embed) {
            return media.textAlternative(sensitive: ContentLabels.isNsfw(self))
        }
        if embed?.quotedRecord != nil { return "" }
        return text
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

    /// The Posts choice in the eye panel and Settings.
    func showsPostType(_ post: PostView) -> Bool {
        switch mediaMode {
        case .all, .text: return true
        case .media: return PostMedia.source(post.embed) != nil
        case .video: return PostMedia.source(post.embed)?.isVideo == true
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

/// A mounted card can redraw many times while its media stays the same.
/// Compare the actual embed data so refreshed URLs and edited captions win.
final class PostMediaCache {
    private var snapshot: PostView?
    private var last: (source: PostMedia.Source, media: PostMedia)?

    func media(for post: PostView) -> PostMedia? {
        if let snapshot, snapshot.sharesStorage(with: post) { return last?.media }
        snapshot = post
        guard let source = PostMedia.source(post.embed) else {
            last = nil
            return nil
        }
        if let last, last.source == source { return last.media }
        let media = PostMedia(items: source.items)
        last = (source, media)
        return media
    }
}

struct PostMedia: Hashable, Sendable, Identifiable {
    var id: String { items.first?.thumbURL?.absoluteString ?? items.first?.playlistURL?.absoluteString ?? "media" }
    struct Item: Hashable, Sendable {
        var thumbURL: URL?
        var fullURL: URL?
        var alt: String?
        var aspect: Double  // width / height
        var isVideo: Bool
        var playlistURL: URL?
        var isGIF = false
    }
    var items: [Item]
    var isVideo: Bool { items.first?.isVideo == true }
    var firstAspect: Double { items.first?.aspect ?? 1 }

    /// Inspect the embed before building URLs. Filters and column layout run
    /// over whole pages, including galleries that may never come on screen.
    enum Source: Equatable {
        case images([EmbedImageView])
        case gallery([EmbedGalleryImageView])
        case video(playlist: String, thumbnail: String?, alt: String?, aspect: Double)
        case gif(EmbedExternalView)

        var isVideo: Bool {
            if case .video = self { return true }
            return false
        }

        var playlistURL: URL? {
            guard case .video(let playlist, _, _, _) = self else { return nil }
            return URL(string: playlist)
        }

        // Thumbnail-only surfaces never need to parse every full-size URL
        // (or even the playlist for a video poster).
        var previewURL: URL? { preview(at: 0) }

        func preview(at index: Int, parse: (String) -> URL? = { URL(string: $0) }) -> URL? {
            let image: EmbedImageView
            switch self {
            case let .images(images):
                guard images.indices.contains(index) else { return nil }
                image = images[index]
            case let .gallery(images):
                guard images.indices.contains(index) else { return nil }
                image = images[index].asImageView
            case let .video(_, thumbnail, _, _):
                return index == 0 ? thumbnail.flatMap(parse) : nil
            case let .gif(link):
                return index == 0 ? parse(link.uri) : nil
            }
            return image.thumb.flatMap(parse) ?? image.fullsize.flatMap(parse)
        }

        func textAlternative(sensitive: Bool) -> String {
            if !sensitive {
                let captions: [String]
                switch self {
                case let .images(images): captions = images.compactMap(\.alt)
                case let .gallery(images): captions = images.compactMap(\.alt)
                case let .video(_, _, alt, _): captions = [alt].compactMap { $0 }
                case let .gif(link): captions = [link.description].compactMap { $0 }
                }
                let descriptions = captions.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .filter { !$0.isEmpty }
                if !descriptions.isEmpty { return descriptions.joined(separator: "\n") }
            }
            if isVideo { return "Video" }
            return count == 1 ? "Photo" : "\(count) photos"
        }

        var count: Int {
            switch self {
            case .images(let images): images.count
            case .gallery(let images): images.count
            case .video, .gif: 1
            }
        }

        // VoiceOver only needs the captions. Don't parse the media URLs
        // a second time when the card builds its accessibility label.
        var accessibilityDescription: String {
            let descriptions: [String]
            switch self {
            case let .video(_, _, alt, _):
                if let alt, !alt.isEmpty { return "Video: \(alt)" }
                return "Video, no description"
            case .gif(let link):
                if let text = link.description, !text.isEmpty { return text }
                return "Image, no description"
            case .images(let photos): descriptions = photos.compactMap(\.alt)
            case .gallery(let photos): descriptions = photos.compactMap(\.alt)
            }
            let label = descriptions.lazy.filter { !$0.isEmpty }.joined(separator: ". ")
            if !label.isEmpty { return label }
            return count == 1 ? "Image, no description" : "\(count) images, no descriptions"
        }

        func sumHeights(_ height: (Double) -> CGFloat) -> CGFloat {
            switch self {
            case .images(let images): images.reduce(0) { $0 + height($1.aspectRatio?.ratio ?? 1) }
            case .gallery(let images): images.reduce(0) { $0 + height($1.aspectRatio?.ratio ?? 1) }
            case .video(_, _, _, let aspect): height(aspect)
            case .gif(let link): height(PostMedia.gifAspect(link.uri) ?? 1)
            }
        }

        private func photo(_ image: EmbedImageView) -> Item {
            let thumb = image.thumb.flatMap(URL.init(string:))
            let full = image.fullsize.map { URL(string: $0) } ?? thumb
            let gif = full?.pathExtension.lowercased() == "gif"
            return Item(thumbURL: thumb, fullURL: full, alt: image.alt,
                        aspect: image.aspectRatio?.ratio ?? 1, isVideo: false, isGIF: gif)
        }

        var first: Item? {
            switch self {
            case .images(let images): return images.first.map(photo)
            case .gallery(let images): return images.first.map { photo($0.asImageView) }
            case let .video(_, thumbnail, alt, aspect):
                return Item(thumbURL: thumbnail.flatMap(URL.init(string:)), alt: alt, aspect: aspect,
                            isVideo: true, playlistURL: playlistURL)
            case .gif(let link):
                let url = URL(string: link.uri)
                return Item(thumbURL: url, fullURL: url, alt: link.description,
                            aspect: PostMedia.gifAspect(link.uri) ?? 1, isVideo: false, isGIF: true)
            }
        }

        var items: [Item] {
            switch self {
            case .images(let images): images.map(photo)
            case .gallery(let images): images.map { photo($0.asImageView) }
            case .video, .gif: first.map { [$0] } ?? []
            }
        }
    }

    static func source(_ embed: EmbedView?) -> Source? {
        guard let embed else { return nil }
        if let photos = embed.images, !photos.isEmpty { return .images(photos) }
        if let gallery = embed.items, !gallery.isEmpty { return .gallery(gallery) }
        if embed.isVideo, let playlist = embed.playlist {
            return .video(playlist: playlist, thumbnail: embed.thumbnail, alt: embed.alt,
                          aspect: embed.aspectRatio?.ratio ?? (16.0 / 9))
        }
        if let media = embed.media {
            if let photos = media.images, !photos.isEmpty { return .images(photos) }
            if let gallery = media.items, !gallery.isEmpty { return .gallery(gallery) }
            if let playlist = media.playlist, EmbedView.isVideoType(media.type) {
                return .video(playlist: playlist, thumbnail: media.thumbnail, alt: nil,
                              aspect: media.aspectRatio?.ratio ?? (16.0 / 9))
            }
        }
        if let link = embed.external ?? embed.media?.external, isGifExternal(link.uri) { return .gif(link) }
        return nil
    }

    static func from(_ post: PostView) -> PostMedia? {
        from(embed: post.embed)
    }

    static func from(embed: EmbedView?) -> PostMedia? {
        guard let source = source(embed) else { return nil }
        return PostMedia(items: source.items)
    }

    /// Reserve the right space before the CDN image arrives. Treat all
    /// query data as untrusted and leave implausible sizes to ImageIO.
    static func gifAspect(_ uri: String) -> Double? {
        guard let query = URLComponents(string: uri)?.queryItems else { return nil }
        var dimensions: [String: Int] = [:]
        for item in query {
            guard let raw = item.value, let size = Int(raw), (1...65535).contains(size) else { continue }
            dimensions[item.name.lowercased()] = size
        }
        for (width, height) in [("ww", "hh"), ("width", "height"), ("w", "h")] {
            if let w = dimensions[width], let h = dimensions[height] {
                return Double(w) / Double(h)
            }
        }
        return nil
    }

    /// An external embed that is really a GIF, judged by the URL's own path rather than by
    /// naming any particular host: GIF CDNs hang sizing on the query string
    /// (`…/name.gif?hh=280&ww=498`), which a plain `hasSuffix(".gif")` would miss.
    static func isGifExternal(_ uri: String) -> Bool {
        // The overwhelming majority of links need no URL parsing. Check the
        // ASCII extension in-place before asking Foundation for the path.
        let possible = uri.utf8.withContiguousStorageIfAvailable { bytes in
            for i in bytes.indices.dropLast(3) where bytes[i] == UInt8(ascii: ".") {
                if (bytes[i + 1] == UInt8(ascii: "g") || bytes[i + 1] == UInt8(ascii: "G")),
                   (bytes[i + 2] == UInt8(ascii: "i") || bytes[i + 2] == UInt8(ascii: "I")),
                   (bytes[i + 3] == UInt8(ascii: "f") || bytes[i + 3] == UInt8(ascii: "F")) { return true }
            }
            return false
        }
        guard possible ?? (uri.range(of: ".gif", options: [.literal, .caseInsensitive]) != nil) else { return false }
        guard let url = URL(string: uri) else { return uri.lowercased().hasSuffix(".gif") }
        return url.path().lowercased().hasSuffix(".gif")
    }
}
