import SwiftUI

/// A hold never also triggers a private bookmark write on release.
struct SaveGesture<Content: View>: View {
    let saved: Bool
    let tap: () -> Void
    let hold: () -> Void
    @ViewBuilder var content: () -> Content
    var body: some View {
        content()
            .contentShape(Rectangle())
            .gesture(LongPressGesture(minimumDuration: 0.38).exclusively(before: TapGesture())
                .onEnded { result in
                    switch result {
                    case .first(true): hold()
                    case .second: tap()
                    default: break
                    }
                })
            .accessibilityElement(children: .ignore)
            .accessibilityIdentifier("post-bookmark")
            .accessibilityLabel(saved ? "Remove bookmark" : "Bookmark privately")
            .accessibilityAddTraits(.isButton)
            .accessibilityAction { tap() }
            .accessibilityAction(named: "Save to board") { hold() }
            .accessibilityHint("Hold for boards, private notes and reminders")
    }
}

struct SaveToBoardButton: View {
    let post: PostView
    var compact = false
    @Environment(SessionStore.self) private var session
    @Environment(Router.self) private var router
    @State private var store = InteractionStore.shared
    @State private var showingSheet = false
    var body: some View {
        let saved = store.bookmarked(post)
        SaveGesture(saved: saved, tap: {
            guard session.isLoggedIn else { router.showingLogin = true; return }
            Task { await store.toggleBookmark(post, session: session) }
        }, hold: {
            guard session.isLoggedIn else { router.showingLogin = true; return }
            showingSheet = true
        }) {
            InlineActionLabel(system: saved ? "bookmark.fill" : "bookmark",
                              count: compact ? nil : store.bookmarkCount(post))
                .foregroundStyle(saved ? Color.accentColor : .secondary)
                .frame(minWidth: compact ? 36 : 44, minHeight: compact ? 36 : 44)
        }
        .sheet(isPresented: $showingSheet) {
            SaveToBoardSheet(post: post).presentationDetents([.medium, .large])
        }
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
    @State private var newPrivate = true
    @State private var creating = false
    @State private var suggested: String?

    private func suggest() async {
        await boards.loadIfNeeded(session: session)
        guard !Task.isCancelled else { return }
        let words = Set(post.text.lowercased().split { !$0.isLetter && !$0.isNumber }.filter { $0.count > 3 }.map(String.init))
        let records = ReadingLog.shared.records
        var best = 0
        for board in boards.boards where !board.items.contains(post.uri) {
            var score = 0
            for uri in board.items.prefix(24) {
                guard let entry = records["post" + uri] else { continue }
                if entry.title.hasSuffix("@" + post.author.handle) { score += 2 }
                score += entry.detail.lowercased().split { !$0.isLetter && !$0.isNumber }.prefix(60).count { words.contains(String($0)) }
            }
            if score > best { best = score; suggested = board.uri }
        }
    }

    private func remind(_ days: Int?) {
        let reminder = PostReminder(item: .entry(post), root: post.forumRoot,
            due: days.flatMap { Calendar.current.date(byAdding: .day, value: $0, to: Date()) })
        let did = session.activeDid
        Task { if did == Notebook.shared.owner { await Notebook.shared.schedule(reminder) } }
        dismiss()
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    NavigationLink { NoteEditor(id: post.uri, label: "@" + post.author.handle) } label: {
                        Label("Private note", systemImage: "note.text")
                    }
                    Menu("Remind me", systemImage: "clock") {
                        Button("Tomorrow") { remind(1) }
                        Button("Next week") { remind(7) }
                        Button("When the thread gets a reply") { remind(nil) }
                    }
                    NavigationLink { DownloadView(plan: .thread(post.forumRoot)) } label: {
                        Label("Save discussion offline", systemImage: "arrow.down.circle")
                    }
                }
                Section {
                    ForEach(boards.boards.sorted { $0.uri == suggested && $1.uri != suggested }) { board in
                        Button {
                            Task { await boards.toggle(post: post, in: board, session: session) }
                        } label: {
                            HStack {
                                Image(systemName: board.isPrivate ? "eye.slash" : "rectangle.stack")
                                    .foregroundStyle(.secondary)
                                VStack(alignment: .leading) {
                                    Text(board.title)
                                    if board.uri == suggested { Text("Suggested").font(.caption).foregroundStyle(Color.accentColor) }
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
                } footer: {
                    Text("Board names and post links are public records even when hidden from profiles. Tap the bookmark once for a private save.")
                }

                Section("New board") {
                    TextField("Board name", text: $newTitle)
                    Toggle("Hide from profile", isOn: $newPrivate)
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
            .task(id: session.activeDid) { await suggest() }
        }
    }
}
