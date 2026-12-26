import Foundation
import Observation

struct Visit: Identifiable, Codable, Sendable, Equatable {
    enum Kind: String, Codable { case post, profile, link, video }
    var kind: Kind
    var target: String
    var title: String
    var detail: String = ""
    var date = Date()
    var seconds: Int? = nil
    var id: String { kind.rawValue + target }
    var symbol: String {
        switch kind {
        case .post: "text.bubble"
        case .profile: "person"
        case .link: "link"
        case .video: "play.rectangle"
        }
    }
    static func entry(_ p: PostView) -> Self {
        let text = ContentLabels.isNsfw(p) ? "Sensitive post" : p.text
        return Visit(kind: .post, target: p.uri, title: "@" + p.author.handle,
                     detail: text.utf8.count <= 300 ? text : String(text.prefix(300)))
    }
}

/// Search only the local, already redacted history. Never fetch post bodies to match a query.
struct HistorySearch: Equatable, Sendable {
    enum Filter: String, CaseIterable, Sendable {
        case all = "All", resume = "Continue watching", posts = "Posts", videos = "Videos"
        case profiles = "Profiles", links = "Links"

        func includes(_ visit: Visit) -> Bool {
            switch self {
            case .all: true
            case .resume: visit.kind == .video && visit.seconds != nil
            case .posts: visit.kind == .post
            case .videos: visit.kind == .video
            case .profiles: visit.kind == .profile
            case .links: visit.kind == .link
            }
        }
    }

    let query: String
    let filter: Filter
    let recent: [Visit]

    @concurrent func results() async throws -> [Visit] {
        let terms = query.split(whereSeparator: \.isWhitespace).map(String.init)
        if terms.isEmpty && filter == .all { return recent }
        return try recent.filter { visit in
            try Task.checkCancellation()
            guard filter.includes(visit) else { return false }
            return terms.allSatisfy { term in
                visit.title.localizedStandardContains(term) || visit.detail.localizedStandardContains(term)
                    || (visit.kind == .link && visit.target.localizedStandardContains(term))
                    || (term.hasPrefix("at://") && visit.target == term)
            }
        }
    }
}

enum PrivateFiles {
    static func directory(_ did: String?) -> URL {
        let key = Data((did ?? "guest").utf8).base64EncodedString().replacingOccurrences(of: "/", with: "_")
        return URL.applicationSupportDirectory.appending(path: "LibraryData").appending(path: key)
    }

    static func read<T: Decodable>(_ type: T.Type, at url: URL) -> T? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(type, from: data)
    }

    static func write<T: Encodable>(_ value: T, at url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(value).write(to: url, options: [.atomic, .completeFileProtection])
    }
}

/// Serialize on one queue across account switches. A playback checkpoint
/// or a handful of scrolled posts writes just the changes since the last
/// full save. The generation makes a leftover changes file harmless if the
/// app exits between replacing the archive and deleting the old changes.
private final class HistoryFiles: @unchecked Sendable {
    private struct Snapshot: Codable {
        let generation: UUID
        let visits: [String: Visit]
    }

    private static let writer = DispatchQueue(label: "AppleSky.visits", qos: .utility)
    private let archive: URL
    private let recent: URL
    // Access only on writer.
    private var generation: UUID?
    private var changes: [String: Visit] = [:]
    private var records: [String: Visit] = [:]

    init(_ archive: URL) {
        self.archive = archive
        recent = archive.deletingLastPathComponent().appending(path: "history-recent.json")
    }

    func load() -> [String: Visit] {
        Self.writer.sync {
            if let base = PrivateFiles.read(Snapshot.self, at: archive) {
                generation = base.generation
                records = base.visits
                if let delta = PrivateFiles.read(Snapshot.self, at: recent), delta.generation == base.generation {
                    changes = delta.visits
                    records.merge(changes) { _, latest in latest }
                }
            } else {
                // Original installations use a plain dictionary until the next write.
                records = PrivateFiles.read([String: Visit].self, at: archive) ?? [:]
            }
            return records
        }
    }

    func save(_ visits: [String: Visit], replacing: Bool) {
        Self.writer.async { [self] in
            if replacing {
                records = visits
            } else {
                records.merge(visits) { _, latest in latest }
            }
            do {
                if let generation, !replacing, visits.count <= 64 {
                    changes.merge(visits) { _, latest in latest }
                    if changes.count <= 64 {
                        try PrivateFiles.write(Snapshot(generation: generation, visits: changes), at: recent)
                        return
                    }
                }
                // Evictions and Clear replace the complete snapshot.
                let base = Snapshot(generation: UUID(), visits: records)
                try PrivateFiles.write(base, at: archive)
                generation = base.generation
                changes.removeAll()
                try? FileManager.default.removeItem(at: recent)
            } catch {
                // Retry with the full in-memory history on the next save.
                generation = nil
            }
        }
    }
}

/// The read filter has a separate lifecycle. Browsing history can be erased without resurfacing posts.
@MainActor @Observable final class ReadingLog {
    static let shared = ReadingLog()
    private(set) var owner: String?
    private var file: URL?
    private(set) var records: [String: Visit] = [:]
    var paused = false {
        didSet { if let file { UserDefaults.standard.set(paused, forKey: file.path + ".paused") } }
    }
    @ObservationIgnored private var save: Task<Void, Never>?
    @ObservationIgnored private var files: HistoryFiles?
    @ObservationIgnored private var changed = Set<String>()
    @ObservationIgnored private var replaceArchive = false
    @ObservationIgnored private var orderedVisits: [Visit]?
    var recent: [Visit] {
        // Keep observing records even on hits. A search keystroke or a
        // category change only has to filter the already sorted snapshot.
        let visits = records.values
        if let orderedVisits { return orderedVisits }
        let sorted = visits.sorted { $0.date > $1.date }
        orderedVisits = sorted
        return sorted
    }

    func activate(_ did: String?, directory: URL? = nil) {
        flush()
        owner = did
        let url = (directory ?? PrivateFiles.directory(did)).appending(path: "history.json")
        file = url
        paused = UserDefaults.standard.bool(forKey: url.path + ".paused")
        let storage = HistoryFiles(url)
        files = storage
        orderedVisits = nil
        records = storage.load()
    }

    func record(_ visit: Visit) {
        guard !paused, file != nil else { return }
        orderedVisits = nil
        let previousCount = records.count
        Self.insert(visit, into: &records)
        if records.count < previousCount { replaceArchive = true }
        if !replaceArchive { changed.insert(visit.id) }
        guard save == nil else { return }
        save = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(5)) } catch { return }
            self?.flush()
        }
    }

    // Keep eviction in the same observable mutation as the insert. Sort just dates,
    // not two thousand full visits, and remove exactly one batch even on ties.
    private static func insert(_ visit: Visit, into records: inout [String: Visit]) {
        records[visit.id] = visit
        guard records.count > 2000 else { return }
        let batch = 100
        let cutoff = records.values.map(\.date).sorted()[batch - 1]
        var older: [String] = []
        var tied: [String] = []
        for (key, row) in records {
            if row.date < cutoff { older.append(key) }
            else if row.date == cutoff { tied.append(key) }
        }
        for key in older { records[key] = nil }
        for key in tied.suffix(batch - older.count) { records[key] = nil }
    }

    func profile(_ p: ProfileViewBasic) {
        record(Visit(kind: .profile, target: p.did, title: p.name, detail: "@" + p.handle))
    }

    func link(_ url: URL) {
        guard let host = url.host, ["https", "http"].contains(url.scheme),
              url.user == nil, url.password == nil else { return }
        let secretKeys: Set<String> = ["access_token", "refresh_token", "id_token", "code", "token", "password", "signature", "key", "api_key"]
        let parts = URLComponents(url: url, resolvingAgainstBaseURL: false)
        guard parts?.queryItems?.contains(where: { secretKeys.contains($0.name.lowercased()) }) != true,
              parts?.fragment?.lowercased().contains("token=") != true else { return }
        record(Visit(kind: .link, target: url.absoluteString, title: host, detail: url.path))
    }

    private func historyEntry(_ p: PostView) -> Visit {
        var entry = Visit.entry(p)
        let name = p.author.name
        if name != entry.title { entry.title = "\(name) \(entry.title)" }
        return entry
    }

    func post(_ p: PostView) {
        guard !paused else { return }
        record(historyEntry(p))
    }

    func progress(_ p: PostView, seconds: Double, duration: Double) {
        guard !paused, seconds.isFinite, seconds >= 1, duration.isFinite, duration > 0 else { return }
        var row = historyEntry(p)
        row.kind = .video
        if seconds >= 3 && seconds < duration - 2 { row.seconds = Int(seconds) }
        record(row)
    }

    func clear() {
        orderedVisits = nil
        records = [:]
        replaceArchive = true
        flush()
    }

    func flush() {
        save?.cancel()
        save = nil
        guard replaceArchive || !changed.isEmpty else { return }
        // Queue a small standalone delta. Holding the whole dictionary on the
        // writer would force the next scrolled post or video checkpoint to copy it.
        if replaceArchive {
            files?.save(records, replacing: true)
        } else {
            var delta: [String: Visit] = [:]
            delta.reserveCapacity(changed.count)
            for id in changed { delta[id] = records[id] }
            files?.save(delta, replacing: false)
        }
        changed = []
        replaceArchive = false
    }
}
