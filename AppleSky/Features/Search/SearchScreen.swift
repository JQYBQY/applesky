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
    @State private var containerWidth: CGFloat = 390
    /// `searchPosts` ranks by recency or by engagement; the API defaults to neither, so pick.
    @State private var sort: PostSearchSort = .latest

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

    // MARK: Results

    private var results: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 10) {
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
                }

                if !posts.isEmpty { sortPicker }
                postGrid
            }
            .padding(.vertical, 8)
        }
        .overlay {
            if searching && posts.isEmpty && actors.isEmpty {
                ProgressView()
            } else if !searching && posts.isEmpty && actors.isEmpty {
                ContentUnavailableView.search(text: query)
            }
        }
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

    private var postGrid: some View {
        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 8), count: 2), spacing: 8) {
            ForEach(posts.filter { !interactions.isHidden($0.post.uri) }) { item in
                PostCardView(item: item, width: (containerWidth - 24) / 2)
            }
            if cursor != nil && !posts.isEmpty {
                ProgressView().onAppear { Task { await searchPosts(reset: false) } }
            }
        }
        .padding(.horizontal, 8)
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { containerWidth = $0 }
    }

    // MARK: Discover (empty query)

    private var discover: some View {
        List {
            if !trends.isEmpty {
                Section("Trending") {
                    ForEach(trends) { trend in
                        Button {
                            // A trend's link is a bsky.app search or hashtag URL; the router
                            // knows how to open those natively already.
                            if let url = URL(string: trend.link), BskyLink.handles(url) {
                                router.open(url: url)
                            } else {
                                query = trend.displayName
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
                            settings.selectedFeed = FeedSource(kind: .custom, label: feed.displayName ?? "Feed",
                                                               uri: feed.uri, acceptsInteractions: feed.acceptsInteractions)
                            router.tab = .home
                        } label: {
                            HStack(spacing: 10) {
                                CachedImage(url: feed.avatar.flatMap(URL.init(string:)), targetWidth: 40)
                                    .frame(width: 40, height: 40)
                                    .clipShape(RoundedRectangle(cornerRadius: 8))
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(feed.displayName ?? "Feed").font(.subheadline.weight(.medium))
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
            let page = try await session.withAuthRetry { [cursor] t in
                try await BskyAPI.searchPosts(t, q: q, sort: sort.rawValue, cursor: cursor)
            }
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
            var people: [ProfileViewBasic] = []
            for (handle, _) in GuestFeed.accounts.prefix(10) {
                if let p = try? await BskyAPI.profile(t, actor: handle) { people.append(p.basic) }
            }
            suggestedPeople = people
        }
    }
}

/// Posts for a hashtag (artsky TagPage).
struct TagScreen: View {
    let tag: String

    @Environment(SessionStore.self) private var session
    @Environment(AppSettings.self) private var settings
    @State private var posts: [FeedViewPost] = []
    @State private var cursor: String?
    @State private var loading = false
    @State private var error: String?
    @State private var interactions = InteractionStore.shared

    var body: some View {
        Group {
            if let error, posts.isEmpty {
                ErrorRetryView(message: error) { await load(reset: true) }
            } else if posts.isEmpty && loading {
                ProgressView()
            } else {
                MasonryGrid(items: posts.filter { !interactions.isHidden($0.post.uri) },
                            estimatedHeight: { item, w in
                                PostCardView.estimatedHeight(item: item, width: w, cardView: settings.cardView)
                            },
                            onReachEnd: { Task { await load(reset: false) } }) { item, width in
                    PostCardView(item: item, width: width)
                }
                .refreshable { await load(reset: true) }
            }
        }
        .navigationTitle("#\(tag)")
        .navigationBarTitleDisplayMode(.inline)
        .task(id: tag) { await load(reset: true) }
    }

    private func load(reset: Bool) async {
        guard !loading else { return }
        loading = true
        defer { loading = false }
        if reset { cursor = nil }
        do {
            let page = try await session.withAuthRetry { [tag, cursor] t in
                try await BskyAPI.searchPosts(t, q: "#\(tag)", tag: tag, cursor: cursor)
            }
            let mapped = page.posts.map { FeedViewPost(post: $0) }
            if reset { posts = mapped } else {
                let existing = Set(posts.map(\.id))
                posts += mapped.filter { !existing.contains($0.id) }
            }
            cursor = page.posts.isEmpty ? nil : page.cursor
            error = nil
        } catch {
            if reset { self.error = friendlyError(error) }
        }
    }
}
