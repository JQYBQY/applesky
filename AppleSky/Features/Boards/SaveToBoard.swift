import SwiftUI

/// Bookmark button on cards/detail: tap = save sheet, long-press = quick-save to the
/// active board (artsky's active-collection quick save).
struct SaveToBoardButton: View {
    let post: PostView
    var compact = false

    @Environment(SessionStore.self) private var session
    @Environment(AppSettings.self) private var settings
    @Environment(Router.self) private var router
    @State private var boards = BoardsStore.shared
    @State private var showingSheet = false
    @State private var quickSaved = false

    private var bookmarkCount: Int? { compact ? nil : post.bookmarkCount }
    private var isSaved: Bool { boards.membership.contains(post.uri) }

    var body: some View {
        Button {
            guard session.isLoggedIn else { router.showingLogin = true; return }
            showingSheet = true
        } label: {
            InlineActionLabel(system: isSaved ? "bookmark.fill" : "bookmark",
                              count: bookmarkCount, side: compact ? 12 : 17)
                .foregroundStyle(isSaved ? Color.accentColor : .secondary)
                .symbolEffect(.bounce, value: quickSaved)
                .frame(minWidth: compact ? 24 : 44, minHeight: compact ? 32 : 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .simultaneousGesture(LongPressGesture().onEnded { _ in
            guard session.isLoggedIn else { return }
            Task {
                await boards.loadIfNeeded(session: session)
                let target = settings.activeBoardUri.flatMap { boards.board(uri: $0) } ?? boards.boards.first
                guard let target else { showingSheet = true; return }
                await boards.toggle(post: post, in: target, session: session)
                quickSaved.toggle()
            }
        })
        .sheet(isPresented: $showingSheet) {
            SaveToBoardSheet(post: post)
                .presentationDetents([.medium, .large])
        }
        .task {
            if session.isLoggedIn { await boards.loadIfNeeded(session: session) }
        }
        .accessibilityLabel(isSaved ? "Saved to board" : "Save to board")
        .accessibilityValue(bookmarkCount.map { String($0) } ?? "")
    }
}

/// Board picker with membership checkmarks + inline "new board" (artsky CollectionSaveMenu).
struct SaveToBoardSheet: View {
    let post: PostView

    @Environment(SessionStore.self) private var session
    @Environment(AppSettings.self) private var settings
    @Environment(\.dismiss) private var dismiss
    @State private var boards = BoardsStore.shared
    @State private var newTitle = ""
    @State private var newPrivate = false
    @State private var creating = false

    var body: some View {
        NavigationStack {
            List {
                Section {
                    ForEach(boards.boards) { board in
                        Button {
                            Task { await boards.toggle(post: post, in: board, session: session) }
                        } label: {
                            HStack {
                                Image(systemName: board.isPrivate ? "lock" : "rectangle.stack")
                                    .foregroundStyle(.secondary)
                                VStack(alignment: .leading) {
                                    Text(board.title)
                                    Text("\(board.items.count) posts")
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                                if board.items.contains(post.uri) {
                                    Image(systemName: "checkmark.circle.fill")
                                        .foregroundStyle(Color.accentColor)
                                }
                                if settings.activeBoardUri == board.uri {
                                    Text("Active").font(.caption2).foregroundStyle(.secondary)
                                }
                            }
                        }
                        .swipeActions {
                            Button("Set active") { settings.activeBoardUri = board.uri }
                        }
                    }
                } header: {
                    Text(boards.boards.isEmpty ? "No boards yet" : "Save to board")
                }

                Section("New board") {
                    TextField("Board name", text: $newTitle)
                    Toggle("Private", isOn: $newPrivate)
                    Button(creating ? "Creating…" : "Create and save") {
                        Task {
                            creating = true
                            defer { creating = false }
                            if let board = try? await boards.create(title: newTitle, isPrivate: newPrivate, session: session) {
                                await boards.toggle(post: post, in: board, session: session)
                                settings.activeBoardUri = board.uri
                                newTitle = ""
                            }
                        }
                    }
                    .disabled(newTitle.trimmingCharacters(in: .whitespaces).isEmpty || creating)
                }
            }
            .navigationTitle("Save")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
            .task { await boards.loadIfNeeded(session: session) }
        }
    }
}
