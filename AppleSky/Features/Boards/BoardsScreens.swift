import SwiftUI

/// Boards index — my boards (actor == nil) or another user's public boards.
struct BoardsScreen: View {
    let actor: String?   // handle or did; nil = mine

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
    @State private var newPrivate = false

    private var isMine: Bool { actor == nil }
    private var shownBoards: [Artboard] { isMine ? boards.boards : otherBoards }

    var body: some View {
        Group {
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
        .navigationTitle(isMine ? "Boards" : "Boards")
        .toolbar {
            if isMine {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Saved threads", systemImage: "bubble.left.and.text.bubble.right") {
                        router.push(.savedThreads)
                    }
                }
            }
            if isMine && session.isLoggedIn {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("New board", systemImage: "plus") { showingNew = true }
                }
            }
            if isMine {
                ToolbarItem(placement: .topBarTrailing) { AccountToolbarButton() }
            }
        }
        .alert("New board", isPresented: $showingNew) {
            TextField("Board name", text: $newTitle)
            Button("Create") {
                Task {
                    _ = try? await boards.create(title: newTitle, isPrivate: false, session: session)
                    newTitle = ""
                }
            }
            Button("Cancel", role: .cancel) {}
        }
        .task(id: session.generation) { await load() }
    }

    private var grid: some View {
        ScrollView {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 160), spacing: 12)], spacing: 12) {
                ForEach(shownBoards) { board in
                    Button {
                        router.push(.board(did: board.did, rkey: board.rkey))
                    } label: {
                        VStack(alignment: .leading, spacing: 6) {
                            ZStack {
                                if let cover = covers[board.uri] {
                                    CachedImage(url: cover, targetWidth: 200)
                                } else {
                                    Rectangle().fill(.quaternary)
                                        .overlay(Image(systemName: "rectangle.stack").font(.title2).foregroundStyle(.secondary))
                                }
                            }
                            .frame(height: 120)
                            .clipShape(RoundedRectangle(cornerRadius: 12))
                            HStack(spacing: 4) {
                                if board.isPrivate { Image(systemName: "lock.fill").font(.caption2) }
                                Text(board.title).font(.subheadline.weight(.medium)).lineLimit(1)
                            }
                            Text("\(board.items.count) posts")
                                .font(.caption2).foregroundStyle(.secondary)
                        }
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
        Button(board.isPrivate ? "Make public" : "Make private", systemImage: board.isPrivate ? "lock.open" : "lock") {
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
        await loadCovers()
    }

    /// First saved post's thumbnail as the board cover.
    private func loadCovers() async {
        let firsts = shownBoards.compactMap { b in b.items.first.map { (b.uri, $0) } }
        let missing = firsts.filter { covers[$0.0] == nil }
        guard !missing.isEmpty else { return }
        let posts = (try? await BskyAPI.posts(session.transport, uris: missing.map(\.1))) ?? []
        let byUri = Dictionary(uniqueKeysWithValues: posts.map { ($0.uri, $0) })
        for (boardUri, postUri) in missing {
            if let post = byUri[postUri], let url = PostMedia.from(post)?.items.first?.thumbURL {
                covers[boardUri] = url
            }
        }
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
                MasonryGrid(items: posts,
                            estimatedHeight: { item, w in
                                PostCardView.estimatedHeight(item: item, width: w, cardView: settings.cardView)
                            },
                            onReachEnd: { Task { await loadMorePosts() } }) { item, width in
                    PostCardView(item: item, width: width)
                }
                .refreshable { await load() }
            }
        }
        .navigationTitle(board?.title ?? "Board")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if isMine, let board {
                ToolbarItem(placement: .primaryAction) {
                    Menu {
                        Button("Rename", systemImage: "pencil") {
                            renameText = board.title
                            renaming = true
                        }
                        Button(board.isPrivate ? "Make public" : "Make private",
                               systemImage: board.isPrivate ? "lock.open" : "lock") {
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
                        Image(systemName: "ellipsis.circle")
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
