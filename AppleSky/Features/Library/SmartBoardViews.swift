import SwiftUI

struct SmartBoardsView: View {
    @State private var notebook = Notebook.shared
    @State private var creating = false
    @Environment(Router.self) private var router

    var body: some View {
        List {
            Section {
                Button("New smart board", systemImage: "plus") { creating = true }
                ForEach(notebook.data.boards) { board in
                    Button { router.push(.library(.smart(board.id))) } label: {
                        LabeledContent(board.name, value: "\(board.items.count)")
                    }
                }.onDelete { notebook.data.boards.remove(atOffsets: $0) }
            } footer: {
                Text("Private on this device. Collects up to 500 matches per board as Home and Reels load. Open a board to search Bluesky for more.")
            }
        }.navigationTitle("Smart boards")
        .sheet(isPresented: $creating) { SmartBoardForm(board: SmartBoard()) }
    }
}

struct SmartBoardForm: View {
    @State var board: SmartBoard
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        NavigationStack {
            Form {
                TextField("Board name", text: $board.name)
                TextField("tutorial, Blender, #gamedev", text: $board.terms, axis: .vertical)
                Picker("Include", selection: $board.filter) {
                    ForEach(SmartBoard.Filter.allCases, id: \.self) { Text($0.rawValue) }
                }
                Text("Matches any comma-separated phrase in the post, handle or link. Editing a rule keeps previously collected posts. Searching for more sends the phrases to Bluesky.").font(.footnote)
            }.navigationTitle("Smart board")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        let notebook = Notebook.shared
                        if let index = notebook.data.boards.firstIndex(where: { $0.id == board.id }) {
                            board.items = notebook.data.boards[index].items
                            notebook.data.boards[index] = board
                        } else { notebook.data.boards.append(board) }
                        dismiss()
                    }.disabled(board.name.trimmingCharacters(in: .whitespaces).isEmpty || board.phrases.isEmpty)
                }
            }
        }
    }
}

struct SmartBoardDetail: View {
    let id: UUID
    @Environment(Router.self) private var router
    @Environment(SessionStore.self) private var session
    @Environment(AppSettings.self) private var settings
    @State private var notebook = Notebook.shared
    @State private var editing = false
    @State private var searching = false
    @State private var status = ""
    var body: some View {
        if let board = notebook.data.boards.first(where: { $0.id == id }) {
            List {
                Section {
                    Button("Save offline", systemImage: "arrow.down.circle") {
                        router.push(.library(.download(.board(board.name, board.items.map(\.target)))))
                    }.disabled(board.items.isEmpty)
                    Button("Find more matches", systemImage: "magnifyingglass") { Task { await find(board) } }.disabled(searching)
                    if searching { ProgressView() }
                    if !status.isEmpty { Text(status) }
                } footer: { Text(board.terms + " · " + board.filter.rawValue) }
                ForEach(board.items) { VisitRow(item: $0) }
            }.navigationTitle(board.name)
            .toolbar { Button("Edit") { editing = true } }
            .sheet(isPresented: $editing) { SmartBoardForm(board: board) }
        }
    }
    private func find(_ board: SmartBoard) async {
        let did = session.activeDid
        searching = true
        defer { searching = false }
        status = ""
        for phrase in board.phrases {
            guard did == session.activeDid, !Task.isCancelled else { return }
            do {
                let posts = try await DiscoverySearch.posts(phrase, session: session, settings: settings)
                notebook.collect(posts, for: did)
            } catch { status = "Some searches failed. Try again."; break }
        }
        if status.isEmpty { status = "Finished checking latest matches." }
    }
}
