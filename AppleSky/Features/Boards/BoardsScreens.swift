import SwiftUI

/// The image may overflow internally for aspect-fill, but never sizes its grid column.
struct BoardCoverFrame<Cover: View>: View {
    @ViewBuilder let cover: () -> Cover
    var body: some View {
        Rectangle().fill(.quaternary)
            .frame(height: 120)
            .overlay { cover() }
            .clipShape(RoundedRectangle(cornerRadius: 12))
    }
}

/// Boards index — my boards (actor == nil) or another user's public boards.
struct BoardsScreen: View {
    let actor: String?   // handle or did; nil = mine
    var embedded = false
    var isActive = true
    var newBoard: Binding<Bool>? = nil

    @Environment(SessionStore.self) private var session
    @Environment(AppSettings.self) private var settings
    @Environment(Router.self) private var router
    @State private var boards = BoardsStore.shared
    @State private var otherBoards: [Artboard] = []
    @State private var loadingOther = false
    @State private var error: String?
    @State private var covers: [String: URL] = [:]   // board uri → cover thumb
    @State private var showingNew = false
    @State private var newTitle = ""

    private var creationPresented: Binding<Bool> { newBoard ?? $showingNew }
    private var isMine: Bool { actor == nil }
    private var shownBoards: [Artboard] { isMine ? boards.boards : otherBoards }

    var body: some View {
        Group {
            if embedded {
                VStack(spacing: 0) {
                    HStack(spacing: 4) {
                        if session.isLoggedIn {
                            Button("Smart boards", systemImage: "square.stack.3d.up") { router.push(.library(.boards)) }
                                .labelStyle(.iconOnly).frame(width: 44, height: 44)
                            Spacer(minLength: 0)
                            Button { creationPresented.wrappedValue = true } label: {
                                Image(systemName: "plus").frame(width: 44, height: 44)
                            }.accessibilityLabel("New board")
                        } else {
                            Spacer(minLength: 0)
                        }
                    }
                    .frame(minHeight: 44)
                    .padding(.horizontal, 14).padding(.bottom, 8)
                    .homeSideControls()
                    boardContent.frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            } else {
                standalone
            }
        }
        .alert("New board", isPresented: creationPresented) {
            TextField("Board name", text: $newTitle)
            Button("Create hidden board") { create(hidden: true) }
            Button("Create public board") { create(hidden: false) }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Hidden boards stay off your profile. Board names and post links are public records. Use bookmarks for private saves.")
        }
        .task(id: "\(session.generation)-\(isActive)") {
            guard isActive, !isMine || session.isLoggedIn else { return }
            await load()
        }
    }

    private func create(hidden: Bool) {
        let title = newTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty else { return }
        Task {
            do {
                _ = try await boards.create(title: title, isPrivate: hidden, session: session)
                newTitle = ""
            } catch { Notebook.shared.message = "Couldn’t create board. Try again." }
        }
    }

    private var boardContent: some View {
        VStack(spacing: 0) {
            if isMine && session.isLoggedIn {
                Button { router.push(.bookmarks) } label: {
                    Label("Recently saved", systemImage: "bookmark.fill")
                        .font(.subheadline.bold()).frame(maxWidth: .infinity, alignment: .leading).padding()
                }
            }
            if isMine && !session.isLoggedIn {
                SignInPrompt(feature: "Artboards")
            } else if shownBoards.isEmpty && (boards.isLoading || loadingOther) {
                ProgressView()
            } else if let error, shownBoards.isEmpty {
                ErrorRetryView(message: error) { await load() }
            } else if shownBoards.isEmpty {
                ContentUnavailableView("No boards yet", systemImage: "rectangle.stack",
                                       description: Text(isMine ? "Save a post from the feed to create your first board." : "This user has no public boards."))
                    .scrollablePlaceholder()
            } else {
                grid
            }
        }
    }

    private var standalone: some View {
        boardContent
        .navigationTitle(isMine ? "Pins" : "Boards")
        .toolbar {
            if isMine && session.isLoggedIn {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("New board", systemImage: "plus") { showingNew = true }
                }
            }
            if isMine {
                ToolbarItem(placement: .topBarTrailing) { AccountToolbarButton() }
            }
        }
    }

    private var grid: some View {
        ScrollView {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 160), spacing: 12)], spacing: 12) {
                ForEach(shownBoards) { board in
                    Button {
                        router.push(.board(did: board.did, rkey: board.rkey))
                    } label: {
                        VStack(alignment: .leading, spacing: 6) {
                            BoardCoverFrame {
                                if let cover = covers[board.uri] {
                                    CachedImage(url: cover, targetWidth: 200)
                                        .modifier(PhotoPinchSource(url: cover))
                                } else {
                                    Image(systemName: "rectangle.stack").font(.title2).foregroundStyle(.secondary)
                                }
                            }
                            HStack(spacing: 4) {
                                if board.isPrivate { Image(systemName: "eye.slash").font(.caption2) }
                                Text(board.title).font(.subheadline.weight(.medium)).lineLimit(1)
                            }
                            Text("\(board.items.count) posts")
                                .font(.caption2).foregroundStyle(.secondary)
                        }
                        .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
                    }
                    .buttonStyle(.plain)
                    .contextMenu { if isMine { boardMenu(board) } }
                }
            }
            .padding(12)
        }
        .refreshable { await load(force: true) }
    }

    @ViewBuilder
    private func boardMenu(_ board: Artboard) -> some View {
        Button(settings.activeBoardUri == board.uri ? "Active board ✓" : "Set as active board") {
            settings.activeBoardUri = board.uri
        }
        Button(board.isPrivate ? "Show on profile" : "Hide from profile", systemImage: board.isPrivate ? "eye" : "eye.slash") {
            Task { await boards.setPrivacy(board, isPrivate: !board.isPrivate, session: session) }
        }
        Button(role: .destructive) {
            Task { await boards.delete(board, session: session) }
        } label: {
            Label("Delete board", systemImage: "trash")
        }
    }

    private func load(force: Bool = false) async {
        if isMine {
            if force { await boards.load(session: session) } else { await boards.loadIfNeeded(session: session) }
            error = boards.error
        } else if let actor {
            loadingOther = true
            defer { loadingOther = false }
            do {
                let did = actor.hasPrefix("did:") ? actor : try await BskyAPI.resolveHandle(session.transport, handle: actor)
                otherBoards = try await ArtboardAPI.list(forDid: did, viewerDid: session.activeDid)
                error = nil
            } catch {
                self.error = friendlyError(error)
            }
        }
        guard !Task.isCancelled else { return }
        await loadCovers()
    }

    /// First saved post's thumbnail as the board cover.
    private func loadCovers() async {
        let request = BoardCoverRequest(shownBoards, excluding: covers)
        let loaded = await request.load(session.transport)
        guard !loaded.isEmpty else { return }
        covers.merge(loaded) { current, _ in current }
    }
}

/// One board: masonry of its saved posts (artsky CollectionPage).
struct BoardDetailScreen: View {
    let did: String
    let rkey: String

    @Environment(SessionStore.self) private var session
    @Environment(AppSettings.self) private var settings
    @Environment(Router.self) private var router
    @State private var boards = BoardsStore.shared
    @State private var board: Artboard?
    @State private var posts: [FeedViewPost] = []
    @State private var loadedCount = 0
    @State private var boardQuery = ""
    @State private var loading = false
    @State private var error: String?
    @State private var renaming = false
    @State private var renameText = ""

    private var isMine: Bool { did == session.activeDid }

    var body: some View {
        Group {
            if let error, posts.isEmpty {
                ErrorRetryView(message: error) { await load() }
            } else if board == nil {
                ProgressView()
            } else if posts.isEmpty && !loading {
                ContentUnavailableView("Empty board", systemImage: "rectangle.stack",
                                       description: Text("Save posts from the feed to see them here."))
                    .scrollablePlaceholder()
            } else {
                let results = boardQuery.isEmpty ? posts : posts.filter { CollectionScope.matches($0.post, boardQuery) }
                if results.isEmpty {
                    ContentUnavailableView.search(text: boardQuery)
                    if loading { ProgressView() }
                    else if loadedCount < (board?.items.count ?? 0) {
                        Button("Search more posts") { Task { await loadMorePosts() } }
                    }
                } else {
                MasonryGrid(items: results,
                            onReachEnd: { Task { await loadMorePosts() } }) { item, width in
                    PostCardView(item: item, width: width)
                }
                .refreshable { await load() }
                }
            }
        }
        .searchable(text: $boardQuery, prompt: "Search this board")
        .navigationTitle(board?.title ?? "Board")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if let board, !board.items.isEmpty {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Save offline", systemImage: "arrow.down.circle") {
                        router.push(.library(.download(.board(board.title, board.items))))
                    }
                }
            }
            if isMine, let board {
                ToolbarItem(placement: .primaryAction) {
                    ScrollingMenu {
                        Button("Private note", systemImage: "note.text") { router.push(.library(.note(board.uri, board.title))) }
                        Button("Rename", systemImage: "pencil") {
                            renameText = board.title
                            renaming = true
                        }
                        Button(board.isPrivate ? "Show on profile" : "Hide from profile",
                               systemImage: board.isPrivate ? "eye" : "eye.slash") {
                            Task {
                                await boards.setPrivacy(board, isPrivate: !board.isPrivate, session: session)
                                self.board?.isPrivate.toggle()
                            }
                        }
                        Button(settings.activeBoardUri == board.uri ? "Active board ✓" : "Set as active board") {
                            settings.activeBoardUri = board.uri
                        }
                        Button(role: .destructive) {
                            Task { await boards.delete(board, session: session) }
                        } label: {
                            Label("Delete board", systemImage: "trash")
                        }
                    } label: {
                        Image(systemName: "ellipsis.circle").rotationEffect(.degrees(90))
                    }
                }
            }
        }
        .alert("Rename board", isPresented: $renaming) {
            TextField("Name", text: $renameText)
            Button("Save") {
                if let board {
                    Task {
                        await boards.rename(board, to: renameText, session: session)
                        self.board?.title = renameText
                    }
                }
            }
            Button("Cancel", role: .cancel) {}
        }
        .task(id: "\(did)/\(rkey)") { await load() }
    }

    private func load() async {
        error = nil
        posts = []
        loadedCount = 0
        do {
            if isMine {
                await boards.loadIfNeeded(session: session)
                board = boards.boards.first { $0.did == did && $0.rkey == rkey }
            }
            if board == nil {
                let all = try await ArtboardAPI.list(forDid: did, viewerDid: session.activeDid)
                board = all.first { $0.rkey == rkey }
            }
            guard board != nil else {
                error = "Board not found"
                return
            }
            await loadMorePosts()
        } catch {
            self.error = friendlyError(error)
        }
    }

    private func loadMorePosts() async {
        guard let board, !loading, loadedCount < board.items.count else { return }
        loading = true
        defer { loading = false }
        let next = Array(board.items[loadedCount..<min(loadedCount + 25, board.items.count)])
        loadedCount += next.count
        if let fetched = try? await BskyAPI.posts(session.transport, uris: next) {
            let byUri = Dictionary(uniqueKeysWithValues: fetched.map { ($0.uri, $0) })
            // preserve board order
            posts += next.compactMap { byUri[$0] }.map { FeedViewPost(post: $0) }
        }
    }
}
