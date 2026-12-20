import SwiftUI

extension DiscoverySearch {
    /// Use the same visibility checks as the Forum reader, including author-hidden replies.
    static func conversation(_ root: String, session: SessionStore, settings: AppSettings) async throws -> [PostView] {
        guard let watch = session.forum else { throw CancellationError() }
        let prefs: [JSONValue]
        if let values = watch.preferences { prefs = values }
        else {
            prefs = try await session.forumRead(for: watch) { try await BskyAPI.preferences($0) }
            watch.updatePreferences(prefs)
        }
        let tree = try await session.forumRead(for: watch) { try await BskyAPI.thread($0, uri: root, depth: 100, parentHeight: 0) }
        let visibility = ForumVisibility(prefs)
        guard let post = tree.post, post.uri == root, visibility.allows(post, settings: settings) else { return [] }
        let hidden = try await session.forumRead(for: watch) { t in
            await BskyAPI.threadgateRecord(t, did: post.author.did, postUri: root).hiddenReplies
        }
        guard session.forum === watch, !Task.isCancelled else { throw CancellationError() }
        let summary = visibility.summary(tree, root: root, hidden: Set(hidden), settings: settings)
        Notebook.shared.receivedReply(root: root, date: summary.activity.date, viewer: session.activeDid)
        return ForumTranscript(root: post, summary: summary).posts
    }
}

enum UpdateSource: Hashable {
    case search(String), person(String), discussion(String), repo(URL)
    static func sources(_ ideas: [Interest], watched: [String]) -> [Self] {
        var result: [Self] = []
        for idea in ideas {
            if let raw = idea.repository, let url = URL(string: raw) { result.append(.repo(url)) }
            result += idea.contributors.map { .person($0) }
            result += idea.threads.map { .discussion($0) }
            result += idea.queries.map { .search($0) }
        }
        result += watched.map { .discussion($0) }
        var seen = Set<Self>()
        return result.filter { seen.insert($0).inserted }
    }

    @MainActor func load(session: SessionStore, settings: AppSettings) async throws -> [Visit] {
        let posts: [PostView]
        var updates: [Visit] = []
        var context: String
        switch self {
        case .discussion(let root):
            posts = try await DiscoverySearch.conversation(root, session: session, settings: settings)
            context = "Discussion"
        case .search(let query):
            posts = try await DiscoverySearch.posts(query, session: session, settings: settings)
            context = query
        case .person(let actor):
            let page = try await session.withAuthRetry { try await BskyAPI.authorFeed($0, actor: actor, limit: 15) }
            posts = page.feed.filter { $0.reason == nil }.map(\.post)
            context = "Contributor"
        case .repo(let url):
            if let tangled = TangledProject(url) {
                let owner = try await ThreadSource.identifier(tangled.owner)
                let result: JSONValue = try await ThreadSource.tangled.get("org.tangled.repo.getRepoByName",
                    params: ["owner": owner, "name": tangled.name])
                guard let uri = result.string("uri"), let repo = ATUri(uri),
                      result["value"]?["declaration"]?.string("owner") == owner else { throw URLError(.badServerResponse) }
                for pulls in [true, false] {
                    let entries = try await tangled.tickets(repo.did, pulls: pulls)
                    for ticket in entries {
                        if let date = ticket.date {
                            updates.append(Visit(kind: .link, target: ticket.id.absoluteString, title: tangled.name + " · " + (pulls ? "Pull request" : "Issue"),
                                                 detail: ticket.title, date: date))
                        }
                    }
                }
                return updates
            }
            if let path = ThreadSource.path(url, hosts: ["github.com"]), path.count == 2 {
                let api = URL(string: "https://api.github.com/repos")!.appending(component: path[0]).appending(component: path[1]).appending(component: "releases")
                struct Release: Decodable { var html_url: URL; var tag_name: String; var published_at: String? }
                let (data, response) = try await URLSession.shared.data(from: api)
                guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
                return try JSONDecoder().decode([Release].self, from: data).compactMap { release in
                    guard let date = release.published_at.flatMap(parseISODate), release.html_url.host == "github.com" else { return nil }
                    return Visit(kind: .link, target: release.html_url.absoluteString, title: path[1] + " · Release", detail: release.tag_name, date: date)
                }
            }
            posts = try await DiscoverySearch.posts("*", session: session, settings: settings, url: url.absoluteString)
            context = "Repository mention"
        }
        let policy = ForumVisibility(session.forum?.preferences ?? [])
        for post in posts where policy.allows(post, settings: settings) {
            guard let date = parseISODate(post.record?.createdAt ?? post.indexedAt ?? "") else { continue }
            var row = Visit.entry(post)
            row.date = date
            let category = ThreadContribution.collect(root: post.forumRoot, posts: [post]).first?.kind.rawValue
            row.title = (category ?? context) + " · " + row.title
            updates.append(row)
        }
        return updates
    }
}

struct CatchUpView: View {
    @Environment(SessionStore.self) private var session
    @Environment(AppSettings.self) private var settings
    @Environment(Router.self) private var router
    @State private var library = DiscoveryLibrary.shared
    @State private var entries: [Visit] = []
    @State private var sources: [UpdateSource] = []
    @State private var busy = false
    @State private var failed: [UpdateSource] = []
    @State private var started = Date()
    @State private var next = 0
    @State private var allDates = false
    @State private var selected: UUID?
    @State private var request = UUID()

    var body: some View {
        let since = library.prefs.caughtUp ?? .distantPast
        let visible = entries.filter { allDates || $0.date > since }
        List {
            Section {
                Button("Track a project", systemImage: "plus.circle") { router.push(.library(.edit(Interest(name: "", queries: [], project: true)))) }
                Picker("Show", selection: $selected) {
                    Text("All interests and watched threads").tag(UUID?.none)
                    ForEach(library.prefs.interests) { idea in Text(idea.name).tag(Optional(idea.id)) }
                }
                Toggle("Include earlier activity", isOn: $allDates)
            } footer: {
                Text("Checks recent Bluesky posts, linked discussions, GitHub releases and Tangled activity when you open this page. Each source returns a limited recent sample.")
            }
            let ready = Notebook.shared.data.reminders.filter { ($0.due ?? .distantFuture) <= Date() }
            if selected == nil, !ready.isEmpty {
                Section("Ready to revisit") {
                    ForEach(ready) { VisitRow(item: $0.item) }
                    Button("Manage reminders") { router.push(.library(.reminders)) }
                }
            }
            if !failed.isEmpty {
                Button("Retry \(failed.count) unavailable sources") {
                    let retry = failed
                    failed = []
                    sources += retry
                    Task { await check() }
                }.disabled(busy)
            }
            Section(allDates ? "Recent activity" : "Since last catch-up") {
                if visible.isEmpty && !busy {
                    Text(sources.isEmpty ? "Follow an idea or watch a discussion to get started." : "No new items from checked sources.")
                        .foregroundStyle(.secondary)
                }
                ForEach(visible) { VisitRow(item: $0) }
                if busy { ProgressView("Checking sources…") }
                else if next < sources.count {
                    Button("Check more sources (\(sources.count - next) left)") { Task { await check() } }
                } else if selected == nil && failed.isEmpty && !visible.isEmpty && !allDates {
                    Button("Mark caught up", systemImage: "checkmark") { library.prefs.caughtUp = started }
                }
            }
        }
        .navigationTitle("Catch Up")
        .task(id: [selected?.uuidString, session.activeDid, String(library.revision), settings.nsfw.rawValue]) { await reload() }
        .refreshable { await reload() }
    }

    private func reload() async {
        request = UUID()
        started = Date()
        let pending = Notebook.shared.data.reminders.filter { $0.due == nil }.map(\.root)
        let watched = selected == nil ? pending + Array(session.forum?.roots ?? []).sorted() : []
        sources = UpdateSource.sources(library.prefs.interests.filter { selected == nil || $0.id == selected }, watched: watched)
        entries = []; failed = []; next = 0; busy = false
        await check()
    }

    private func check() async {
        guard !busy else { return }
        busy = true
        let token = request, viewer = session.activeDid
        defer { if token == request { busy = false } }
        var seen = Set(entries.map(\.id))
        for source in sources.dropFirst(next).prefix(6) {
            guard token == request, session.activeDid == viewer, !Task.isCancelled else { return }
            do {
                let found = try await source.load(session: session, settings: settings)
                guard token == request, session.activeDid == viewer, !Task.isCancelled else { return }
                entries += found.filter { seen.insert($0.id).inserted }
                entries.sort { $0.date > $1.date }
            } catch {
                guard token == request, !Task.isCancelled else { return }
                failed.append(source)
            }
            next += 1
        }
    }
}
