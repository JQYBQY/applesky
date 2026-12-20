import Foundation
import Observation

struct Interest: Identifiable, Codable, Hashable, Sendable {
    var id = UUID()
    var name: String
    var queries: [String]
    var frequency = 1
    var project = false
    var repository: String?
    var contributors: [String] = []
    var threads: [String] = []

    // Plain-language input stays on device. Let the reader correct the proposed searches.
    static func suggestions(_ input: String) -> [String] {
        let stop = Set("i me my want to see show more posts about new things like follow looking for interested in updates on people are making projects that and the of a an is please start from keep up with".split(separator: " ").map(String.init))
        var result = [String]()
        for part in input.lowercased().replacingOccurrences(of: " and ", with: ",").components(separatedBy: CharacterSet(charactersIn: ",;\n")) {
            let words = part.split { !$0.isLetter && !$0.isNumber && !"#.-'".contains($0) }
                .map(String.init).filter { !stop.contains($0) }
            guard !words.isEmpty else { continue }
            let term = words.prefix(6).joined(separator: " ")
            result.append(term)
            if term.contains("recompil") {
                let subject = words.filter { !$0.contains("recompil") }.joined(separator: " ")
                result.append(subject.isEmpty ? "static recompilation" : subject + " recomp")
                if subject == "game" { result.append("native PC port") }
            }
            if term.contains("annas archive") { result.append("Anna's Archive") }
        }
        return unique(result)
    }

    static func unique(_ list: [String]) -> [String] {
        var keys = Set<String>()
        return list.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && keys.insert($0.lowercased()).inserted }
    }
    static func seed(_ post: PostView) -> String {
        let tags = post.text.split(whereSeparator: \.isWhitespace).filter { $0.hasPrefix("#") }
        return tags.first.map(String.init) ?? suggestions(post.text).first ?? "from:" + post.author.handle
    }
}

struct Preferences: Codable, Sendable {
    var interests: [Interest] = []
    var caughtUp: Date?
    var saved: [String] = []
    var excluded: [String] = []
    var mixIn = true
    var strength = 1
}

@MainActor @Observable final class DiscoveryLibrary {
    static let shared = DiscoveryLibrary()
    private(set) var viewer: String?
    private var file: URL?
    var error: String?
    var prefs = Preferences() {
        didSet {
            guard let file else { return }
            do { try PrivateFiles.write(prefs, at: file) }
            catch { self.error = error.localizedDescription }
        }
    }
    var revision = 0
    func activate(_ did: String?) {
        file = nil
        viewer = did
        start = 0
        let url = PrivateFiles.directory(did).appending(path: "interests.json")
        prefs = PrivateFiles.read(Preferences.self, at: url) ?? Preferences()
        file = url
        error = nil
    }
    func save(_ idea: Interest) {
        if let i = prefs.interests.firstIndex(where: { $0.id == idea.id }) { prefs.interests[i] = idea }
        else { prefs.interests.append(idea) }
        revision += 1
    }
    func toggleSearch(_ query: String) {
        if prefs.saved.contains(query) { prefs.saved.removeAll { $0 == query } }
        else { prefs.saved.insert(query, at: 0) }
    }

    // Each search gets a turn before extra slots go to frequent interests.
    var rotations: [String] {
        guard prefs.mixIn else { return [] }
        return (1...3).flatMap { round in prefs.interests.filter { $0.frequency >= round }.flatMap(\.queries) }
    }
    private var start = 0
    func nextRotation() -> [String] {
        let list = rotations
        guard !list.isEmpty else { return [] }
        let index = start % list.count
        start = index + 1
        return Array(list[index...] + list[..<index])
    }
    func allowed(_ post: PostView, settings: AppSettings, session: SessionStore) -> Bool {
        let policy = ForumVisibility(session.forum?.preferences ?? [])
        return policy.allows(post, settings: settings) && !excluded(post)
    }
    func excluded(_ post: PostView) -> Bool {
        guard !prefs.excluded.isEmpty else { return false }
        return prefs.excluded.contains { $0 == "from:" + post.author.handle || post.text.localizedCaseInsensitiveContains($0) }
    }
}

@MainActor enum DiscoverySearch {
    static func posts(_ query: String, session: SessionStore, settings: AppSettings,
                      sort: String = "latest", url: String? = nil) async throws -> [PostView] {
        let viewer = session.activeDid
        let response = try await session.withAuthRetry { t in
            try await BskyAPI.searchPosts(t, q: query, sort: sort, url: url, limit: 20)
        }
        guard session.activeDid == viewer, !Task.isCancelled else { throw CancellationError() }
        return response.posts.filter { DiscoveryLibrary.shared.allowed($0, settings: settings, session: session) }
    }
}
