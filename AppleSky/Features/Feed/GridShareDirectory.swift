import Foundation

struct GridPeer: Identifiable, Sendable {
    let profile: ProfileViewBasic
    let conversation: String
    var id: String { profile.did }

    static func filter(_ people: [GridPeer], query: String) -> [GridPeer] {
        var term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if term.hasPrefix("@") { term.removeFirst() }
        if term.isEmpty { return people }
        return people.filter { $0.profile.name.localizedCaseInsensitiveContains(term) || $0.profile.handle.localizedCaseInsensitiveContains(term) }
    }

    /// Never move a recipient to a different rank under a finger. Drop ineligible
    /// conversations, refresh their metadata, and put new people at the end.
    static func keepingOrder(_ visible: [GridPeer], refreshed: [GridPeer]) -> [GridPeer] {
        guard !visible.isEmpty else { return refreshed }
        let latest = Dictionary(uniqueKeysWithValues: refreshed.map { ($0.id, $0) })
        let prior = Set(visible.map(\.id))
        return visible.compactMap { latest[$0.id] } + refreshed.filter { !prior.contains($0.id) }
    }

    static func direct(_ conversation: ConvoView, owner: String) -> Self? {
        guard !owner.isEmpty, conversation.status == nil || conversation.status == "accepted",
              conversation.members.count == 2, conversation.members.contains(where: { $0.did == owner }),
              let peer = conversation.members.first(where: { $0.did != owner }), !peer.did.isEmpty,
              peer.viewer?.blockedBy != true, peer.viewer?.blocking == nil,
              !conversation.id.isEmpty else { return nil }
        return Self(profile: peer, conversation: conversation.id)
    }
}

/// Session-bound cache of counts, not messages. Recheck current membership on every presentation.
@MainActor final class GridShareDirectory {
    private struct Cached {
        let revision: String
        let score: GridShareIndex.Score
    }
    private var cache: [String: Cached] = [:]
    private var generation: Int?
    private var account: String?

    private var ranked: [GridPeer] = []

    func snapshot(owner: String?, version: Int) -> [GridPeer] {
        guard let owner, owner == account, version == generation else { return [] }
        return ranked
    }

    func clear() { cache.removeAll(); ranked.removeAll(); generation = nil; account = nil }
    func invalidate(_ peer: GridPeer) { cache.removeValue(forKey: peer.conversation) }

    func load(_ session: SessionStore, update: ([GridPeer]) -> Void) async throws {
        guard let owner = session.activeDid, session.isLoggedIn else { return }
        let version = session.generation
        if version != generation || owner != account {
            clear(); generation = version; account = owner
        }
        func check() throws {
            try Task.checkCancellation()
            guard session.generation == version, session.activeDid == owner,
                  generation == version, account == owner else { throw CancellationError() }
        }
        var index = GridShareIndex(owner: owner)
        var peers: [String: GridPeer] = [:]
        // On a cold start show the first screen as soon as it is available.
        // Keep it if the sheet is dismissed before the history scan finishes.
        func seedIfNeeded() {
            guard ranked.isEmpty, index.scores.count >= 9 else { return }
            ranked = index.ordered.compactMap { peers[$0] }
            update(ranked)
        }
        var seen = Set<String>()
        var seenCursors = Set<String>()
        var cursor: String?
        var failed = false
        repeat {
            try check()
            let page = try await session.withChatRetry { [cursor] t in
                try await BskyAPI.listConvos(t, cursor: cursor, status: "accepted", kind: "direct")
            }
            try check()
            var jobs: [(GridPeer, String?)] = []
            for conversation in page.convos {
                guard let peer = GridPeer.direct(conversation, owner: owner), seen.insert(conversation.id).inserted else { continue }
                if peers[peer.id] == nil { peers[peer.id] = peer }
                if let revision = conversation.rev, let cached = cache[conversation.id], cached.revision == revision {
                    index.merge(peer: peer.id, score: cached.score)
                } else { jobs.append((peer, conversation.rev)) }
            }
            seedIfNeeded()
            // Cap parallel reads while counting the complete history.
            for start in stride(from: 0, to: jobs.count, by: 3) {
                try check()
                let batch = jobs[start..<min(start + 3, jobs.count)]
                await withTaskGroup(of: (GridPeer, String?, GridShareIndex.Score?).self) { group in
                    for (peer, revision) in batch {
                        group.addTask {
                            let score = try? await GridShareIndex.count(owner: owner, peer: peer.id) { cursor in
                                try await Self.stamps(session, owner: owner, version: version, convo: peer.conversation, cursor: cursor)
                            }
                            return (peer, revision, score)
                        }
                    }
                    for await (peer, revision, score) in group {
                        guard (try? check()) != nil else { group.cancelAll(); return }
                        guard let score else {
                            failed = true
                            if let previous = cache[peer.conversation] {
                                index.merge(peer: peer.id, score: previous.score)
                            }
                            continue
                        }
                        if let revision { cache[peer.conversation] = Cached(revision: revision, score: score) }
                        index.merge(peer: peer.id, score: score)
                    }
                }
                try check()
                seedIfNeeded()
            }
            cursor = page.cursor
            if let cursor, !seenCursors.insert(cursor).inserted { throw URLError(.cannotParseResponse) }
        } while cursor != nil
        cache = cache.filter { seen.contains($0.key) }
        // Commit the final ranking once after all pages. Reopening gets this ranking synchronously.
        let ordered = index.ordered.compactMap { peers[$0] }
        if failed {
            let eligible = ranked.compactMap { peers[$0.id] }
            let existing = Set(eligible.map(\.id))
            ranked = eligible + ordered.filter { !existing.contains($0.id) }
        } else {
            ranked = ordered
        }
        update(ranked)
        if failed { throw URLError(.cannotLoadFromNetwork) }
    }

    private static func stamps(_ session: SessionStore, owner: String, version: Int,
                               convo: String, cursor: String?) async throws -> GridMessagePage {
        try Task.checkCancellation()
        guard session.generation == version, session.activeDid == owner else { throw CancellationError() }
        return try await session.withChatRetry { t in
            try await t.get("chat.bsky.convo.getMessages", params: ["convoId": convo, "limit": String(GridMessagePage.limit), "cursor": cursor], as: GridMessagePage.self)
        }
    }
}
