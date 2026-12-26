import Foundation
import Observation

@MainActor @Observable
final class ForumBallot {
    private var keys: [String: [String]] = [:]
    var mine: Dictionary<String, [String]>.Keys { keys.keys }
    private var others: [String: Int] = [:]
    private(set) var pending = Set<String>()
    private(set) var ready = false
    private(set) var accountError = false
    private(set) var indexError = false
    private var lastRead: Date?
    private var checked: [String: Date] = [:]
    private var revision = 0
    private var generation = UUID()

    func count(_ uri: String) -> Int { (others[uri] ?? 0) + (mine.contains(uri) ? 1 : 0) }

    func refresh(_ roots: [String], watch: ForumWatch, session: SessionStore, force: Bool = false) async {
        guard let owner = session.activeDid, session.forum === watch, !Task.isCancelled else { return }
        let token = UUID()
        generation = token
        let start = revision
        let fresh = !force && lastRead.map { Date().timeIntervalSince($0) < 120 } == true
        func current() -> Bool { token == generation && session.forum === watch && !Task.isCancelled }
        if !fresh || !ready || accountError {
            do {
                let records = try await session.forumRead(for: watch) { t in
                    try await ForumDownvote.mine(t, owner: owner)
                }
                guard current() else { return }
                if revision == start {
                    if keys != records { keys = records }
                    lastRead = Date()
                    ready = true
                    accountError = false
                }
            } catch {
                guard current() else { return }
                accountError = true
            }
        }
        guard current(), !roots.isEmpty else { return }
        let cutoff = Date().addingTimeInterval(-300)
        // Don't retain counts for every search or community visited this session.
        // Preserve visible counts if refreshing them later fails.
        if checked.count > roots.count + 128 {
            let visible = Set(roots)
            for (root, date) in checked where date <= cutoff && !visible.contains(root) {
                checked[root] = nil
                if others[root] != nil { others[root] = nil }
            }
        }
        let needs = roots.filter { force || (checked[$0] ?? .distantPast) <= cutoff }
        guard !needs.isEmpty else { if indexError { indexError = false }; return }
        var failed = false
        // Bound concurrency and reuse each completed batch on return.
        for offset in stride(from: 0, to: needs.count, by: 4) {
            guard current() else { return }
            let batch = needs[offset..<min(offset + 4, needs.count)]
            var results: [String: Int] = [:]
            await withTaskGroup(of: (String, Int?).self) { group in
                for root in batch {
                    group.addTask { (root, try? await ForumVoteIndex.fetch(root, excluding: owner)) }
                }
                for await (root, count) in group {
                    if let count { results[root] = count } else { failed = true }
                }
            }
            // Keep successful reads even if the next batch is interrupted
            // by navigation. An unchanged zero should never rerank the list.
            guard current() else { return }
            let now = Date()
            for (root, count) in results {
                checked[root] = now
                if (others[root] ?? 0) != count { others[root] = count }
            }
            if failed { break }
        }
        guard current() else { return }
        if indexError != failed { indexError = failed }
    }

    func vote(_ choice: ForumDownvote.Choice, post: PostView, watch: ForumWatch, session: SessionStore) async throws {
        guard let owner = session.activeDid, session.forum === watch, ready, !accountError,
              pending.insert(post.uri).inserted else { throw URLError(.cancelled) }
        defer { pending.remove(post.uri) }
        let interactions = InteractionStore.shared
        let liked = interactions.likeUri(for: post)
        let writes = try ForumDownvote.writes(post: post, owner: owner, liked: liked, keys: keys[post.uri] ?? [],
                                              choice: choice, now: isoNow())
        do {
            let created = try await session.withAuthRetry { t in
                try await ForumDownvote.apply(t, owner: owner, writes: writes)
            }
            guard session.forum === watch, session.activeDid == owner else { return }
            revision &+= 1
            if choice == .down {
                if let created, let at = ATUri(created) { keys[post.uri] = [at.rkey] }
            } else { keys[post.uri] = nil }
            if (liked != nil) != (choice == .up) {
                interactions.confirmForumLike(post: post, uri: choice == .up ? created : nil)
            }
            // This list holds only local favorites and legacy private preferences.
            watch.setVote(choice == .up ? 1 : 0, for: post.uri)
        } catch {
            if session.forum === watch {
                revision &+= 1
                accountError = true
                lastRead = nil
            }
            throw error
        }
    }
}
