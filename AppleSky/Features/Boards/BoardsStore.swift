import Foundation
import Observation

/// Count each board once per post. A card observes only its own bookmark.
@MainActor
final class BoardMembership {
    private let counts: PostLookup<String, Int>

    init(_ boards: [Artboard] = []) {
        var values: [String: Int] = [:]
        for board in boards {
            for uri in Set(board.items) { values[uri, default: 0] += 1 }
        }
        counts = PostLookup(values)
    }

    func contains(_ uri: String) -> Bool { counts[uri] != nil }

    /// Diff the changed board only, including items evicted by its size cap.
    func replace(_ old: [String], with new: [String]) {
        let before = Set(old), after = Set(new)
        for uri in before.subtracting(after) {
            let count = counts[uri] ?? 0
            counts[uri] = count > 1 ? count - 1 : nil
        }
        for uri in after.subtracting(before) { counts[uri] = (counts[uri] ?? 0) + 1 }
    }
}

/// My artboards, loaded once per session and mutated optimistically.
@MainActor
@Observable
final class BoardsStore {
    static let shared = BoardsStore()

    private(set) var boards: [Artboard] = []
    private(set) var membership = BoardMembership()

    private func replaceBoards(_ next: [Artboard]) {
        boards = next
        membership = BoardMembership(next)
    }

    private(set) var loaded = false
    private(set) var isLoading = false
    var error: String?

    func loadIfNeeded(session: SessionStore) async {
        guard !loaded, !isLoading else { return }
        await load(session: session)
    }

    func load(session: SessionStore) async {
        guard let did = session.activeDid else { replaceBoards([]); loaded = true; return }
        isLoading = true
        defer { isLoading = false }
        do {
            let result = try await session.withAuthRetry { t in try await ArtboardAPI.listMine(t, did: did) }
            guard session.activeDid == did else { return }
            replaceBoards(result)
            loaded = true
            error = nil
        } catch {
            self.error = friendlyError(error)
        }
    }

    var slugs: Set<String> { Set(boards.compactMap(\.slug)) }

    func board(uri: String) -> Artboard? { boards.first { $0.uri == uri } }

    func create(title: String, isPrivate: Bool, session: SessionStore) async throws -> Artboard {
        guard let did = session.activeDid else { throw XRPCError(status: 401, code: "AuthRequired", message: "Sign in first") }
        let board = try await session.withAuthRetry { [slugs] t in
            try await ArtboardAPI.create(t, did: did, title: title, isPrivate: isPrivate, existingSlugs: slugs)
        }
        membership.replace([], with: board.items)
        boards.insert(board, at: 0)
        return board
    }

    func toggle(post: PostView, in board: Artboard, session: SessionStore) async {
        guard let board = self.board(uri: board.uri) else { return }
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
            guard let i = boards.firstIndex(where: { $0.uri == board.uri }) else { return }
            membership.replace(boards[i].items, with: updated.items)
            boards[i] = updated
        } catch {
            self.error = friendlyError(error)
        }
    }

    func rename(_ board: Artboard, to title: String, session: SessionStore) async {
        guard let i = boards.firstIndex(where: { $0.uri == board.uri }) else { return }
        var b = boards[i]
        b.title = title.trimmingCharacters(in: .whitespaces)
        boards[i] = b
        let updated = b
        try? await session.withAuthRetry { t in try await ArtboardAPI.save(t, board: updated) }
    }

    func setPrivacy(_ board: Artboard, isPrivate: Bool, session: SessionStore) async {
        guard let i = boards.firstIndex(where: { $0.uri == board.uri }) else { return }
        var b = boards[i]
        b.isPrivate = isPrivate
        boards[i] = b
        let updated = b
        try? await session.withAuthRetry { t in try await ArtboardAPI.save(t, board: updated) }
    }

    func delete(_ board: Artboard, session: SessionStore) async {
        guard let index = boards.firstIndex(where: { $0.uri == board.uri }) else { return }
        membership.replace(boards.remove(at: index).items, with: [])
        try? await session.withAuthRetry { t in try await ArtboardAPI.delete(t, board: board) }
    }

    func reset() {
        replaceBoards([])
        loaded = false
        error = nil
    }
}
