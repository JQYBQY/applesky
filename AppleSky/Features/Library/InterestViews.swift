import SwiftUI

struct InterestEditor: View {
    @Environment(SessionStore.self) private var session
    @Environment(AppSettings.self) private var settings
    @Environment(\.dismiss) private var dismiss
    @State private var idea: Interest
    @State private var repository: String
    @State private var people: String
    @State private var terms: String
    @State private var sample: [PostView] = []
    @State private var status = ""
    @State private var communities: [ForumSpace] = []
    @Environment(Router.self) private var router
    @State private var loading = false
    @State private var previewTask: Task<Void, Never>?
    private let editing: Bool

    init(_ idea: Interest) {
        editing = DiscoveryLibrary.shared.prefs.interests.contains { $0.id == idea.id }
        _repository = State(initialValue: idea.repository ?? "")
        _people = State(initialValue: idea.contributors.joined(separator: ", "))
        _idea = State(initialValue: idea)
        _terms = State(initialValue: idea.queries.joined(separator: ", "))
    }
    private var searches: [String] { Interest.unique(terms.components(separatedBy: ",")) }
    var body: some View {
        Form {
            Section("What do you want to keep up with?") {
                TextField("Game recompilations and GTA ports", text: $idea.name, axis: .vertical)
                    .lineLimit(1...4).submitLabel(.done)
                Button("Suggest searches", systemImage: "sparkles") {
                    terms = Interest.suggestions(idea.name).joined(separator: ", ")
                }.disabled(idea.name.isEmpty)
            }
            Section {
                if searches.isEmpty && !editing && !idea.name.isEmpty {
                    Text("Suggested searches · " + Interest.suggestions(idea.name).joined(separator: ", "))
                        .font(.footnote).foregroundStyle(.secondary)
                }
                TextField("GTA recomp, GTA native port", text: $terms, axis: .vertical)
                    .autocorrectionDisabled().textInputAutocapitalization(.never)
                Picker("Show in Home", selection: $idea.frequency) {
                    Text("Off").tag(0)
                    Text("Occasionally").tag(1)
                    Text("Often").tag(2)
                    Text("Frequently").tag(3)
                }
            } footer: {
                Text("Separate searches with commas. Only the search terms are sent to Bluesky when previewing or finding matches.")
            }
            Section {
                Toggle("Track as a project", isOn: $idea.project)
                if idea.project {
                    TextField("https://github.com/owner/repo", text: $repository)
                        .textInputAutocapitalization(.never).autocorrectionDisabled().keyboardType(.URL)
                    if !repository.isEmpty && normalizedRepository == nil { Text("Enter a public HTTPS repository URL.").foregroundStyle(.red) }
                    TextField("Contributor handles, comma separated", text: $people)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                    ForEach(idea.threads, id: \.self) { root in
                        Button("Remove thread \(root.split(separator: "/").last ?? "")", role: .destructive) {
                            idea.threads.removeAll { $0 == root }
                        }
                    }
                }
            } footer: {
                if idea.project { Text("Catch Up checks recent posts by these contributors, GitHub releases, Tangled issues and pull requests, or Bluesky mentions for other repository links.") }
            }
            Section {
                Button("Find posts and projects", systemImage: "magnifyingglass") {
                    if searches.isEmpty { terms = Interest.suggestions(idea.name).joined(separator: ", ") }
                    previewTask?.cancel()
                    let queries = searches
                    previewTask = Task {
                        loading = true
                        sample = []
                        status = ""
                        var seen = Set<String>()
                        for q in queries.prefix(4) {
                            do {
                                for sort in ["latest", "top"] {
                                    let found = try await DiscoverySearch.posts(q, session: session, settings: settings, sort: sort)
                                    try Task.checkCancellation()
                                    for post in found.filter({ !seen.contains($0.uri) }).prefix(3) where seen.insert(post.uri).inserted {
                                        sample.append(post)
                                    }
                                }
                            } catch { if !Task.isCancelled { status = "Some searches failed. Try again." } }
                            if Task.isCancelled { return }
                        }
                        if sample.isEmpty && status.isEmpty { status = "No matches yet. Try a shorter phrase." }
                        loading = false
                    }
                }.disabled((searches.isEmpty && idea.name.isEmpty) || loading)
                if loading { ProgressView() }
                if !status.isEmpty { Text(status).foregroundStyle(.secondary) }
                ForEach(sample) { VisitRow(item: .entry($0)) }
            }
            if !sample.isEmpty {
                let picks = sample.filter { !ContentLabels.isNsfw($0) }
                Section("Include in this project") {
                    let handles = Interest.unique(picks.map(\.author.handle))
                    ForEach(handles.prefix(5), id: \.self) { handle in
                        Button("Posts by @\(handle)", systemImage: "person.badge.plus") {
                            idea.project = true
                            people = Interest.unique(people.components(separatedBy: ",") + [handle]).joined(separator: ", ")
                        }.disabled(people.components(separatedBy: ", ").contains(handle))
                    }
                    let links = Interest.unique(picks.flatMap { ProjectLinks.inPost($0).map(\.absoluteString) })
                    ForEach(links.prefix(4), id: \.self) { url in
                        Button(url, systemImage: "hammer") { idea.project = true; repository = url }
                            .disabled(url == repository)
                    }
                    ForEach(picks.filter { ($0.replyCount ?? 0) > 0 }.prefix(4)) { post in
                        Button("Discussion · " + post.forumSubject, systemImage: "bubble.left.and.bubble.right") {
                            idea.project = true
                            idea.threads.append(post.forumRoot)
                        }.disabled(idea.threads.contains(post.forumRoot)).lineLimit(2)
                    }
                }
            }
            if let term = searches.first {
                Section {
                    Button("Find related communities", systemImage: "person.3") {
                        Task {
                            do {
                                let found = try await ForumDirectory.load(.coves, query: term)
                                if searches.first == term {
                                    communities = Array(found.prefix(6))
                                    if found.isEmpty { status = "No community matches yet." }
                                }
                            } catch { status = "Community search unavailable." }
                        }
                    }
                    ForEach(communities) { space in
                        Button(space.title) { router.openBrowser(url: space.url, post: nil) }
                    }
                } footer: { Text("This sends the first search term to the public Coves directory.") }
            }
        }
        .navigationTitle(editing ? "Edit interest" : "Follow anything")
        .navigationBarTitleDisplayMode(.inline)
        .onChange(of: terms) { old, _ in
            if !old.isEmpty { previewTask?.cancel(); sample = []; status = ""; loading = false }
            communities = []
        }
        .onDisappear { previewTask?.cancel(); loading = false }
        .toolbar {
            Button(editing ? "Save" : "Follow") {
                idea.repository = idea.project ? normalizedRepository : nil
                idea.contributors = idea.project ? Interest.unique(people.replacingOccurrences(of: "@", with: "").components(separatedBy: ",")) : []
                if !idea.project { idea.threads = [] }
                idea.queries = effectiveQueries
                if idea.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { idea.name = searches.first ?? idea.repository ?? "Project" }
                DiscoveryLibrary.shared.save(idea)
                dismiss()
            }.disabled((effectiveQueries.isEmpty && (!idea.project || normalizedRepository == nil)) ||
                        (idea.project && !repository.isEmpty && normalizedRepository == nil))
        }
    }

    private var effectiveQueries: [String] {
        searches.isEmpty && !editing && normalizedRepository == nil ? Interest.suggestions(idea.name) : searches
    }

    private var normalizedRepository: String? {
        guard let url = URL(string: repository), let host = url.host,
              let parts = ThreadSource.path(url, hosts: ["github.com", "tangled.org", "tangled.sh", "gitlab.com", "codeberg.org"]), parts.count >= 2 else { return nil }
        if host.hasPrefix("tangled") { return TangledProject(url)?.url.absoluteString }
        return "https://" + host + "/" + parts.prefix(2).joined(separator: "/")
    }
}

struct InterestList: View {
    @State private var library = DiscoveryLibrary.shared
    @Environment(Router.self) private var router
    @State private var excluded = ""
    var body: some View {
        @Bindable var library = library
        List {
            Section {
                Button("Follow anything", systemImage: "plus.circle") { router.followIdea() }
                Toggle("Mix discoveries into Home", isOn: $library.prefs.mixIn)
                    .onChange(of: library.prefs.mixIn) { library.revision += 1 }
                Toggle("Group repeated links and media", isOn: Binding(
                    get: { library.prefs.collapseCopies == true }, set: { library.prefs.collapseCopies = $0 }))
                Picker("Discovery frequency", selection: $library.prefs.strength) {
                    Text("Light").tag(1)
                    Text("Balanced").tag(2)
                    Text("High").tag(3)
                }.onChange(of: library.prefs.strength) { library.revision += 1 }
            } footer: { Text("Changes apply to AppleSky’s Home mix for this account. Your original feeds stay intact.") }
            Section("Interests") {
                ForEach(library.prefs.interests) { idea in
                    HStack {
                        Button { router.push(.library(.edit(idea))) } label: {
                        VStack(alignment: .leading) {
                            Text(idea.name)
                            Text(idea.queries.joined(separator: " · ")).font(.caption).foregroundStyle(.secondary)
                        }
                        }
                        Spacer()
                        Button("Timeline", systemImage: "clock") { router.push(.library(.timeline(idea.id))) }
                            .font(.caption)
                    }.buttonStyle(.borderless)
                }.onDelete { library.prefs.interests.remove(atOffsets: $0); library.revision += 1 }
            }
            Section("Hide from Home") {
                TextField("Word or phrase", text: $excluded)
                Button("Exclude phrase") {
                    let text = excluded.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !text.isEmpty && !library.prefs.excluded.contains(where: { $0.lowercased() == text.lowercased() }) {
                        library.prefs.excluded.append(text)
                        library.revision += 1
                    }
                    excluded = ""
                }.disabled(excluded.isEmpty)
                ForEach(library.prefs.excluded, id: \.self) { Text($0) }
                    .onDelete { library.prefs.excluded.remove(atOffsets: $0); library.revision += 1 }
            }
        }.navigationTitle("Tune Home")
    }
}

extension Router {
    func followIdea(_ seed: String = "", literal: Bool = false) {
        push(.library(.edit(Interest(name: seed, queries: seed.isEmpty ? [] : literal ? [seed] : Interest.suggestions(seed)))))
    }
}

struct FollowSearchButton: View {
    let query: String
    @Environment(Router.self) private var router
    private let library = DiscoveryLibrary.shared

    var body: some View {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let followed = library.prefs.interests.first { $0.queries.contains(q) }
        Button {
            if let followed { router.push(.library(.edit(followed))) }
            else { router.followIdea(q, literal: true) }
        } label: {
            Label(followed == nil ? "Follow this search" : "Edit interest", systemImage: "plus")
        }
        .disabled(q.isEmpty)
    }
}

struct SearchActions: View {
    let query: String
    @State private var library = DiscoveryLibrary.shared
    var body: some View {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let saved = library.prefs.saved.contains(q)
        HStack {
            Button(saved ? "Saved" : "Save search", systemImage: saved ? "bookmark.fill" : "bookmark") { library.toggleSearch(q) }
            Spacer()
            FollowSearchButton(query: q)
                .symbolVariant(.circle)
        }.font(.subheadline).padding(.horizontal).frame(minHeight: 40).disabled(q.isEmpty)
    }
}
