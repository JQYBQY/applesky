import Foundation
import Observation

/// My artboards, loaded once per session and mutated optimistically.
@MainActor
@Observable
final class BoardsStore {
    static let shared = BoardsStore()

    private(set) var boards: [Artboard] = []
    private(set) var loaded = false
    private(set) var isLoading = false
    var error: String?

    func loadIfNeeded(session: SessionStore) async {
        guard !loaded, !isLoading else { return }
        await load(session: session)
    }

    func load(session: SessionStore) async {
        guard let did = session.activeDid else { boards = []; loaded = true; return }
        isLoading = true
        defer { isLoading = false }
        do {
            boards = try await session.withAuthRetry { t in try await ArtboardAPI.listMine(t, did: did) }
            loaded = true
            error = nil
        } catch {
            self.error = friendlyError(error)
        }
    }

    var slugs: Set<String> { Set(boards.compactMap(\.slug)) }

    /// All post URIs saved to any board (for "saved" checkmarks).
    var savedUris: Set<String> { Set(boards.flatMap(\.items)) }

    func board(uri: String) -> Artboard? { boards.first { $0.uri == uri } }

    func create(title: String, isPrivate: Bool, session: SessionStore) async throws -> Artboard {
        guard let did = session.activeDid else { throw XRPCError(status: 401, code: "AuthRequired", message: "Sign in first") }
        let board = try await session.withAuthRetry { [slugs] t in
            try await ArtboardAPI.create(t, did: did, title: title, isPrivate: isPrivate, existingSlugs: slugs)
        }
        boards.insert(board, at: 0)
        return board
    }

    func toggle(post: PostView, in board: Artboard, session: SessionStore) async {
        guard let i = boards.firstIndex(where: { $0.uri == board.uri }) else { return }
        do {
            let updated: Artboard
            if board.items.contains(post.uri) {
                updated = try await session.withAuthRetry { t in
                    try await ArtboardAPI.removePost(t, board: board, postUri: post.uri)
                }
            } else {
                updated = try await session.withAuthRetry { t in
                    try await ArtboardAPI.addPost(t, board: board, postUri: post.uri)
                }
            }
            boards[i] = updated
        } catch {
            self.error = friendlyError(error)
        }
    }

    func rename(_ board: Artboard, to title: String, session: SessionStore) async {
        guard let i = boards.firstIndex(where: { $0.uri == board.uri }) else { return }
        var b = board
        b.title = title.trimmingCharacters(in: .whitespaces)
        boards[i] = b
        let updated = b
        try? await session.withAuthRetry { t in try await ArtboardAPI.save(t, board: updated) }
    }

    func setPrivacy(_ board: Artboard, isPrivate: Bool, session: SessionStore) async {
        guard let i = boards.firstIndex(where: { $0.uri == board.uri }) else { return }
        var b = board
        b.isPrivate = isPrivate
        boards[i] = b
        let updated = b
        try? await session.withAuthRetry { t in try await ArtboardAPI.save(t, board: updated) }
    }

    func delete(_ board: Artboard, session: SessionStore) async {
        boards.removeAll { $0.uri == board.uri }
        try? await session.withAuthRetry { t in try await ArtboardAPI.delete(t, board: board) }
    }

    func reset() {
        boards = []
        loaded = false
        error = nil
    }
}
