import Foundation

/// Only successful public record references go to disk. Rehydrate in the viewer's
/// moderation context before reuse, including after relaunch or account changes.
actor MediaOriginCache {
    static let shared = MediaOriginCache(file: URL.cachesDirectory.appending(path: "media-origins.json"))
    private struct Entry: Codable {
        let uri: String
        let expires: Date
    }
    private let file: URL
    private var entries: [String: Entry]?
    init(file: URL) { self.file = file }

    func read(_ key: String, now: Date = Date()) -> String? {
        if entries == nil {
            entries = (try? JSONDecoder().decode([String: Entry].self, from: Data(contentsOf: file))) ?? [:]
        }
        guard let entry = entries?[key], entry.expires > now else { return nil }
        return entry.uri
    }

    func save(_ uri: String?, for key: String, now: Date = Date()) {
        _ = read(key, now: now)
        entries?[key] = uri.map { Entry(uri: $0, expires: now.addingTimeInterval(86400)) }
        if let entries, entries.count > 512 {
            self.entries = Dictionary(uniqueKeysWithValues: entries.sorted { $0.value.expires > $1.value.expires }
                .prefix(400).map { ($0.key, $0.value) })
        }
        try? JSONEncoder().encode(entries).write(to: file, options: .atomic)
    }

    func clear() {
        entries = [:]
        try? FileManager.default.removeItem(at: file)
    }
}

@MainActor
final class MediaOriginLookup {
    static let shared = MediaOriginLookup()
    private struct Recent {
        let expires: Date
        let origin: MediaOrigin?
    }
    private var recent: [String: Recent] = [:]
    private var running = Set<String>()
    private var nextSearch = Date.distantPast
    private var epoch = 0

    func clear() {
        epoch += 1
        recent.removeAll()
    }

    func lookup(_ source: PostView, slot: Int?, extensive: Bool, session: SessionStore) async throws -> MediaOrigin? {
        let generation = session.generation
        let revision = epoch
        let matches = InteractionStore.shared.matches
        func check() throws {
            try Task.checkCancellation()
            guard revision == epoch, generation == session.generation, matches.eligible(source) else {
                throw CancellationError()
            }
        }
        try check()
        let key = "\(session.activeDid ?? "guest")|\(source.uri)|\(source.cid)|\(slot ?? -1)"
        let request = key + (extensive ? "|detail" : "|card")
        // Deduplicate overlapping card/detail tasks without keeping abandoned scroll work alive.
        while true {
            try check()
            if let hit = recent[request], hit.expires > Date() {
                return hit.origin.flatMap { matches.eligible($0.post) ? $0 : nil }
            }
            if running.count < 2 && !running.contains(key) { break }
            try await Task.sleep(for: .milliseconds(120))
        }
        running.insert(key)
        defer { running.remove(key) }

        func hydrate(_ uris: [String]) async throws -> [PostView] {
            try check()
            let posts = try await session.withAuthRetry { t in try await BskyAPI.posts(t, uris: uris) }
            try check()
            return posts.filter { uris.contains($0.uri) && matches.eligible($0) }
        }
        let cached = await MediaOriginCache.shared.read(key)
        var result: MediaOrigin?
        if let cached {
            let hydrated = try await hydrate([cached])
            result = MediaOrigin.exact(source, slot: slot, candidates: hydrated, references: MediaOrigin.references(source))
            // A handle in a web link may have changed owners. Resolve it again before using "From".
            if result?.evidence == .identical, PostLinks.urls(in: source).contains(where: {
                if case .needsResolve(_, "app.bsky.feed.post", _) = BskyLink.target(for: $0) { return true }
                return false
            }) { result = nil }
        }
        if result == nil {
            while nextSearch > Date() {
                try await Task.sleep(for: .milliseconds(150))
                try check()
            }
            try check()
            nextSearch = Date().addingTimeInterval(0.7)
            let leads: MediaOrigin.Leads
            do {
                leads = try await MediaOrigin.discover(source, slot: slot, extensive: extensive)
            } catch {
                if (error as? XRPCError)?.status == 429 { nextSearch = Date().addingTimeInterval(60) }
                throw error
            }
            let candidates = try await hydrate(leads.references + leads.candidates)
            result = MediaOrigin.exact(source, slot: slot, candidates: candidates, references: leads.references)
            try check()
            if result != nil || cached != nil { await MediaOriginCache.shared.save(result?.post.uri, for: key) }
            if result == nil, extensive, NetworkMonitor.shared.canPreloadImages {
                result = try await MediaOrigin.similar(source, slot: slot ?? 0, candidates: candidates)
            }
        }
        try check()
        if recent.count >= 192 {
            recent = recent.filter { $0.value.expires > Date() }
            if recent.count >= 192 { recent.removeAll() }
        }
        let entry = Recent(expires: Date().addingTimeInterval(180), origin: result)
        recent[request] = entry
        if extensive, result != nil { recent[key + "|card"] = entry }
        return result
    }
}
