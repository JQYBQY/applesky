import SwiftUI

enum ThreadContributionKind: String, CaseIterable {
    case resource = "Resource", update = "Update", solution = "Solution", project = "Project", wiki = "Wiki"
    var title: String { rawValue + "s" }
    var prefix: String { "[" + rawValue + "] " }
    var icon: String {
        switch self {
        case .resource: "link"
        case .update: "clock.arrow.circlepath"
        case .solution: "lightbulb"
        case .project: "hammer"
        case .wiki: "book.pages"
        }
    }
}

struct ThreadContribution: Identifiable {
    typealias Kind = ThreadContributionKind
    let post: PostView
    let highlighted: PostView?
    let kind: Kind
    let text: String
    let links: [URL]
    let categories: Set<Kind>
    let date: Date?
    var id: String { post.uri }

    /// Only index posts already cleared by the thread's visibility policy.
    /// Replies with their own commentary retain their own attribution even if
    /// they discuss a resource another person already linked.
    static func collect(root: String, posts: [PostView]) -> [Self] {
        var seen = Set<String>()
        // Only nominations need to look up a source. Keep offsets rather than
        // another copy of every post in a long conversation.
        var sources: [String: Int]?
        func source(_ uri: String) -> PostView? {
            if sources == nil {
                var index: [String: Int] = [:]
                for i in posts.indices where posts[i].forumRoot == root && index[posts[i].uri] == nil {
                    index[posts[i].uri] = i
                }
                sources = index
            }
            return sources?[uri].map { posts[$0] }
        }
        return posts.compactMap { post -> Self? in
            guard post.forumRoot == root, seen.insert(post.uri).inserted else { return nil }
            var text = post.text.trimmingCharacters(in: .whitespacesAndNewlines)
            let prefix = text.first == "[" ? text.lowercased() : nil
            let marker = prefix.flatMap { prefix in
                Kind.allCases.first { prefix.hasPrefix("[\($0.rawValue.lowercased())]") }
            }
            if let marker { text = String(text.dropFirst(marker.rawValue.count + 2)).trimmingCharacters(in: .whitespacesAndNewlines) }
            var links = PostLinks.urls(in: post)
            if links.isEmpty, text.contains("://"), let detector = RichText.linkDetector {
                let matches = detector.matches(in: text, range: NSRange(text.startIndex..., in: text))
                links = matches.compactMap(\.url)
            }
            guard marker != nil || !links.isEmpty else { return nil }
            var distinct = Set<URL>()
            links = links.filter {
                guard let scheme = $0.scheme?.lowercased(), ["http", "https"].contains(scheme),
                      $0.host != nil, $0.user == nil, $0.password == nil else { return false }
                return distinct.insert($0).inserted
            }
            // Resolve a nomination only against this already-filtered transcript.
            // A shared URL must never fetch a hidden, deleted or unrelated reply.
            let highlighted = marker == nil ? nil : links.lazy.compactMap { link -> PostView? in
                guard let path = ThreadSource.path(link, hosts: ["bsky.app"]), path.count == 4,
                      path[0] == "profile", path[2] == "post" else { return nil }
                let uri = "at://\(path[1])/app.bsky.feed.post/\(path[3])"
                return uri == post.uri ? nil : source(uri)
            }.first
            var kinds = Set<Kind>()
            for link in links {
                if TangledProject(link) != nil || (ThreadSource.path(link, hosts: ["github.com", "gitlab.com", "codeberg.org"])?.count ?? 0) >= 2 { kinds.insert(.project) }
                else if LichenPage(link) != nil { kinds.insert(.wiki) }
                else { kinds.insert(.resource) }
            }
            if let marker, !text.isEmpty || !links.isEmpty { kinds.insert(marker) }
            guard let kind = marker ?? Kind.allCases.first(where: kinds.contains), !kinds.isEmpty else { return nil }
            return Self(post: post, highlighted: highlighted, kind: kind, text: text, links: links, categories: kinds,
                        date: parseISODate(post.record?.createdAt ?? post.indexedAt ?? ""))
        }.sorted { lhs, rhs in
            lhs.date == rhs.date ? lhs.id < rhs.id : (lhs.date ?? .distantPast) > (rhs.date ?? .distantPast)
        }
    }

    static func reference(_ post: PostView, kind: Kind) -> String? {
        guard let at = ATUri(post.uri), at.collection == "app.bsky.feed.post" else { return nil }
        return kind.prefix + "https://bsky.app/profile/\(at.did)/post/\(at.rkey)"
    }
}

struct LivingThread: View {
    typealias Kind = ThreadContributionKind
    let root: PostView
    let entries: [ThreadContribution]
    let jump: (String) -> Void
    let add: ((String) -> Void)?
    @State var kind: Kind?
    @State private var query = ""
    @State private var oldest = false
    @State private var projectLink = ""
    @State private var opened: URL?

    private var filtered: [ThreadContribution] {
        let matches = entries.filter { entry in
            if let kind, !entry.categories.contains(kind) { return false }
            return query.isEmpty || entry.text.localizedCaseInsensitiveContains(query)
                || ("@" + entry.post.author.handle).localizedCaseInsensitiveContains(query)
                || entry.links.contains { $0.absoluteString.localizedCaseInsensitiveContains(query) }
        }
        return oldest ? Array(matches.reversed()) : matches
    }

    var body: some View {
        List {
            Section {
                Text(verbatim: root.forumSubject).font(.headline).lineLimit(3)
                ScrollView(.horizontal) {
                    HStack {
                        filter(nil, count: entries.count)
                        ForEach(Kind.allCases, id: \.self) { tag in
                            filter(tag, count: entries.count { $0.categories.contains(tag) })
                        }
                    }
                }.scrollIndicators(.hidden)
                if let add {
                    Menu {
                        ForEach(Kind.allCases, id: \.self) { tag in
                            Button(tag.rawValue, systemImage: tag.icon) { add(tag.prefix) }
                        }
                    } label: { Label("Add a highlight", systemImage: "plus.circle.fill").font(.headline) }
                }
                NavigationLink { LichenSearch(root: root, add: add) } label: {
                    Label("Browse Lichen wikis", systemImage: "book.pages")
                }
                DisclosureGroup {
                    TextField("https://tangled.org/owner/repo", text: $projectLink)
                        .keyboardType(.URL).autocorrectionDisabled().textInputAutocapitalization(.never)
                    if let url = URL(string: projectLink.trimmingCharacters(in: .whitespacesAndNewlines)), let project = TangledProject(url) {
                        NavigationLink("Preview project") { TangledProjectView(project: project, add: add) }
                    }
                } label: { Label("Look up a Tangled project", systemImage: "hammer") }
            } footer: {
                Text("Links and labeled replies from the visible discussion appear here. Solutions are suggestions from contributors. Adding an item opens a public reply for review.")
            }
            let results = filtered
            Section {
                if results.isEmpty {
                    ContentUnavailableView(entries.isEmpty ? "Start a collection" : "No matches", systemImage: "books.vertical",
                        description: Text(entries.isEmpty ? "Add a useful link, a solution or an update. You can also highlight an earlier reply from the discussion." : "Try another category or search."))
                }
                ForEach(results) { entry in row(entry) }
            } header: {
                HStack {
                    Text(kind?.title ?? "Contributions")
                    Spacer()
                    Button(oldest ? "Oldest first" : "Newest first", systemImage: "arrow.up.arrow.down") { oldest.toggle() }
                }
            }
        }
        .navigationTitle("Thread highlights").navigationBarTitleDisplayMode(.inline)
        .searchable(text: $query, prompt: "Search text, links or @handles")
        .navigationDestination(item: $opened) { link in
            if let project = TangledProject(link) { TangledProjectView(project: project, add: add) }
            else if let page = LichenPage(link) { LichenReader(page: page, root: root, add: add) }
        }
    }

    private func filter(_ value: Kind?, count: Int) -> some View {
        Button { kind = value } label: {
            Text("\(value?.title ?? "All") \(count)").font(.subheadline.weight(.medium))
                .padding(.horizontal, 12).frame(minHeight: 36)
                .background(kind == value ? Color.accentColor : Color.secondary.opacity(0.12), in: Capsule())
                .foregroundStyle(kind == value ? Color.white : Color.primary)
        }.buttonStyle(.plain).accessibilityAddTraits(kind == value ? .isSelected : [])
    }

    private func row(_ entry: ThreadContribution) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Label(entry.kind.rawValue, systemImage: entry.kind.icon).font(.subheadline.bold()).foregroundStyle(.tint)
                Spacer()
                if let date = entry.date { Text(date, style: .date).foregroundStyle(.secondary).font(.caption) }
            }
            Text(verbatim: "@" + entry.post.author.handle).font(.caption.weight(.medium))
            let spoiler = RichText.hasSpoilers(entry.text)
            if spoiler { Label("Open the original to reveal spoilers", systemImage: "eye.slash").foregroundStyle(.secondary) }
            else if !entry.text.isEmpty { Text(verbatim: entry.text).textSelection(.enabled) }
            if let source = entry.highlighted, !spoiler {
                Button { jump(source.uri) } label: {
                    VStack(alignment: .leading, spacing: 5) {
                        Label("Original by @" + source.author.handle, systemImage: "quote.opening").font(.caption.bold())
                        if !RichText.hasSpoilers(source.text) {
                            Text(verbatim: source.text).font(.subheadline).lineLimit(5).foregroundStyle(.primary)
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading)
                        .padding(10).background(.quaternary, in: RoundedRectangle(cornerRadius: 10))
                }
            }
            ForEach(spoiler ? [] : entry.links, id: \.self) { link in
                if let project = TangledProject(link) {
                    Button(project.owner + "/" + project.name, systemImage: "hammer") { opened = link }
                } else if let page = LichenPage(link) {
                    Button(page.slug ?? page.wiki, systemImage: "book.pages") { opened = link }
                } else {
                    Link(destination: link) { Label(link.absoluteString, systemImage: "link").lineLimit(2) }
                }
            }
            Button("Show in discussion", systemImage: "text.bubble") { jump(entry.id) }
                .buttonStyle(.borderless).font(.subheadline)
        }.buttonStyle(.borderless).padding(.vertical, 5)
    }
}

extension ForumWatch.WatchPreference {
    func includes(_ post: PostView, root: PostView) -> Bool {
        switch self {
        case .all, .weekly: return true
        case .author: return post.author.did == root.author.did
        case .important, .solutions:
            let entry = ThreadContribution.collect(root: root.uri, posts: [post]).first
            return self == .solutions ? entry?.categories.contains(.solution) == true :
                (post.author.did == root.author.did || entry != nil)
        }
    }
}
