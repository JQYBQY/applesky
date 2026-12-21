import Foundation
import Observation

struct Visit: Identifiable, Codable, Sendable {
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
    private static let writer = DispatchQueue(label: "AppleSky.visits", qos: .utility)
    var recent: [Visit] { records.values.sorted { $0.date > $1.date } }

    func activate(_ did: String?, directory: URL? = nil) {
        flush()
        owner = did
        let url = (directory ?? PrivateFiles.directory(did)).appending(path: "history.json")
        file = url
        paused = UserDefaults.standard.bool(forKey: url.path + ".paused")
        records = Self.writer.sync { PrivateFiles.read([String: Visit].self, at: url) ?? [:] }
    }

    func record(_ visit: Visit) {
        guard !paused, file != nil else { return }
        Self.insert(visit, into: &records)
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

    func post(_ p: PostView) {
        guard !paused else { return }
        record(.entry(p))
    }

    func progress(_ p: PostView, seconds: Double, duration: Double) {
        guard !paused, seconds.isFinite, seconds >= 1, duration.isFinite, duration > 0 else { return }
        var row = Visit.entry(p)
        row.kind = .video
        if seconds >= 3 && seconds < duration - 2 { row.seconds = Int(seconds) }
        record(row)
    }

    func clear() {
        records = [:]
        flush()
    }

    func flush() {
        guard let file else { return }
        save?.cancel()
        save = nil
        let snapshot = records
        Self.writer.async { try? PrivateFiles.write(snapshot, at: file) }
    }
}
