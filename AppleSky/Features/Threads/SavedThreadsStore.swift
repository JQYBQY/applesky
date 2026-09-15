import Foundation
import Observation

/// A post saved to one of my boards, with the thread activity that decides where it sits
/// in the forum list.
struct SavedThread: Identifiable, Sendable {
    var root: PostView
    var replyCount: Int
    /// Newest reply anywhere in the thread, or the post's own time when there are none.
    var lastActivity: Date
    var lastReplyBy: ProfileViewBasic?
    /// Boards this post is saved to.
    var boards: [String]
    /// Replies arrived since the last time this thread was opened here.
    var isNew: Bool

    var id: String { root.uri }
}

/// Newest reply found in a thread.
private struct ThreadActivity: Sendable {
    var date: Date
    var author: ProfileViewBasic?
}

/// Saved posts as a forum: every board item is a thread, bumped to the top by its most
/// recent reply. Threads are fetched lazily and cached for a few minutes because each one
/// costs a `getPostThread` request.
@MainActor
@Observable
final class SavedThreadsStore {
    static let shared = SavedThreadsStore()

    private(set) var threads: [SavedThread] = []
    private(set) var isLoading = false
    /// More saved posts exist than `maxThreads`; the list says so rather than quietly cutting off.
    private(set) var savedCount = 0
    var error: String?

    /// Saved posts are unbounded; only the newest saves are bumped-sorted.
    private static let maxThreads = 40
    private static let concurrency = 5
    private static let staleAfter: TimeInterval = 300

    private let d = UserDefaults.standard
    private var loadedAt: Date?
    private var did: String?
    /// post uri → last activity I have already seen (epoch seconds).
    private var seen: [String: Double] = [:]

    func loadIfNeeded(session: SessionStore) async {
        if did != session.activeDid {
            did = session.activeDid
            threads = []
            loadedAt = nil
            seen = d.dictionary(forKey: seenKey) as? [String: Double] ?? [:]
        }
        if let loadedAt, Date().timeIntervalSince(loadedAt) < Self.staleAfter, !threads.isEmpty { return }
        await refresh(session: session)
    }

    func refresh(session: SessionStore) async {
        guard !isLoading, session.isLoggedIn else { return }
        isLoading = true
        defer { isLoading = false }

        let boards = BoardsStore.shared
        await boards.loadIfNeeded(session: session)

        // Board order, each board's items newest-save-first, de-duplicated across boards.
        var boardTitles: [String: [String]] = [:]
        var order: [String] = []
        for board in boards.boards {
            for uri in board.items {
                if boardTitles[uri] == nil { order.append(uri) }
                boardTitles[uri, default: []].append(board.title)
            }
        }
        savedCount = order.count
        guard !order.isEmpty else {
            threads = []
            error = nil
            loadedAt = Date()
            return
        }

        do {
            let uris = Array(order.prefix(Self.maxThreads))
            let posts = try await session.withAuthRetry { t in try await BskyAPI.posts(t, uris: uris) }
            let activity = await latestActivity(for: posts, session: session)
            let firstRun = seen.isEmpty

            var out: [SavedThread] = posts.map { post in
                let own = parseISODate(post.record?.createdAt ?? post.indexedAt ?? "") ?? .distantPast
                let latest = activity[post.uri]
                let last = latest?.date ?? own
                let known = seen[post.uri] ?? 0
                return SavedThread(root: post,
                                   replyCount: post.replyCount ?? 0,
                                   lastActivity: last,
                                   lastReplyBy: latest?.author,
                                   boards: boardTitles[post.uri] ?? [],
                                   isNew: !firstRun && latest != nil && last.timeIntervalSince1970 > known + 1)
            }
            out.sort { $0.lastActivity > $1.lastActivity }
            threads = out
            error = nil
            loadedAt = Date()
            // First visit starts everything read — a wall of "new" badges says nothing.
            if firstRun {
                for thread in out { seen[thread.id] = thread.lastActivity.timeIntervalSince1970 }
                persistSeen()
            }
        } catch {
            self.error = friendlyError(error)
        }
    }

    /// Opening a thread clears its bump badge.
    func markRead(_ thread: SavedThread) {
        seen[thread.id] = thread.lastActivity.timeIntervalSince1970
        persistSeen()
        if let i = threads.firstIndex(where: { $0.id == thread.id }) { threads[i].isNew = false }
    }

    func reset() {
        threads = []
        savedCount = 0
        loadedAt = nil
        did = nil
        seen = [:]
        error = nil
    }

    // MARK: Thread activity

    /// Fetches the threads of posts that have replies, a few at a time, and returns the
    /// newest reply in each.
    private func latestActivity(for posts: [PostView], session: SessionStore) async -> [String: ThreadActivity] {
        let needing = posts.filter { ($0.replyCount ?? 0) > 0 }.map(\.uri)
        guard !needing.isEmpty else { return [:] }
        let transport = session.transport
        var out: [String: ThreadActivity] = [:]
        await withTaskGroup(of: (String, ThreadActivity)?.self) { group in
            var next = 0
            func addTask() {
                guard next < needing.count else { return }
                let uri = needing[next]
                next += 1
                group.addTask { await Self.newestReply(transport, uri: uri) }
            }
            for _ in 0..<min(Self.concurrency, needing.count) { addTask() }
            while let result = await group.next() {
                if let result { out[result.0] = result.1 }
                addTask()
            }
        }
        return out
    }

    private nonisolated static func newestReply(_ t: XRPCTransport, uri: String) async -> (String, ThreadActivity)? {
        guard let thread = try? await BskyAPI.thread(t, uri: uri, depth: 6, parentHeight: 0) else { return nil }
        var best: ThreadActivity?
        func walk(_ node: ThreadView) {
            for child in node.replies ?? [] {
                if let post = child.post,
                   let date = parseISODate(post.record?.createdAt ?? post.indexedAt ?? ""),
                   date > (best?.date ?? .distantPast) {
                    best = ThreadActivity(date: date, author: post.author)
                }
                walk(child)
            }
        }
        walk(thread)
        guard let best else { return nil }
        return (uri, best)
    }

    // MARK: Seen map

    private var seenKey: String { "savedThreadSeen:\(did ?? "guest")" }

    private func persistSeen() {
        // Keep the map from growing past what we ever show.
        if seen.count > Self.maxThreads * 4 {
            let keep = seen.sorted { $0.value > $1.value }.prefix(Self.maxThreads * 2)
            seen = Dictionary(uniqueKeysWithValues: keep.map { ($0.key, $0.value) })
        }
        d.set(seen, forKey: seenKey)
    }
}
