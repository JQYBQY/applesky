import SwiftUI

private func visibleResults(_ posts: [FeedViewPost], hidden: Set<String>, safeOnly: Bool) -> [FeedViewPost] {
    if hidden.isEmpty && !safeOnly { return posts }
    return posts.filter { !hidden.contains($0.post.uri) && (!safeOnly || !ContentLabels.isNsfw($0.post)) }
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
    @State private var sort: PostSearchSort = .top

    var body: some View {
        ZStack {
            if query.trimmingCharacters(in: .whitespaces).isEmpty {
                discover
            } else {
                results
            }
        }
        .toolbar(.hidden, for: .navigationBar)
        .scrollEdgeEffectHidden(true, for: .top)
        // Keep a single field mounted while switching between discovery and results.
        .safeAreaInset(edge: .bottom, spacing: 0) {
            HStack(spacing: 8) {
                searchField
                Button {
                    focused = false
                    router.push(.library(.history(query: query)))
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "clock.arrow.circlepath")
                        if !focused && query.isEmpty { Text("History").font(.subheadline.weight(.medium)) }
                    }
                    .padding(.horizontal, 12)
                    .frame(minWidth: 48, minHeight: 48)
                }
                .buttonStyle(.plain)
                .glassEffect(.regular, in: .capsule)
                .accessibilityLabel("Search history")
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 6)
        }
        .onChange(of: query) { debounceSearch() }
        .task(id: session.activeDid) {
            if discoveryViewer == session.activeDid {
                await loadDiscover()
                return
            }
            discoveryViewer = session.activeDid
            searchTask?.cancel()
            query = ""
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

    private var searchField: some View {
        HStack(spacing: 10) {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                .accessibilityHidden(true)
            TextField("Search Bluesky", text: $query)
                .focused($focused)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .submitLabel(.search)
                .onSubmit { focused = false }
                .accessibilityIdentifier("search-query")
            if !query.isEmpty {
                Button { query = ""; focused = true } label: {
                    Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                        .frame(width: 36, height: 44)
                }
                .accessibilityLabel("Clear search")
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

            if !posts.isEmpty || searching {
                sortPicker
            }

            ZStack {
                let visible = visibleResults(posts, hidden: interactions.hiddenURIs, safeOnly: settings.nsfw == .sfw)
                MasonryGrid(items: visible,
                            onReachEnd: { Task { await searchPosts(reset: false) } },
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

    private var sortPicker: some View {
        Picker("Sort", selection: $sort) {
            ForEach(PostSearchSort.allCases, id: \.self) { Text($0.label).tag($0) }
        }
        .pickerStyle(.segmented)
        .padding(.horizontal, 12)
        .padding(.bottom, 6)
        .onChange(of: sort) { Task { await searchPosts(reset: true) } }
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
                            if let uri = trend.feedURI {
                                router.push(.trend(title: trend.displayName, feed: uri))
                            } else {
                                router.push(.search(query: trend.displayName))
                            }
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

    private func debounceSearch() {
        searchTask?.cancel()
        let q = query.trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty else { actors = []; posts = []; index = PostPageIndex(); cursor = nil; return }
        searchTask = Task {
            try? await Task.sleep(for: .milliseconds(350))
            guard !Task.isCancelled else { return }
            async let a: Void = searchActors(q)
            async let p: Void = searchPosts(reset: true)
            _ = await (a, p)
        }
    }

    private func searchActors(_ q: String) async {
        let found = (try? await session.withAuthRetry { t in
            try await BskyAPI.searchActorsTypeahead(t, q: q)
        }) ?? []
        guard !Task.isCancelled, q == query.trimmingCharacters(in: .whitespaces) else { return }
        actors = found
    }

    private func searchPosts(reset: Bool) async {
        guard reset || (cursor != nil && !searching) else { return }
        let viewer = session.activeDid
        let ordering = sort
        if reset { cursor = nil }
        searching = true
        defer { searching = false }
        let q = query.trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty else { return }
        do {
            let matches = InteractionStore.shared.matches
            let page = try await session.withAuthRetry { [cursor, sort] t in
                try await BskyAPI.searchPosts(t, q: q, sort: sort.rawValue, cursor: cursor)
            }
            guard viewer == session.activeDid, !Task.isCancelled, ordering == sort,
                  q == query.trimmingCharacters(in: .whitespaces) else { return }
            for post in page.posts { matches.remember(post) }
            let mapped = index.newPosts(page.posts, reset: reset).map { FeedViewPost(post: $0) }
            if reset {
                packingScope = UUID()
                posts = mapped
            } else { posts += mapped }
            cursor = page.posts.isEmpty ? nil : page.cursor
        } catch {
            guard viewer == session.activeDid, !Task.isCancelled, ordering == sort,
                  q == query.trimmingCharacters(in: .whitespaces) else { return }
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

/// Top and Latest as swipeable panes on the Home masonry — opened from a trending topic or
/// anywhere that wants a dedicated search page with a back swipe back to Search.
struct SearchResultsScreen: View {
    let query: String
    /// Optional tag filter (hashtag screens).
    var tag: String? = nil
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
    @Namespace private var sortUnderline

    private struct SortPage {
        var posts: [FeedViewPost] = []
        var index = PostPageIndex()
        var packingScope = UUID()
        var cursor: String?
        var loading = false
        var loaded = false
        var error: String?
    }

    private var current: SortPage { pages[sort] ?? SortPage() }

    var body: some View {
        VStack(spacing: 0) {
            if session.isLoggedIn { SearchActions(query: tag.map { "#" + $0 } ?? query) }
            sortBar
            ZStack {
                // Keep both panes alive so a swipe back to a loaded sort doesn't flash empty.
                ForEach(PostSearchSort.allCases, id: \.self) { s in
                    sortGrid(s)
                        .environment(\.feedPlaybackActive, playbackActive && s == sort)
                        .opacity(s == sort ? 1 : 0)
                        .allowsHitTesting(s == sort)
                        .accessibilityHidden(s != sort)
                }
                if current.loading && current.posts.isEmpty {
                    ProgressView()
                } else if let error = current.error, current.posts.isEmpty {
                    ErrorRetryView(message: error) { await load(sort, reset: true) }
                } else if current.loaded && current.posts.isEmpty {
                    ContentUnavailableView("Nothing found", systemImage: "magnifyingglass",
                                           description: Text("No posts for “\(query)”."))
                        .scrollablePlaceholder()
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color.canvas)
        }
        .navigationTitle(tag.map { "#\($0)" } ?? query)
        .navigationBarTitleDisplayMode(.inline)
        // Leading edge stays free for the system back swipe to Search.
        .pagerSwipe(reservingLeadingEdge: true, canStep: canStepSort, onStep: stepSort)
        .task(id: [query, tag, trendFeed, session.activeDid]) {
            let key = [query, tag, trendFeed, session.activeDid]
            guard loadedKey != key || pages[.top]?.loaded != true else { return }
            loadedKey = key
            generation = UUID()
            pages = [:]
            trend = TrendFeed.Timeline()
            sort = .top
            await load(.top, reset: true)
            // Warm Latest in the background so the first swipe is instant.
            if trendFeed == nil, !Task.isCancelled { await load(.latest, reset: true) }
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
                    guard !selected else { return }
                    sort = s
                } label: {
                    Text(s.label)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(selected ? .primary : .secondary)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 10)
                        .overlay(alignment: .bottom) {
                            if selected {
                                Capsule()
                                    .fill(Color.primary)
                                    .frame(height: 3)
                                    .matchedGeometryEffect(id: "search-sort-underline", in: sortUnderline)
                            }
                        }
                }
                .buttonStyle(.plain)
            }
        }
        .animation(.easeOut(duration: 0.22), value: sort)
        .background(Color.canvas)
        .overlay(alignment: .bottom) { Divider() }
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
            if visible.isEmpty && !page.posts.isEmpty {
                if page.loading { ProgressView() }
                else if page.cursor != nil { Button("Load more") { Task { await load(s, reset: false) } } }
                else { ContentUnavailableView("No posts", systemImage: "text.alignleft") }
            }
        }
    }

    private func canStepSort(_ step: PagerStep) -> Bool {
        let all = PostSearchSort.allCases
        guard let index = all.firstIndex(of: sort) else { return false }
        switch step {
        case .next: return index + 1 < all.count
        case .previous: return index > 0
        }
    }

    private func stepSort(_ step: PagerStep) {
        let all = PostSearchSort.allCases
        guard let index = all.firstIndex(of: sort) else { return }
        switch step {
        case .next:
            guard index + 1 < all.count else { return }
            sort = all[index + 1]
        case .previous:
            guard index > 0 else { return }
            sort = all[index - 1]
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
