import SwiftUI

enum LibraryRoute: Hashable {
    case boards, smart(UUID), notes, note(String, String), reminders
    case offline, download(DownloadPlan), presets
    case catchUp, timeline(UUID), portfolio(String), visual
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
        case .portfolio(let actor): CreatorPortfolio(actor: actor)
        case .visual: VisualSearch()
        case .offline: OfflineLibrary()
        case .download(let plan): DownloadView(plan: plan)
        case .presets: PresetsView()
        case .catchUp: CatchUpView()
        case .timeline(let id): CatchUpView(project: id)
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
                            Text(relativeTime(draft.savedAt)).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
            }.navigationTitle("Drafts")
            .overlay { if DraftStore.shared.drafts.isEmpty { ContentUnavailableView("No drafts", systemImage: "doc") } }
        case .history: HistoryView().id(ReadingLog.shared.owner)
        }
    }
}

struct VisitRow: View {
    let item: Visit
    var expanded = false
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
                    Text(item.title).font(.subheadline.bold()).lineLimit(expanded ? nil : 1)
                    if !item.detail.isEmpty { Text(item.detail).lineLimit(expanded ? nil : 2).font(.subheadline) }
                    HStack {
                        if let seconds = item.seconds {
                            Text("Resume at \(seconds / 60):\(String(format: "%02d", seconds % 60))").foregroundStyle(.tint)
                        }
                        Text(relativeTime(item.date))
                    }.font(.caption).foregroundStyle(.secondary)
                }
            } icon: { Image(systemName: item.symbol).foregroundStyle(.tint) }
        }.buttonStyle(.plain)
    }
}

private struct HistoryView: View {
    @State private var query = ""
    @State private var clearing = false

    var body: some View {
        @Bindable var log = ReadingLog.shared
        HistoryResults(query: query)
            .navigationTitle("Recently viewed")
            .navigationBarTitleDisplayMode(.inline)
            .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: "Search history")
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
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
                Button("Clear history", role: .destructive) { query = ""; log.clear() }
            } message: { Text("Your saved posts and Hide read posts setting will stay the same.") }
    }
}

/// Shared by the private library and the inline History filter in Search.
struct HistoryResults: View {
    let query: String
    @State private var category = HistorySearch.Filter.all
    @State private var completed: (request: HistorySearch, rows: [Visit])?

    var body: some View {
        let log = ReadingLog.shared
        let request = HistorySearch(query: query.trimmingCharacters(in: .whitespacesAndNewlines),
                                    filter: category, recent: log.recent)
        let searching = !request.query.isEmpty
        // Keep the last matches on screen while typing, but never show rows
        // from a different filter or a history that has changed or been cleared.
        let canReuse = completed?.request.filter == category && completed?.request.recent == request.recent
        let rows = !searching && category == .all ? request.recent : (canReuse ? completed?.rows : nil)
        List {
            Picker("Show", selection: $category) {
                ForEach(HistorySearch.Filter.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }
            if log.paused { Text("History is paused").foregroundStyle(.secondary) }
            if let rows {
                if rows.isEmpty && (completed?.request == request || (!searching && category == .all)) {
                    if searching {
                        ContentUnavailableView.search(text: request.query)
                    } else {
                        ContentUnavailableView("Nothing here yet", systemImage: "clock")
                    }
                }
                ForEach(rows) { VisitRow(item: $0, expanded: searching) }
            } else {
                ProgressView().frame(maxWidth: .infinity)
            }
        }
        .scrollDismissesKeyboard(.interactively)
        .task(id: request) {
            guard searching || category != .all else {
                completed = nil
                return
            }
            guard let result = try? await request.results(), !Task.isCancelled else { return }
            completed = (request, result)
        }
    }
}
