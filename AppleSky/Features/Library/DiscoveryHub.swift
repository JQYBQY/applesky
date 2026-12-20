import SwiftUI

struct DiscoveryHub: View {
    @Environment(Router.self) private var router
    @Environment(SessionStore.self) private var session
    @Environment(AppSettings.self) private var settings
    @State private var library = DiscoveryLibrary.shared
    @State private var selected: String?
    @State private var results: [PostView] = []
    @State private var failed = false
    @State private var busy = false

    private var interests: [String] { Interest.unique(library.prefs.interests.flatMap(\.queries)) }

    var body: some View {
        let q = selected.flatMap { interests.contains($0) ? $0 : nil } ?? interests.first
        Section {
            Button("Catch Up", systemImage: "clock.badge.checkmark") { router.push(.library(.catchUp)) }
            Button("Follow an idea", systemImage: "sparkles") { router.followIdea() }
            Button("Tune Home", systemImage: "slider.horizontal.3") { router.push(.library(.interests)) }
            Button("Explore communities", systemImage: "person.3") { router.openForum(.all, communities: true) }
        }
        if !library.prefs.saved.isEmpty {
            Section("Saved searches") {
                ForEach(library.prefs.saved, id: \.self) { term in
                    Button(term) { router.push(.search(query: term)) }
                }.onDelete { library.prefs.saved.remove(atOffsets: $0) }
            }
        }
        if let q {
            Section {
                Picker("Trending in", selection: Binding(get: { q }, set: { selected = $0 })) {
                    ForEach(interests, id: \.self) { Text($0) }
                }
                if busy { ProgressView() }
                else if failed { Text("Couldn’t load suggestions. Open the search to retry.") }
                ForEach(results.prefix(3)) { post in VisitRow(item: .entry(post)) }
                Button("All results for “\(q)”") { router.push(.search(query: q)) }
            }.task(id: [q, session.activeDid, settings.nsfw.rawValue]) {
                results = []; busy = true; failed = false
                do { results = try await DiscoverySearch.posts(q, session: session, settings: settings, sort: "top") }
                catch { if !Task.isCancelled { failed = true } }
                if !Task.isCancelled { busy = false }
            }
            recommendations
        }
    }

    @ViewBuilder private var recommendations: some View {
        var seen = Set<String>()
        let creators = results.map(\.author).filter {
            $0.did != session.activeDid && $0.viewer?.following == nil && seen.insert($0.did).inserted
        }
        let projects = results.filter { !ProjectLinks.inPost($0).isEmpty }
        if !creators.isEmpty {
            Section("Creators to discover") {
                ScrollView(.horizontal) {
                    HStack(spacing: 16) {
                        ForEach(creators.prefix(8)) { person in
                            Button { router.push(.profile(actor: person.did)) } label: {
                                VStack {
                                    AvatarView(url: person.avatar, size: 48)
                                    Text(person.name).font(.caption).lineLimit(1).frame(width: 86)
                                }
                            }.buttonStyle(.plain)
                        }
                    }
                }.scrollIndicators(.hidden)
            }
        }
        if !projects.isEmpty {
            Section("Projects in your interests") {
                ForEach(projects.prefix(3)) { post in VisitRow(item: .entry(post)) }
            }
        }
    }
}

enum ProjectLinks {
    static func inPost(_ post: PostView) -> [URL] {
        PostLinks.urls(in: post).filter {
            ThreadSource.path($0, hosts: ["github.com", "gitlab.com", "codeberg.org", "tangled.org", "tangled.sh"]).map { $0.count >= 2 } == true
        }
    }
}
