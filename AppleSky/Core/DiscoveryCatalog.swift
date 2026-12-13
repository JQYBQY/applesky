import Foundation

/// Public references only. Post text, labels and media always come from AppView.
struct DiscoveryCatalog: Decodable, Sendable {
    let version: Int
    let generatedAt: TimeInterval
    let artists: [String]
    let posts: [String]

    static let bundledArtists: [String] = {
        struct Artist: Decodable { let did: String }
        guard let url = Bundle.main.url(forResource: "GuestArtists", withExtension: "json"),
              let data = try? Data(contentsOf: url),
              let rows = try? JSONDecoder().decode([Artist].self, from: data) else { return [] }
        return rows.map(\.did)
    }()

    func isFresh(at now: TimeInterval) -> Bool {
        (-300...86400).contains(now - generatedAt)
    }

    static func parse(_ data: Data, now: TimeInterval) -> Self? {
        guard data.count <= 96 * 1024,
              let value = try? JSONDecoder().decode(Self.self, from: data),
              value.version == 1, value.isFresh(at: now),
              (1...60).contains(value.artists.count), (1...600).contains(value.posts.count),
              Set(value.artists).count == value.artists.count,
              Set(value.posts).count == value.posts.count,
              value.artists.allSatisfy({ $0.wholeMatch(of: /did:plc:[a-z2-7]{24}/) != nil })
        else { return nil }
        let artists = Set(value.artists)
        for uri in value.posts {
            guard let match = uri.wholeMatch(of: /at:\/\/(did:plc:[a-z2-7]{24})\/app\.bsky\.feed\.post\/[a-z0-9_-]{1,64}/),
                  artists.contains(String(match.1)) else { return nil }
        }
        return value
    }
}

actor DiscoveryService {
    static let shared = DiscoveryService()
    private static let url = URL(string: "https://raw.githubusercontent.com/JQYBQY/applesky/discovery/v1.json")!
    private var cached: DiscoveryCatalog?
    private var retryAfter = Date.distantPast
    private var pending: Task<DiscoveryCatalog?, Never>?

    func catalog() async -> DiscoveryCatalog? {
        if let pending { return await pending.value }
        if cached?.isFresh(at: Date().timeIntervalSince1970) == false { cached = nil }
        if Date() < retryAfter { return cached }
        let previous = cached
        let request = Task<DiscoveryCatalog?, Never> {
            let session = URLSession(configuration: .ephemeral)
            defer { session.finishTasksAndInvalidate() }
            let request = URLRequest(url: Self.url, timeoutInterval: 3)
            guard let (data, response) = try? await session.data(for: request),
                  (response as? HTTPURLResponse)?.statusCode == 200 else { return nil }
            return DiscoveryCatalog.parse(data, now: Date().timeIntervalSince1970)
        }
        pending = request
        let fresh = await request.value
        pending = nil
        retryAfter = Date().addingTimeInterval(fresh == nil ? 60 : 900)
        cached = fresh ?? previous
        return cached
    }
}
