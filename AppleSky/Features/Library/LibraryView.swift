import SwiftUI

enum LibraryRoute: Hashable {
    case boards, smart(UUID), notes, note(String, String), reminders
    case offline, download(DownloadPlan), presets
    case catchUp
    case home, history, drafts, interests, edit(Interest)
}

struct LibraryView: View {
    let page: LibraryRoute
    @Environment(Router.self) private var router

    var body: some View {
        switch page {
        case .boards: SmartBoardsView()
        case .smart(let id): SmartBoardDetail(id: id)
        case .notes: NotesList()
        case .note(let id, let label): NoteEditor(id: id, label: label)
        case .reminders: RemindersList()
        case .offline: OfflineLibrary()
        case .download(let plan): DownloadView(plan: plan)
        case .presets: PresetsView()
        case .catchUp: CatchUpView()
        case .interests: InterestList()
        case .edit(let idea): InterestEditor(idea)
        case .home:
            List {
                Section("On this iPhone") {
                    Button("Recently viewed", systemImage: "clock.arrow.circlepath") { router.push(.library(.history)) }
                    Button("Private notes", systemImage: "note.text") { router.push(.library(.notes)) }
                    Button("Reminders", systemImage: "clock.badge") { router.push(.library(.reminders)) }
                    Button("Smart boards", systemImage: "square.stack.3d.up") { router.push(.library(.boards)) }
                    Button("Downloads", systemImage: "arrow.down.circle") { router.push(.library(.offline)) }
                    Button("Feed presets", systemImage: "slider.horizontal.3") { router.push(.library(.presets)) }
                    Button("Drafts", systemImage: "doc.text") { router.push(.library(.drafts)) }
                }
                Section("Collections") {
                    Button("Catch Up", systemImage: "clock.badge.checkmark") { router.push(.library(.catchUp)) }
                    Button("Interests and projects", systemImage: "sparkles") { router.push(.library(.interests)) }
                    Button("Saved posts", systemImage: "bookmark") { router.push(.bookmarks) }
                    Button("Pins", systemImage: "rectangle.stack") { router.push(.boards) }
                    Button("Watching", systemImage: WatchButton.symbol(watched: true)) { router.openForum(.watched) }
                }
            }.navigationTitle("Private library")
        case .drafts:
            List {
                ForEach(DraftStore.shared.drafts) { draft in
                    Button { router.composeRequest = ComposeRequest(draft: draft) } label: {
                        VStack(alignment: .leading) {
                            Text(draft.preview).lineLimit(3)
                            Text(draft.savedAt, style: .relative).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
            }.navigationTitle("Drafts")
            .overlay { if DraftStore.shared.drafts.isEmpty { ContentUnavailableView("No drafts", systemImage: "doc") } }
        case .history: HistoryView()
        }
    }
}

struct VisitRow: View {
    let item: Visit
    @Environment(Router.self) private var router
    var body: some View {
        Button {
            switch item.kind {
            case .post, .video: router.push(.post(uri: item.target))
            case .profile: router.push(.profile(actor: item.target))
            case .link:
                if let url = URL(string: item.target) { router.openBrowser(url: url, post: nil) }
            }
        } label: {
            Label {
                VStack(alignment: .leading, spacing: 4) {
                    Text(item.title).font(.subheadline.bold()).lineLimit(1)
                    if !item.detail.isEmpty { Text(item.detail).lineLimit(2).font(.subheadline) }
                    HStack {
                        if let seconds = item.seconds {
                            Text("Resume at \(seconds / 60):\(String(format: "%02d", seconds % 60))").foregroundStyle(.tint)
                        }
                        Text(item.date, style: .relative)
                    }.font(.caption).foregroundStyle(.secondary)
                }
            } icon: { Image(systemName: item.symbol).foregroundStyle(.tint) }
        }.buttonStyle(.plain)
    }
}

private struct HistoryView: View {
    @State private var log = ReadingLog.shared
    @State private var query = ""
    @State private var category = "All"
    @State private var clearing = false
    private let options = ["All", "Continue watching", "Posts", "Videos", "Profiles", "Links"]

    var body: some View {
        @Bindable var log = log
        let kind = Visit.Kind(rawValue: String(category.dropLast()).lowercased())
        let recent = log.recent
        let rows = category == "All" && query.isEmpty ? recent : recent.filter { item in
            if category == "Continue watching" && item.seconds == nil { return false }
            if let kind, item.kind != kind { return false }
            return query.isEmpty || (item.title + " " + item.detail).localizedCaseInsensitiveContains(query)
        }
        List {
            Picker("Show", selection: $category) {
                ForEach(options, id: \.self) { Text($0) }
            }
            if log.paused { Text("History is paused").foregroundStyle(.secondary) }
            if rows.isEmpty { ContentUnavailableView("Nothing here yet", systemImage: "clock") }
            ForEach(rows) { VisitRow(item: $0) }
        }
        .navigationTitle("Recently viewed")
        .searchable(text: $query, prompt: "Search history")
        .toolbar {
            ScrollingMenu {
                Toggle("Pause history", isOn: $log.paused)
                Button("Clear history", role: .destructive) { clearing = true }
            } label: {
                Image(systemName: "ellipsis.circle")
            }
            .accessibilityLabel("History settings")
        }
        .confirmationDialog("Clear history and playback positions for this account?", isPresented: $clearing, titleVisibility: .visible) {
            Button("Clear history", role: .destructive) { log.clear() }
        } message: { Text("Your saved posts and Hide read posts setting will stay the same.") }
    }
}
