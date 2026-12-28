import SwiftUI

enum CollectionScope: String, CaseIterable {
    case bookmarks = "Bookmarks", boards = "Boards", likes = "Liked posts", watched = "Watched threads", downloads = "Downloads"
    static func matches(_ text: String, _ query: String) -> Bool {
        query.split(whereSeparator: \.isWhitespace).allSatisfy { text.localizedStandardContains(String($0)) }
    }
    static func matches(_ post: PostView, _ query: String) -> Bool {
        query.isEmpty || matches(post.text + " " + post.author.name + " @" + post.author.handle, query)
    }
}

/// Load only the selected collection. A private search term never leaves the device.
struct CollectionSearch: View {
    let scope: CollectionScope
    let query: String
    @Environment(SessionStore.self) private var session
    @Environment(AppSettings.self) private var settings
    @Environment(Router.self) private var router
    @State private var rows: [PostView] = []
    @State private var ids: [String] = []
    @State private var offset = 0
    @State private var cursor: String?
    @State private var more = true
    @State private var busy = false
    @State private var error: String?

    var body: some View {
        if scope == .downloads {
            OfflineLibrary(query: query)
        } else if !session.isLoggedIn {
            Button("Sign in to search your account") { router.showingLogin = true }
        } else {
            List {
                if scope == .boards {
                    ForEach(BoardsStore.shared.boards.filter { CollectionScope.matches($0.title, query) }) { board in
                        Button { router.push(.board(did: board.did, rkey: board.rkey)) } label: {
                            Label(board.title, systemImage: board.isPrivate ? "eye.slash" : "rectangle.stack")
                        }
                    }
                }
                let hits = rows.filter {
                    !InteractionStore.shared.isHidden($0.uri) &&
                    !settings.hidesAsNsfw($0) && MediaWindow.eligible($0, allowSensitive: true) &&
                    CollectionScope.matches($0, query)
                }
                ForEach(hits, id: \.uri) { post in
                    Button { router.open(post) } label: {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(post.author.name).font(.headline)
                            if ContentLabels.isNsfw(post) && settings.nsfw != .nsfw {
                                Label("Sensitive post", systemImage: "eye.slash")
                            } else {
                                Text(post.displayText(textOnly: true)).lineLimit(3)
                            }
                        }
                    }.buttonStyle(.plain)
                }
                if busy { ProgressView() }
                else if let error { Button("Retry · \(error)") { Task { await load() } } }
                else if more { Button("Search more saved items") { Task { await load() } } }
                else if hits.isEmpty && scope != .boards { Text("No matches").foregroundStyle(.secondary) }
            }
            .scrollDismissesKeyboard(.interactively)
            .task { if rows.isEmpty && more { await load() } }
        }
    }

    private func load() async {
        guard !busy, more, let did = session.activeDid else { return }
        busy = true
        error = nil
        defer { busy = false }
        do {
            let batch: [PostView]
            let previous = cursor
            switch scope {
            case .bookmarks:
                let page = try await session.withAuthRetry { try await BskyAPI.bookmarks($0, cursor: previous) }
                batch = page.bookmarks.compactMap { $0.item?.asPostView }
                cursor = page.cursor
                more = cursor != nil && cursor != previous
            case .likes:
                let page = try await session.withAuthRetry { try await BskyAPI.actorLikes($0, actor: did, cursor: previous) }
                batch = page.feed.map(\.post)
                cursor = page.cursor
                more = cursor != nil && cursor != previous
            case .boards, .watched:
                if offset == 0 {
                    if scope == .boards {
                        await BoardsStore.shared.loadIfNeeded(session: session)
                        var seen = Set<String>()
                        ids = BoardsStore.shared.boards.flatMap(\.items).filter { seen.insert($0).inserted }
                    } else { ids = session.forum?.roots.sorted() ?? [] }
                }
                guard did == session.activeDid else { return }
                let slice = Array(ids.dropFirst(offset).prefix(25))
                if slice.isEmpty { more = false; return }
                batch = try await session.withAuthRetry { try await BskyAPI.posts($0, uris: slice) }
                offset += slice.count
                more = offset < ids.count
            case .downloads: return
            }
            guard !Task.isCancelled, did == session.activeDid else { return }
            let policy = ForumVisibility(session.forum?.preferences ?? [])
            var seen = Set(rows.map(\.uri))
            rows += batch.filter { seen.insert($0.uri).inserted && policy.allows($0, settings: settings) }
        } catch { self.error = friendlyError(error) }
    }
}
