import SwiftUI

/// Search: typeahead people, post results in a grid, tag search, suggested follows & feeds.
struct SearchScreen: View {
    @Environment(SessionStore.self) private var session
    @Environment(AppSettings.self) private var settings
    @Environment(Router.self) private var router

    @State private var query = ""
    @State private var actors: [ProfileViewBasic] = []
    @State private var posts: [FeedViewPost] = []
    @State private var cursor: String?
    @State private var searching = false
    @State private var suggestedPeople: [ProfileViewBasic] = []
    @State private var suggestedFeeds: [GeneratorView] = []
    @State private var trends: [TrendView] = []
    @State private var searchTask: Task<Void, Never>?
    @State private var interactions = InteractionStore.shared
    @State private var sort: PostSearchSort = .top

    var body: some View {
        Group {
            if query.trimmingCharacters(in: .whitespaces).isEmpty {
                discover
            } else {
                results
            }
        }
        .navigationTitle("Search")
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) { AccountToolbarButton() }
        }
        .searchable(text: $query, prompt: "Search posts, people, #tags")
        .onChange(of: query) { debounceSearch() }
        .task { await loadDiscover() }
    }

    // MARK: Results (inline while typing)

    private var results: some View {
        VStack(spacing: 0) {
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
                MasonryGrid(items: posts.filter { !interactions.isHidden($0.post.uri) },
                            estimatedHeight: { item, w in
                                PostCardView.estimatedHeight(item: item, width: w, cardView: settings.cardView)
                            },
                            onReachEnd: { Task { await searchPosts(reset: false) } }) { item, width in
                    PostCardView(item: item, width: width)
                }
                if searching && posts.isEmpty {
                    ProgressView()
                } else if !searching && posts.isEmpty && actors.isEmpty {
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
            if !trends.isEmpty {
                Section("Trending") {
                    ForEach(trends) { trend in
                        Button {
                            // Push a dedicated results screen so back-swipe returns here, the
                            // grid matches Home, and Top / Latest can be swiped between.
                            router.push(.search(query: trend.displayName))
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
                }
            }
            if !suggestedPeople.isEmpty {
                Section("Suggested artists") {
                    ForEach(suggestedPeople) { user in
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
                }
            }
            if !suggestedFeeds.isEmpty {
                Section("Suggested feeds") {
                    ForEach(suggestedFeeds) { feed in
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
                }
            }
        }
        .listStyle(.insetGrouped)
    }

    // MARK: Data

    private func debounceSearch() {
        searchTask?.cancel()
        let q = query.trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty else { actors = []; posts = []; return }
        searchTask = Task {
            try? await Task.sleep(for: .milliseconds(350))
            guard !Task.isCancelled else { return }
            async let a: Void = searchActors(q)
            async let p: Void = searchPosts(reset: true)
            _ = await (a, p)
        }
    }

    private func searchActors(_ q: String) async {
        actors = (try? await session.withAuthRetry { t in
            try await BskyAPI.searchActorsTypeahead(t, q: q)
        }) ?? []
    }

    private func searchPosts(reset: Bool) async {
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
            for post in page.posts { matches.remember(post) }
            let mapped = page.posts.map { FeedViewPost(post: $0) }
            if reset { posts = mapped } else {
                let existing = Set(posts.map(\.id))
                posts += mapped.filter { !existing.contains($0.id) }
            }
            cursor = page.posts.isEmpty ? nil : page.cursor
        } catch {
            if reset { posts = [] }
            cursor = nil
        }
    }

    private func loadDiscover() async {
        guard suggestedPeople.isEmpty else { return }
        // Unspecced endpoint: treat an empty result as normal, never as an error.
        trends = await BskyAPI.trends(session.transport)
        if session.isLoggedIn {
            suggestedPeople = (try? await session.withAuthRetry { t in try await BskyAPI.suggestedFollows(t) }) ?? []
            suggestedFeeds = (try? await session.withAuthRetry { t in try await BskyAPI.suggestedFeeds(t) }) ?? []
        } else {
            // Guests: curated artist accounts double as suggestions.
            let t = session.transport
            let catalog = await DiscoveryService.shared.catalog()
            let artists = catalog?.artists ?? DiscoveryCatalog.bundledArtists
            let people = try? await BskyAPI.profiles(t, actors: Array(artists.prefix(10)))
            guard !Task.isCancelled, !session.isLoggedIn else { return }
            suggestedPeople = people ?? []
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

    @Environment(SessionStore.self) private var session
    @Environment(AppSettings.self) private var settings
    @State private var sort: PostSearchSort = .top
    @State private var pages: [PostSearchSort: SortPage] = [:]
    @State private var interactions = InteractionStore.shared
    @Namespace private var sortUnderline

    private struct SortPage {
        var posts: [FeedViewPost] = []
        var cursor: String?
        var loading = false
        var loaded = false
        var error: String?
    }

    private var current: SortPage { pages[sort] ?? SortPage() }

    var body: some View {
        VStack(spacing: 0) {
            sortBar
            ZStack {
                // Keep both panes alive so a swipe back to a loaded sort doesn't flash empty.
                ForEach(PostSearchSort.allCases, id: \.self) { s in
                    sortGrid(s)
                        .opacity(s == sort ? 1 : 0)
                        .allowsHitTesting(s == sort)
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
        .task(id: "\(query)-\(tag ?? "")") {
            pages = [:]
            sort = .top
            await load(.top, reset: true)
            // Warm Latest in the background so the first swipe is instant.
            Task { await load(.latest, reset: true) }
        }
        .onChange(of: sort) { _, new in
            if pages[new]?.loaded != true {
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
        .background(.bar)
        .overlay(alignment: .bottom) { Divider() }
    }

    @ViewBuilder
    private func sortGrid(_ s: PostSearchSort) -> some View {
        let page = pages[s] ?? SortPage()
        let visible = page.posts.filter { !interactions.isHidden($0.post.uri) }
        MasonryGrid(items: visible,
                    estimatedHeight: { item, w in
                        PostCardView.estimatedHeight(item: item, width: w, cardView: settings.cardView)
                    },
                    onReachEnd: { Task { await load(s, reset: false) } }) { item, width in
            PostCardView(item: item, width: width)
        }
        .refreshable { await load(s, reset: true) }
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

    private func load(_ s: PostSearchSort, reset: Bool) async {
        var page = pages[s] ?? SortPage()
        if page.loading { return }
        if !reset, page.cursor == nil, page.loaded { return }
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
            for post in result.posts { matches.remember(post) }
            let mapped = result.posts.map { FeedViewPost(post: $0) }
            if reset {
                page.posts = mapped
            } else {
                let existing = Set(page.posts.map(\.id))
                page.posts += mapped.filter { !existing.contains($0.id) }
            }
            page.cursor = result.posts.isEmpty ? nil : result.cursor
            page.loaded = true
            page.error = nil
        } catch {
            if reset || page.posts.isEmpty {
                page.error = friendlyError(error)
            }
            page.loaded = true
        }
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
