import SwiftUI

private func visibleResults(_ posts: [FeedViewPost], hidden: Set<String>, safeOnly: Bool) -> [FeedViewPost] {
    if hidden.isEmpty && !safeOnly { return posts }
    return posts.filter { !hidden.contains($0.post.uri) && (!safeOnly || !ContentLabels.isNsfw($0.post)) }
}

/// History stays local, including while typing and when clearing the field.
enum SearchFilter: Hashable {
    case bluesky(PostSearchSort)
    case history
    case collection(CollectionScope)

    var collection: CollectionScope? {
        if case .collection(let scope) = self { return scope }
        return nil
    }

    struct Request: Equatable {
        let query: String
        let sort: PostSearchSort
    }

    func postLink(for text: String) -> URL? {
        guard case .bluesky = self else { return nil }
        return BskyLink.postURL(in: text)
    }

    func remoteRequest(for text: String) -> Request? {
        guard case .bluesky(let sort) = self else { return nil }
        let query = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty, postLink(for: query) == nil else { return nil }
        return Request(query: query, sort: sort)
    }
}

/// Search: typeahead people, post results in a grid, tag search, suggested follows & feeds.
struct SearchScreen: View {
    @Environment(SessionStore.self) private var session
    @Environment(AppSettings.self) private var settings
    @Environment(Router.self) private var router

    @State private var query = ""
    @FocusState private var focused: Bool
    @State private var actors: [ProfileViewBasic] = []
    @State private var posts: [FeedViewPost] = []
    @State private var index = PostPageIndex()
    @State private var packingScope = UUID()
    @State private var cursor: String?
    @State private var searching = false
    @State private var suggestedPeople: [ProfileViewBasic] = []
    @State private var suggestedFeeds: [GeneratorView] = []
    @State private var trends: [TrendView] = []
    @State private var topicLimit = 8
    @State private var artistLimit = 3
    @State private var feedLimit = 3
    @State private var discoveryViewer: String?
    @State private var searchTask: Task<Void, Never>?
    @State private var interactions = InteractionStore.shared
    @State private var filter = SearchFilter.bluesky(.top)
    private var remoteRequest: SearchFilter.Request? { filter.remoteRequest(for: query) }

    var body: some View {
        VStack(spacing: 0) {
            if focused || !query.isEmpty || filter == .history || filter.collection != nil {
                filterPicker
            }
            if let scope = filter.collection {
                CollectionSearch(scope: scope, query: query)
                    .id(scope.rawValue + (session.activeDid ?? ""))
            } else if filter == .history {
                HistoryResults(query: query).id(ReadingLog.shared.owner)
            } else if let link = filter.postLink(for: query) {
                Button { openPost(link) } label: {
                    HStack(spacing: 12) {
                        Image(systemName: "link").foregroundStyle(.tint)
                        VStack(alignment: .leading, spacing: 3) {
                            Text("Open post").font(.headline)
                            Text(verbatim: link.absoluteString)
                                .font(.caption).foregroundStyle(.secondary)
                                .lineLimit(1).truncationMode(.middle)
                        }
                        Spacer(minLength: 0)
                        if router.pendingLink == link { ProgressView() }
                        else { Image(systemName: "chevron.right").foregroundStyle(.secondary) }
                    }
                    .padding(14)
                    .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 18))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(router.pendingLink == link)
                .accessibilityIdentifier("search-open-post")
                .padding(.horizontal, 12)
                Spacer(minLength: 0)
            } else if remoteRequest == nil {
                discover
            } else {
                results
            }
        }
        .toolbar(.hidden, for: .navigationBar)
        .scrollEdgeEffectHidden(true, for: .top)
        .safeAreaInset(edge: .bottom, spacing: 0) {
            searchField
                .padding(.horizontal, 16)
                .padding(.vertical, 6)
        }
        .onChange(of: remoteRequest) { previous, request in
            startSearch(request, debounce: previous?.query != request?.query)
        }
        .task(id: session.activeDid) {
            if discoveryViewer == session.activeDid {
                await loadDiscover()
                return
            }
            discoveryViewer = session.activeDid
            searchTask?.cancel()
            query = ""
            filter = .bluesky(.top)
            actors = []
            posts = []
            index = PostPageIndex()
            trends = []
            topicLimit = 8
            artistLimit = 3
            feedLimit = 3
            suggestedPeople = []
            suggestedFeeds = []
            await loadDiscover()
        }
    }

    private func openPost(_ link: URL) {
        focused = false
        router.open(url: link)
    }

    private var searchField: some View {
        let link = filter.postLink(for: query)
        return HStack(spacing: 10) {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                .accessibilityHidden(true)
            TextField(filter == .history ? "Search history" : "Search " + (filter.collection?.rawValue ?? "Bluesky or paste a post link"), text: $query)
                .focused($focused)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .submitLabel(link == nil ? .search : .go)
                .onSubmit {
                    if let link { openPost(link) } else { focused = false }
                }
                .accessibilityIdentifier("search-query")
            if !query.isEmpty {
                Button { query = ""; focused = true } label: {
                    Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                        .frame(width: 36, height: 44)
                }
                .accessibilityLabel("Clear search")
            }
            if query.isEmpty && session.isLoggedIn {
                Button { focused = false; router.push(.library(.visual)) } label: {
                    Image(systemName: "photo.badge.magnifyingglass").frame(width: 40, height: 44)
                }.accessibilityLabel("Search by image")
            }
            if focused {
                Button { focused = false } label: {
                    Image(systemName: "keyboard.chevron.compact.down").frame(height: 44)
                }
                .accessibilityLabel("Dismiss keyboard")
            }
        }
        .padding(.horizontal, 16)
        .frame(minHeight: 48)
        .glassEffect(.regular, in: .capsule)
    }

    // MARK: Results (inline while typing)

    private var results: some View {
        VStack(spacing: 0) {
            if session.isLoggedIn { SearchActions(query: query) }
            if !actors.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 12) {
                        ForEach(actors) { actor in
                            Button {
                                router.push(.profile(actor: actor.did))
                            } label: {
                                VStack(spacing: 4) {
                                    AvatarView(url: actor.avatar, size: 52)
                                    Text(actor.name).font(.caption2).lineLimit(1).frame(width: 68)
                                }
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                }
            }

            if query.hasPrefix("#") {
                Button {
                    router.push(.tag(String(query.dropFirst())))
                } label: {
                    Label("Browse \(query)", systemImage: "number")
                }
                .buttonStyle(.glass)
                .padding(.horizontal, 12)
                .padding(.bottom, 6)
            }

            ZStack {
                let visible = visibleResults(posts, hidden: interactions.hiddenURIs, safeOnly: settings.nsfw == .sfw)
                MasonryGrid(items: visible,
                            onReachEnd: {
                                guard let request = remoteRequest, cursor != nil, !searching else { return }
                                searchTask = Task { await searchPosts(request, reset: false) }
                            },
                            appendScope: packingScope) { item, width in
                    PostCardView(item: item, width: width)
                }
                if searching && visible.isEmpty {
                    ProgressView()
                } else if !searching && visible.isEmpty && actors.isEmpty {
                    ContentUnavailableView.search(text: query)
                    .scrollablePlaceholder()
                }
            }
        }
        .background(Color.canvas)
    }

    private var filterPicker: some View {
        ScrollView(.horizontal) {
            HStack(spacing: 6) {
                ForEach(PostSearchSort.allCases, id: \.self) { sort in
                    filterButton(sort.label, .bluesky(sort))
                }
                filterButton("History", .history)
                ForEach(CollectionScope.allCases, id: \.self) { scope in
                    filterButton(scope.rawValue, .collection(scope))
                }
            }.padding(.horizontal, 12)
        }.scrollIndicators(.hidden).fixedSize(horizontal: false, vertical: true)
        .accessibilityIdentifier("Search filter")
        .padding(.vertical, 6)
    }

    private func filterButton(_ label: String, _ value: SearchFilter) -> some View {
        Button(label) { filter = value }
            .font(.subheadline.weight(.semibold))
            .buttonStyle(.bordered).buttonBorderShape(.capsule)
            .tint(filter == value ? Color.accentColor : .secondary)
            .accessibilityAddTraits(filter == value ? .isSelected : [])
    }


    // MARK: Discover (empty query)

    private var discover: some View {
        List {
            if session.isLoggedIn { DiscoveryHub() }
            if !trends.isEmpty {
                Section("Trending Topics") {
                    ForEach(trends.prefix(topicLimit)) { trend in
                        Button {
                            // Push a dedicated results screen so back-swipe returns here, the
                            // grid matches Home, and Top / Latest can be swiped between.
                            router.push(.trend(title: trend.displayName, feed: trend.feedURI))
                        } label: {
                            HStack(spacing: 10) {
                                VStack(alignment: .leading, spacing: 2) {
                                    HStack(spacing: 5) {
                                        Text(trend.displayName).font(.subheadline.weight(.medium))
                                        if trend.isHot {
                                            Image(systemName: "flame.fill")
                                                .font(.caption2)
                                                .foregroundStyle(.orange)
                                        }
                                    }
                                    Text("\(trend.postCount) posts\(trend.category.map { " · \($0)" } ?? "")")
                                        .font(.caption).foregroundStyle(.secondary)
                                }
                                Spacer()
                                if let actors = trend.actors, !actors.isEmpty {
                                    HStack(spacing: -6) {
                                        ForEach(actors.prefix(3)) { actor in
                                            AvatarView(url: actor.avatar, size: 20)
                                                .overlay(Circle().stroke(.background, lineWidth: 1.5))
                                        }
                                    }
                                }
                            }
                        }
                        .buttonStyle(.plain)
                    }
                    loadMore($topicLimit, total: trends.count)
                }
                .listRowBackground(Color.canvas)
            }
            if let viewer = session.activeDid {
                TrendingPostsSection(viewer: viewer).id(viewer)
            }
            if !suggestedPeople.isEmpty {
                Section("Suggested artists") {
                    ForEach(suggestedPeople.prefix(artistLimit)) { user in
                        Button {
                            router.push(.profile(actor: user.did))
                        } label: {
                            HStack(spacing: 10) {
                                AvatarView(url: user.avatar, size: 40)
                                VStack(alignment: .leading, spacing: 2) {
                                    AuthorNameView(author: user, font: .subheadline.weight(.medium))
                                    Text("@\(user.handle)").font(.caption).foregroundStyle(.secondary)
                                }
                            }
                        }
                        .buttonStyle(.plain)
                    }
                    loadMore($artistLimit, total: suggestedPeople.count)
                }
                .listRowBackground(Color.canvas)
            }
            if !suggestedFeeds.isEmpty {
                Section("Suggested feeds") {
                    ForEach(suggestedFeeds.prefix(feedLimit)) { feed in
                        Button {
                            settings.feedMixEnabled = false
                            settings.selectedFeed = FeedSource.fromGenerator(feed)
                            router.tab = .home
                        } label: {
                            HStack(spacing: 10) {
                                CachedImage(url: feed.avatar.flatMap(URL.init(string:)), targetWidth: 40)
                                    .frame(width: 40, height: 40)
                                    .clipShape(RoundedRectangle(cornerRadius: 8))
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(FeedSource.cleanLabel(feed.displayName)).font(.subheadline.weight(.medium))
                                    if let d = feed.description, !d.isEmpty {
                                        Text(d).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                                    }
                                }
                            }
                        }
                        .buttonStyle(.plain)
                    }
                    loadMore($feedLimit, total: suggestedFeeds.count)
                }
                .listRowBackground(Color.canvas)
            }
        }
        .listStyle(.insetGrouped)
        .scrollDismissesKeyboard(.interactively)
        .scrollContentBackground(.hidden)
        .background(Color.canvas)
    }

    @ViewBuilder
    private func loadMore(_ limit: Binding<Int>, total: Int) -> some View {
        if limit.wrappedValue < total {
            Button("Load more") { limit.wrappedValue += 3 }
                .frame(maxWidth: .infinity, minHeight: 36)
        }
    }

    // MARK: Data

    private func startSearch(_ request: SearchFilter.Request?, debounce: Bool) {
        searchTask?.cancel()
        cursor = nil
        searching = request != nil
        if debounce { actors = [] }
        posts = []
        index = PostPageIndex()
        guard let request else { return }
        searchTask = Task {
            if debounce {
                do { try await Task.sleep(for: .milliseconds(350)) } catch { return }
            }
            guard !Task.isCancelled, remoteRequest == request else { return }
            async let a: Void = searchActors(request)
            async let p: Void = searchPosts(request, reset: true)
            _ = await (a, p)
        }
    }

    private func searchActors(_ request: SearchFilter.Request) async {
        guard !Task.isCancelled, remoteRequest == request else { return }
        let found = (try? await session.withAuthRetry { t in
            try await BskyAPI.searchActorsTypeahead(t, q: request.query)
        }) ?? []
        guard !Task.isCancelled, remoteRequest == request else { return }
        actors = found
    }

    private func searchPosts(_ request: SearchFilter.Request, reset: Bool) async {
        guard !Task.isCancelled, remoteRequest == request, reset || (cursor != nil && !searching) else { return }
        let viewer = session.activeDid
        searching = true
        defer {
            if !Task.isCancelled, remoteRequest == request { searching = false }
        }
        do {
            let matches = InteractionStore.shared.matches
            let page = try await session.withAuthRetry { [cursor] t in
                try await BskyAPI.searchPosts(t, q: request.query, sort: request.sort.rawValue, cursor: cursor)
            }
            guard viewer == session.activeDid, !Task.isCancelled, remoteRequest == request else { return }
            for post in page.posts { matches.remember(post) }
            let mapped = index.newPosts(page.posts, reset: reset).map { FeedViewPost(post: $0) }
            if reset {
                packingScope = UUID()
                posts = mapped
            } else { posts += mapped }
            cursor = page.posts.isEmpty ? nil : page.cursor
        } catch {
            guard viewer == session.activeDid, !Task.isCancelled, remoteRequest == request else { return }
            if reset { posts = [] }
            cursor = nil
        }
    }

    private func loadDiscover() async {
        guard suggestedPeople.isEmpty else { return }
        // Unspecced endpoint: treat an empty result as normal, never as an error.
        let viewer = session.activeDid
        async let topics: Void = loadTopics(viewer: viewer)
        if session.isLoggedIn {
            async let feeds: Void = loadFeedSuggestions(viewer: viewer)
            let people = try? await session.withAuthRetry { t in try await BskyAPI.suggestedFollows(t) }
            guard !Task.isCancelled, viewer == session.activeDid else { return }
            suggestedPeople = people ?? []
            await feeds
        } else {
            // Guests: curated artist accounts double as suggestions.
            let t = session.transport
            let catalog = await DiscoveryService.shared.catalog()
            let artists = catalog?.artists ?? DiscoveryCatalog.bundledArtists
            let people = try? await BskyAPI.profiles(t, actors: Array(artists.prefix(10)))
            guard !Task.isCancelled, !session.isLoggedIn else { return }
            suggestedPeople = people ?? []
        }
        await topics
    }

    private func loadTopics(viewer: String?) async {
        guard !Task.isCancelled, viewer == session.activeDid else { return }
        let topics = await BskyAPI.trends(session.transport, limit: 20)
        guard !Task.isCancelled, viewer == session.activeDid else { return }
        trends = topics
    }

    private func loadFeedSuggestions(viewer: String?) async {
        guard !Task.isCancelled, viewer == session.activeDid else { return }
        let feeds = try? await session.withAuthRetry { t in try await BskyAPI.suggestedFeeds(t) }
        guard !Task.isCancelled, viewer == session.activeDid else { return }
        suggestedFeeds = feeds ?? []
    }
}

/// Separate from trending topics. The ranking is shared with the optional Home feed.
private struct TrendingPostsSection: View {
    let viewer: String
    @Environment(SessionStore.self) private var session
    @Environment(AppSettings.self) private var settings
    @State private var posts: [FeedViewPost]?
    @State private var error: String?
    @State private var limit = 6

    var body: some View {
        Section("Trending Posts") {
            if let posts {
                let visible = OrbitTrending.visible(posts, settings: settings)
                if visible.isEmpty {
                    Text("No trending posts from people you follow in the last 48 hours.")
                        .font(.subheadline).foregroundStyle(.secondary)
                } else {
                    ForEach(visible.prefix(limit)) { item in
                        ProfilePostRow(item: item)
                            .id([item.post.uri, item.post.cid, settings.nsfw.rawValue])
                            .listRowInsets(EdgeInsets())
                    }
                    if limit < visible.count {
                        Button("Load more") { limit += 3 }
                            .frame(maxWidth: .infinity, minHeight: 36)
                    }
                }
            } else if let error {
                Button(error + " Retry") { self.error = nil }
            } else {
                ProgressView().frame(maxWidth: .infinity)
                    .task { await load() }
            }
        }
        .listRowBackground(Color.canvas)
    }

    private func load() async {
        do {
            let ranked = try await OrbitTrending.load(session: session, settings: settings)
            guard !Task.isCancelled, session.activeDid == viewer else { return }
            posts = ranked
        } catch {
            guard !Task.isCancelled, session.activeDid == viewer else { return }
            self.error = error is DecodingError ? "Couldn’t read this timeline." : (friendlyError(error) ?? "Couldn’t load posts.")
        }
    }
}

// MARK: - Pushed search / trending topic results

extension PostSearchSort {
    static func landing(offset: CGFloat, width: CGFloat) -> Self? {
        guard let progress = TwoPageMotion.fraction(offset: offset, width: width) else { return nil }
        return progress < 0.5 ? .top : .latest
    }
}

/// Top and Latest as swipeable panes on the Home masonry — opened from a trending topic or
/// anywhere that wants a dedicated search page with a back swipe back to Search.
struct SearchResultsScreen: View {
    let query: String
    /// Optional tag filter (hashtag screens).
    var tag: String? = nil
    var isTrendingTopic = false
    var trendFeed: String? = nil

    @Environment(SessionStore.self) private var session
    @Environment(AppSettings.self) private var settings
    @State private var sort: PostSearchSort = .top
    @State private var pages: [PostSearchSort: SortPage] = [:]
    @State private var trend = TrendFeed.Timeline()
    @Environment(\.feedPlaybackActive) private var playbackActive
    @State private var generation = UUID()
    @State private var loadedKey: [String?] = []
    @State private var interactions = InteractionStore.shared
    @State private var pageID: PostSearchSort? = .top
    @State private var motion = TwoPageMotion()

    private struct SortPage {
        var posts: [FeedViewPost] = []
        var index = PostPageIndex()
        var packingScope = UUID()
        var cursor: String?
        var loading = false
        var loaded = false
        var error: String?
    }

    private var title: String { tag.map { "#\($0)" } ?? query }

    var body: some View {
        VStack(spacing: 0) {
            if session.isLoggedIn && !isTrendingTopic { SearchActions(query: title) }
            sortBar
            ScrollView(.horizontal) {
                HStack(spacing: 0) {
                    ForEach(PostSearchSort.allCases, id: \.self) { s in
                        sortGrid(s)
                            .containerRelativeFrame(.horizontal)
                            .frame(maxHeight: .infinity)
                            .environment(\.feedPlaybackActive, playbackActive && s == sort)
                            .accessibilityHidden(s != sort)
                            .id(s)
                    }
                }
                .scrollTargetLayout()
                .background(NoEdgeBounce(reservesBack: true))
            }
            .scrollIndicators(.hidden, axes: .horizontal)
            .scrollTargetBehavior(.paging)
            .scrollPosition(id: $pageID, anchor: .center)
            .onScrollGeometryChange(for: CGFloat?.self) { geo in
                TwoPageMotion.fraction(offset: geo.contentOffset.x + geo.contentInsets.leading,
                                       width: geo.containerSize.width)
            } action: { _, progress in
                motion.progress = progress
            }
            .onScrollPhaseChange { _, phase, context in
                // A drag that returns to its start must not switch the active video or cursor.
                guard phase == .idle else { return }
                let geo = context.geometry
                if let landed = PostSearchSort.landing(offset: geo.contentOffset.x + geo.contentInsets.leading,
                                                       width: geo.containerSize.width) {
                    sort = landed
                }
            }
            .accessibilityIdentifier("search-sort-pager")
            .background(Color.canvas)
        }
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if isTrendingTopic && session.isLoggedIn {
                ToolbarItem(placement: .topBarTrailing) {
                    FollowSearchButton(query: title)
                        .labelStyle(.iconOnly)
                        .accessibilityIdentifier("follow-trending-topic")
                }
            }
        }
        .task(id: [query, tag, trendFeed, session.activeDid]) {
            let key = [query, tag, trendFeed, session.activeDid]
            guard loadedKey != key || pages[.top]?.loaded != true else { return }
            loadedKey = key
            generation = UUID()
            pages = [:]
            trend = TrendFeed.Timeline()
            sort = .top
            pageID = .top
            await load(.top, reset: true)
            // Warm Latest in the background so the first swipe is instant.
            if trendFeed == nil, !Task.isCancelled, pages[.latest]?.loaded != true {
                await load(.latest, reset: true)
            }
        }
        .onChange(of: sort) { _, new in
            if trendFeed == nil, pages[new]?.loaded != true {
                Task { await load(new, reset: true) }
            }
        }
    }

    private var sortBar: some View {
        HStack(spacing: 0) {
            ForEach(PostSearchSort.allCases, id: \.self) { s in
                let selected = s == sort
                Button {
                    withAnimation(.snappy(duration: 0.24)) {
                        pageID = s
                        sort = s
                    }
                } label: {
                    Text(s.label)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(selected ? .primary : .secondary)
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
        .background(Color.canvas)
        .overlay(alignment: .bottom) { Divider() }
        .overlay(alignment: .bottom) {
            TwoPageUnderline(motion: motion, secondSelected: sort == .latest)
        }
    }

    @ViewBuilder
    private func sortGrid(_ s: PostSearchSort) -> some View {
        let page = pages[s] ?? SortPage()
        let visible = visibleResults(page.posts, hidden: interactions.hiddenURIs, safeOnly: settings.nsfw == .sfw)
        MasonryGrid(items: visible,
                    onReachEnd: { Task { await load(s, reset: false) } },
                    appendScope: page.packingScope) { item, width in
            PostCardView(item: item, width: width)
        }
        .refreshable { await load(s, reset: true) }
        .overlay {
            if visible.isEmpty {
                if page.loading || (!page.loaded && page.error == nil) {
                    ProgressView()
                } else if let error = page.error, page.posts.isEmpty {
                    ErrorRetryView(message: error) { await load(s, reset: true) }
                } else if page.cursor != nil {
                    Button("Load more") { Task { await load(s, reset: false) } }
                } else {
                    ContentUnavailableView("Nothing found", systemImage: "magnifyingglass",
                                           description: Text("No posts for “\(query)”."))
                        .scrollablePlaceholder()
                }
            }
        }
    }

    /// Top and Latest are views of the same feed, sharing one cursor and one request.
    private func loadTrend(_ uri: String, reset: Bool) async {
        var page = pages[.top] ?? SortPage()
        guard !page.loading, reset || page.cursor != nil, let at = ATUri(uri) else { return }
        let request = generation
        let viewer = session.activeDid
        let next = reset ? nil : page.cursor
        page.loading = true
        page.error = nil
        pages[.top] = page
        pages[.latest, default: SortPage()].loading = true
        do {
            let fetched = try await session.withAuthRetry { t in
                let did = at.did.hasPrefix("did:") ? at.did : try await BskyAPI.resolveHandle(t, handle: at.did)
                let feed = "at://\(did)/app.bsky.feed.generator/\(at.rkey)"
                return try await TrendFeed.batch(cursor: next) { cursor in
                    let page = try await BskyAPI.feed(t, uri: feed, limit: 50, cursor: cursor)
                    return (page.feed, page.cursor)
                }
            }
            guard request == generation, viewer == session.activeDid, !Task.isCancelled else { return }
            let fresh = fetched.feed.filter { item in
                let author = item.post.author.viewer
                guard author?.muted != true, author?.blockedBy != true, author?.blocking == nil,
                      item.post.viewer?.threadMuted != true else { return false }
                if item.reason?.isRepost == true, let by = item.reason?.by {
                    return !settings.hideRepostsFromDids.contains(by.did) && by.viewer?.muted != true
                        && by.viewer?.blocking == nil && by.viewer?.blockedBy != true
                }
                return true
            }
            for item in fresh { interactions.matches.remember(item.post) }
            if reset {
                page.packingScope = UUID()
                trend = TrendFeed.Timeline()
            }
            trend.append(fresh)
            page.posts = trend.top
            page.cursor = fetched.cursor
        } catch {
            guard request == generation, viewer == session.activeDid else { return }
            page.error = friendlyError(error)
        }
        page.loaded = true
        page.loading = false
        pages[.top] = page
        page.posts = trend.latest
        pages[.latest] = page
    }

    private func load(_ s: PostSearchSort, reset: Bool) async {
        if let trendFeed {
            guard reset || s == sort else { return }
            await loadTrend(trendFeed, reset: reset)
            return
        }
        let request = generation
        var page = pages[s] ?? SortPage()
        if page.loading { return }
        if !reset, page.cursor == nil { return }
        page.loading = true
        if reset {
            page.cursor = nil
            page.error = nil
        }
        pages[s] = page
        do {
            let matches = InteractionStore.shared.matches
            let result = try await session.withAuthRetry { [query, tag, cursor = page.cursor] t in
                try await BskyAPI.searchPosts(t, q: query, tag: tag, sort: s.rawValue, cursor: cursor)
            }
            guard request == generation, !Task.isCancelled else { return }
            for post in result.posts { matches.remember(post) }
            let mapped = page.index.newPosts(result.posts, reset: reset).map { FeedViewPost(post: $0) }
            if reset {
                page.packingScope = UUID()
                page.posts = mapped
            } else { page.posts += mapped }
            page.cursor = result.posts.isEmpty ? nil : result.cursor
            page.loaded = true
            page.error = nil
        } catch {
            if reset || page.posts.isEmpty {
                page.error = friendlyError(error)
            }
            page.loaded = true
        }
        guard request == generation else { return }
        page.loading = false
        pages[s] = page
    }
}

/// Posts for a hashtag — same Top / Latest masonry as a trending topic.
struct TagScreen: View {
    let tag: String

    var body: some View {
        SearchResultsScreen(query: "#\(tag)", tag: tag)
    }
}
