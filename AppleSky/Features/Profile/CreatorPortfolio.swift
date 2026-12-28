import SwiftUI

struct CreatorPortfolio: View {
    enum Filter: String, CaseIterable {
        case images = "Images", videos = "Videos", links = "Links", popular = "Popular", all = "All posts"
        func includes(_ post: PostView) -> Bool {
            switch self {
            case .all, .popular: true
            case .links: !PostLinks.urls(in: post).isEmpty
            case .images: PostMedia.source(post.embed)?.isVideo == false
            case .videos: PostMedia.source(post.embed)?.isVideo == true
            }
        }
    }
    let actor: String
    @Environment(SessionStore.self) private var session
    @Environment(Router.self) private var router
    @Environment(AppSettings.self) private var settings
    @State private var posts: [PostView] = []
    @AppStorage("portfolioFilter") private var filter = Filter.images
    @State private var query = ""
    @State private var busy = false
    @State private var more = true
    @State private var cursor: String?
    @State private var failure: String?
    @State private var shared: [String] = []
    @State private var communities: [String] = []
    private var visible: [PostView] {
        let policy = ForumVisibility(session.forum?.preferences ?? [])
        let matches = posts.filter { policy.allows($0, settings: settings) && filter.includes($0) &&
            CollectionScope.matches($0, query) }
        if filter != .popular { return matches }
        return matches.sorted { ($0.likeCount ?? 0) > ($1.likeCount ?? 0) }
    }
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                Picker("Show", selection: $filter) {
                    ForEach(Filter.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }.pickerStyle(.menu).buttonStyle(.bordered)
                if !shared.isEmpty { Text("Shared topics · " + shared.joined(separator: " · ")).font(.footnote).foregroundStyle(.secondary) }
                if !communities.isEmpty {
                    Text("Posts in your saved communities · " + communities.joined(separator: " · "))
                        .font(.footnote).foregroundStyle(.secondary)
                }
                let matches = visible
                if matches.isEmpty && !busy { Text("No matches in loaded posts").foregroundStyle(.secondary) }
                PortfolioGrid(matches: matches)
                if busy { ProgressView().frame(maxWidth: .infinity) }
                else if more {
                    Button(failure ?? "Load more posts") { Task { await load() } }.frame(maxWidth: .infinity)
                }
            }.padding(.horizontal, 10)
        }
        .navigationTitle("Portfolio").navigationBarTitleDisplayMode(.inline)
        .searchable(text: $query, prompt: "Search this creator")
        .onChange(of: query) { old, new in
            if old.isEmpty && !new.isEmpty && filter == .images { filter = .all }
        }
        .task { if posts.isEmpty { await load() } }
    }

    private func load() async {
        guard !busy, more else { return }
        let viewer = session.activeDid
        busy = true
        failure = nil
        defer { busy = false }
        do {
            let prior = cursor
            let page = try await session.withAuthRetry { t in
                try await BskyAPI.authorFeed(t, actor: actor, filter: "posts_no_replies", limit: 75, cursor: prior)
            }
            guard !Task.isCancelled, session.activeDid == viewer else { return }
            var seen = Set(posts.map(\.uri))
            let policy = ForumVisibility(session.forum?.preferences ?? [])
            let fresh = page.feed.filter { ProfileSection.posts.includes($0) && $0.post.author.did == actor &&
                seen.insert($0.post.uri).inserted && policy.allows($0.post, settings: settings) }.map(\.post)
            posts += fresh
            cursor = page.cursor
            more = cursor != nil && cursor != prior
            let safe = fresh.filter { !ContentLabels.isNsfw($0) }
            let topics = DiscoveryLibrary.shared.prefs.interests.filter { idea in
                idea.queries.contains { q in safe.contains { $0.text.localizedCaseInsensitiveContains(q) } }
            }.map(\.name)
            if let viewer {
                let channels = Set(safe.compactMap(\.discussionChannel))
                let names = ForumSpaceBookmarks.list(viewer).filter { channels.contains($0.channel) }.map(\.title)
                communities = Array(Interest.unique(communities + names).prefix(4))
            }
            let tags = Set(safe.flatMap(ForumCommunity.tags))
            let joined = (session.forum?.interests.joined ?? []).filter { tags.contains($0) }.map { "#" + $0 }
            shared = Array(Interest.unique(shared + topics + joined).prefix(5))
        } catch { failure = "Retry loading posts" }
    }
}

struct PortfolioGrid: View {
    @Environment(Router.self) private var router
    @Environment(AppSettings.self) private var settings
    let matches: [PostView]
    var body: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 148), spacing: 5)], spacing: 5) {
            ForEach(matches, id: \.uri) { post in
                Button { router.open(post) } label: {
                    ZStack(alignment: .bottomTrailing) {
                        Color.secondary.opacity(0.12)
                        if ContentLabels.isNsfw(post) && settings.nsfw != .nsfw {
                            Image(systemName: "eye.slash").frame(maxWidth: .infinity, maxHeight: .infinity)
                        } else if !settings.textOnly, let media = PostMedia.source(post.embed), let url = media.previewURL {
                            CachedImage(url: url, targetWidth: 240)
                            if media.isVideo || media.count > 1 {
                                Image(systemName: media.isVideo ? "play.fill" : "square.on.square")
                                    .foregroundStyle(.white).padding(8).shadow(radius: 3)
                            }
                        } else {
                            Text(post.displayText(textOnly: true)).font(.subheadline)
                                .multilineTextAlignment(.leading).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading).padding(10)
                        }
                    }.aspectRatio(1, contentMode: .fit).clipShape(.rect(cornerRadius: 12))
                }.buttonStyle(.plain)
            }
        }
    }
}
