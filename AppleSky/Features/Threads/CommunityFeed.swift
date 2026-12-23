import SwiftUI
import CryptoKit

extension PostView {
    var discussionChannel: String? {
        record?.tags?.first {
            $0.utf8.count == 37 && $0.hasPrefix("atgrp") &&
            $0.dropFirst(5).allSatisfy { $0.isHexDigit && !$0.isUppercase }
        }
    }
}

extension ForumSpace {
    /// Bluesky's additional tags survive handle changes and consume no body text.
    /// This identifies a public discussion channel, never a membership assertion.
    var channel: String {
        "atgrp" + SHA256.hash(data: Data(did.utf8)).prefix(16).map { String(format: "%02x", $0) }.joined()
    }

    func recentTopics(_ owner: String) -> [String] {
        UserDefaults.standard.stringArray(forKey: "Forum.channel.\(owner).\(did)") ?? []
    }

    func rememberTopic(_ uri: String, owner: String) {
        let previous = recentTopics(owner).filter { $0 != uri }
        UserDefaults.standard.set([uri] + Array(previous.prefix(24)), forKey: "Forum.channel.\(owner).\(did)")
        if !ForumSpaceBookmarks.list(owner).contains(where: { $0.id == id }) {
            ForumSpaceBookmarks.toggle(self, did: owner)
        }
    }
}

struct CommunityFeed: View {
    let spaces: [ForumSpace]
    let watch: ForumWatch
    let perform: (CommunityAction) -> Void
    @Environment(SessionStore.self) private var session
    @Environment(AppSettings.self) private var settings
    @State private var feed = ForumDiscovery()
    @State private var ballot = ForumBallot()
    @State private var order = ForumOrder.mix
    @State private var recent: [PostView] = []
    @State private var query = ""
    @State private var loading = false
    @State private var ready = false
    @State private var mode: NsfwPreference?

    private let scope: ForumScope
    private let channelIndices: [String: Int]

    init(spaces: [ForumSpace], watch: ForumWatch, perform: @escaping (CommunityAction) -> Void) {
        self.spaces = spaces
        self.watch = watch
        self.perform = perform
        // Resolve each community's stable channel once, not for every
        // (community, post) pair when typing, scrolling or updating votes.
        let channels = spaces.map(\.channel)
        scope = ForumScope(communityTags: channels)
        channelIndices = Dictionary(zip(channels, spaces.indices), uniquingKeysWith: min)
    }

    private func group(for post: PostView) -> ForumSpace? {
        guard spaces.count > 1, let tags = post.record?.tags,
              let index = tags.compactMap({ channelIndices[$0] }).min() else { return nil }
        return spaces[index]
    }

    private var visible: [PostView] {
        guard ready, mode == settings.nsfw, session.forum === watch else { return [] }
        let channels = Set(scope.communityTags)
        var seen = Set<String>()
        var result: [PostView] = []
        func include(_ snapshot: PostView) {
            let post = InteractionStore.shared.currentVersion(of: snapshot)
            guard post.record?.reply == nil, !channels.isDisjoint(with: post.record?.tags ?? []),
                  feed.policy.allows(post, settings: settings), seen.insert(post.uri).inserted else { return }
            result.append(post)
        }
        for post in recent { include(post) }
        for thread in feed.threads { include(thread.root) }
        return result
    }

    private func ranked(_ posts: [PostView]) -> [PostView] {
        let byID = Dictionary(uniqueKeysWithValues: posts.indices.lazy.map { (posts[$0].uri, $0) })
        let candidates = posts.map { post in
            let created = parseISODate(post.record?.createdAt ?? post.indexedAt ?? "") ?? .distantPast
            return ForumCandidate(id: post.uri, created: created, activity: feed.activity[post.uri] ?? created,
                                  likes: InteractionStore.shared.likeCount(for: post), replies: post.replyCount ?? 0,
                                  watched: watch.contains(post.uri), joined: true, vote: ballot.mine.contains(post.uri) ? -1 : 0, downvotes: ballot.count(post.uri))
        }
        return ForumCandidate.ordered(candidates, by: order).compactMap { byID[$0].map { posts[$0] } }
    }

    var body: some View {
        let topics = visible
        let single = spaces.count == 1 ? spaces.first : nil
        Section {
            if let single {
                Button("Start a discussion", systemImage: "square.and.pencil") { perform(.compose(single, "")) }
            }
            NavigationLink {
                CommunityLibrary(roots: topics, space: single, watch: watch, perform: perform)
            } label: {
                Label("Thread highlights, wikis and projects", systemImage: "books.vertical")
            }
        } header: { Text("Public forum") } footer: {
            Text("These discussions are public Bluesky posts tagged for this group. Anyone can read or use the tag. Group membership and private spaces are separate.")
        }
        Section {
            TextField("Search loaded topics", text: $query)
            Picker("Sort", selection: $order) {
                ForEach(ForumOrder.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }
            if loading { ProgressView("Finding discussions") }
            if feed.failed {
                Button("Some results couldn’t load. Retry") { Task { await load() } }
            } else if !loading && topics.isEmpty {
                Text("No public discussions found yet.").foregroundStyle(.secondary)
            }
            ForEach(ranked(topics).filter { post in
                query.isEmpty || post.text.localizedCaseInsensitiveContains(query) ||
                    post.author.handle.localizedCaseInsensitiveContains(query)
            }) { post in
                let group = group(for: post)
                let thread = SavedThread(root: post, replyCount: post.replyCount ?? 0,
                    lastActivity: feed.activity[post.uri] ?? parseISODate(post.record?.createdAt ?? post.indexedAt ?? "") ?? .distantPast,
                    latestReply: nil)
                SavedThreadRow(thread: thread, unread: watch.isUnread(post.uri), pinned: watch.isPinned(post.uri),
                               watch: watch, ballot: ballot, discover: true, tag: nil, browse: { _ in },
                               beforeVote: {}, openTopic: {
                                   watch.select(post, mode: settings.nsfw.rawValue)
                                   perform(.topic(post.uri))
                               },
                               openAuthor: { perform(.profile(post.author.did)) },
                               reply: { perform(.reply(post)) }, communityLabel: group?.handle,
                               shareRequest: { perform(.share($0)) }) {
                    PostMoreMenu(post: post) { PostContextMenu(post: post, compact: true) }
                }
                .listRowInsets(EdgeInsets()).listRowSeparator(.hidden)
            }
            if feed.hasMore && !loading {
                Button("Load more discussions") { Task { await load(more: true) } }
            }
            Button("Refresh discussions", systemImage: "arrow.clockwise") { Task { await load() } }.disabled(loading)
        } header: { Text("Discussions") }
        .task(id: settings.nsfw) { await load() }
    }

    private func load(more: Bool = false) async {
        guard !loading, let did = session.activeDid, session.forum === watch else { return }
        loading = true
        defer { loading = false }
        let preference = settings.nsfw
        if !more {
            ready = false
            recent = []
        }
        await feed.load(scope, session: session, watch: watch, settings: settings, more: more, refresh: !more)
        guard !Task.isCancelled, session.forum === watch, preference == settings.nsfw else { return }
        if !more {
            let ids = Array(spaces.flatMap { $0.recentTopics(did) }.prefix(25))
            if !ids.isEmpty {
                let prefs = feed.failed ? try? await session.forumPreferences(for: watch) : watch.preferences
                if let prefs { recent = await recentPosts(ids, policy: ForumVisibility(prefs)) }
            }
        }
        guard !Task.isCancelled, session.forum === watch, preference == settings.nsfw else { return }
        mode = preference
        ready = true
        await ballot.refresh(visible.map(\.uri), watch: watch, session: session)
    }

    private func recentPosts(_ ids: [String], policy: ForumVisibility) async -> [PostView] {
        let fetched = try? await session.forumRead(for: watch) { try await BskyAPI.posts($0, uris: ids) }
        let requested = Set(ids)
        return (fetched ?? []).filter { requested.contains($0.uri) && policy.allows($0, settings: settings) }
    }
}


struct CommunityLibrary: View {
    let roots: [PostView]
    let space: ForumSpace?
    let watch: ForumWatch
    let perform: (CommunityAction) -> Void
    @Environment(SessionStore.self) private var session
    @Environment(AppSettings.self) private var settings
    @State private var kind: ThreadContributionKind?
    @State private var contributions: [ThreadContribution] = []
    @State private var loaded = 0
    @State private var busy = false
    @State private var failed = false
    @State private var query = ""
    @State private var policy = ForumVisibility([])
    @State private var repo = ""
    private var add: ((String) -> Void)? {
        guard let space else { return nil }
        return { perform(.compose(space, $0)) }
    }

    var body: some View {
        List {
            if let add {
                Section("Contribute") {
                    NavigationLink { LichenSearch(root: nil, add: add) } label: {
                        Label("Browse or create a wiki article", systemImage: "book.pages")
                    }
                    DisclosureGroup("Connect a Tangled project") {
                        TextField("https://tangled.org/owner/repo", text: $repo)
                            .autocorrectionDisabled().textInputAutocapitalization(.never).keyboardType(.URL)
                        if let url = URL(string: repo), let project = TangledProject(url) {
                            NavigationLink("Review project") { TangledProjectView(project: project, add: add) }
                        }
                    }
                    Menu("New contribution", systemImage: "plus.circle") {
                        ForEach(ThreadContributionKind.allCases, id: \.self) { value in
                            Button(value.rawValue, systemImage: value.icon) { add(value.prefix) }
                        }
                    }
                }
            }
            Section {
                Picker("Show", selection: $kind) {
                    Text("All contributions").tag(ThreadContributionKind?.none)
                    ForEach(ThreadContributionKind.allCases, id: \.self) { value in
                        Text(value.title).tag(Optional(value))
                    }
                }
                ForEach(contributions.filter(matches)) { entry in
                    VStack(alignment: .leading, spacing: 5) {
                        Label(entry.kind.rawValue, systemImage: entry.kind.icon).font(.caption.bold()).foregroundStyle(.tint)
                        Text(verbatim: entry.text).lineLimit(5)
                        Text(verbatim: "@" + entry.post.author.handle).font(.caption).foregroundStyle(.secondary)
                        ForEach(entry.links, id: \.self) { url in
                            if let project = TangledProject(url) {
                                Button(project.name, systemImage: "hammer") { target = project.source }
                            } else if let page = LichenPage(url) {
                                Button(page.slug ?? page.wiki, systemImage: "book.pages") { target = url }
                            } else { Link(url.absoluteString, destination: url).lineLimit(1) }
                        }
                        Button("Open discussion") { perform(.topic(entry.post.forumRoot)) }.font(.subheadline)
                    }.buttonStyle(.borderless)
                }
                if busy { ProgressView("Reading discussions") }
                else if contributions.filter(matches).isEmpty { Text("No matching contributions yet.").foregroundStyle(.secondary) }
                if failed { Button("Retry unavailable discussions") { Task { await load(reset: true) } } }
                if loaded < roots.count && !busy {
                    Button("Read more discussions") { Task { await load() } }
                }
            } footer: {
                Text("Includes visible links and labeled contributions from \(loaded) of \(roots.count) loaded discussions.")
            }
        }
        .navigationTitle("Community library").navigationBarTitleDisplayMode(.inline)
        .searchable(text: $query, prompt: "Find a resource or solution")
        .task(id: settings.nsfw) { await load(reset: true) }
        .navigationDestination(item: $target) { url in
            if let project = TangledProject(url) { TangledProjectView(project: project, add: add) }
            else if let page = LichenPage(url) { LichenReader(page: page, root: nil, add: add) }
        }
    }
    @State private var target: URL?

    private func matches(_ entry: ThreadContribution) -> Bool {
        guard session.forum === watch, policy.allows(entry.post, settings: settings),
              !RichText.hasSpoilers(entry.text), kind.map(entry.categories.contains) ?? true else { return false }
        return query.isEmpty || entry.text.localizedCaseInsensitiveContains(query) ||
            entry.post.author.handle.localizedCaseInsensitiveContains(query) ||
            entry.links.contains { $0.absoluteString.localizedCaseInsensitiveContains(query) }
    }

    private func load(reset: Bool = false) async {
        guard !busy, session.forum === watch else { return }
        busy = true
        defer { busy = false }
        if reset { contributions = []; loaded = 0; failed = false }
        guard let prefs = try? await session.forumPreferences(for: watch) else {
            failed = true
            return
        }
        policy = ForumVisibility(prefs)
        for snapshot in roots.dropFirst(loaded).prefix(8) {
            guard session.forum === watch, !Task.isCancelled else { return }
            defer { loaded += 1 }
            do {
                let tree = try await session.forumRead(for: watch) { client in
                    try await BskyAPI.thread(client, uri: snapshot.uri, depth: 100, parentHeight: 0)
                }
                guard let root = tree.post, root.uri == snapshot.uri, policy.allows(root, settings: settings) else { continue }
                let hidden = try await session.forumRead(for: watch) { client in
                    await BskyAPI.threadgateRecord(client, did: root.author.did, postUri: root.uri).hiddenReplies
                }
                let summary = policy.summary(tree, root: root.uri, hidden: Set(hidden), settings: settings)
                let posts = [root] + summary.newestFirst.compactMap(\.post)
                contributions += ThreadContribution.collect(root: root.uri, posts: posts)
            } catch { if !Task.isCancelled { failed = true } }
        }
        contributions.sort { ($0.date ?? .distantPast) > ($1.date ?? .distantPast) }
    }
}
