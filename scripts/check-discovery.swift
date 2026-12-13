import Foundation

/// Run on macOS against either a local generator output or the published catalog.
@main
struct CheckDiscovery {
    struct Feed: Decodable { let feed: [FeedViewPost] }
    struct Posts: Decodable { let posts: [PostView] }
    struct Profiles: Decodable { let profiles: [ProfileViewBasic] }

    static func load<T: Decodable>(_ method: String, key: String, ids: [String]) async throws -> T {
        var parts = URLComponents(string: "https://public.api.bsky.app/xrpc/app.bsky.\(method)")!
        parts.queryItems = ids.map { URLQueryItem(name: key, value: $0) }
        let (data, _) = try await URLSession.shared.data(from: parts.url!)
        return try JSONDecoder().decode(T.self, from: data)
    }

    static func main() async throws {
        let now = Date().timeIntervalSince1970
        let catalog: DiscoveryCatalog
        if let file = CommandLine.arguments.dropFirst().first {
            let data = try Data(contentsOf: URL(fileURLWithPath: file))
            guard let local = DiscoveryCatalog.parse(data, now: now) else { fatalError("Invalid catalog") }
            catalog = local
            precondition(local.artists == DiscoveryCatalog.bundledArtists)
            let did = DiscoveryCatalog.bundledArtists[0]
            let url = URL(string: "https://public.api.bsky.app/xrpc/app.bsky.feed.getAuthorFeed?actor=\(did)&filter=posts_with_media&limit=10")!
            let (feedData, _) = try await URLSession.shared.data(from: url)
            let fallback = try JSONDecoder().decode(Feed.self, from: feedData)
            print("Bundled fallback decoded \(fallback.feed.count) posts")
            precondition(DiscoveryCatalog.parse(data, now: now + 90000) == nil)
            precondition(DiscoveryCatalog.parse(data, now: local.generatedAt - 301) == nil)
            var json = try JSONSerialization.jsonObject(with: data) as! [String: Any]
            for bad in [["https://example.com"], [local.posts[0], local.posts[0]], []] {
                json["posts"] = bad
                let invalid = try JSONSerialization.data(withJSONObject: json)
                precondition(DiscoveryCatalog.parse(invalid, now: now) == nil)
            }
        } else {
            guard let live = await DiscoveryService.shared.catalog() else { fatalError("No live catalog") }
            catalog = live
        }
        let artists = Array(catalog.artists.prefix(10))
        let profiles: Profiles = try await load("actor.getProfiles", key: "actors", ids: artists)
        precondition(!profiles.profiles.isEmpty && profiles.profiles.allSatisfy { artists.contains($0.did) })
        var count = 0
        for offset in stride(from: 0, to: catalog.posts.count, by: 25) {
            let ids = Array(catalog.posts.dropFirst(offset).prefix(25))
            let result: Posts = try await load("feed.getPosts", key: "uris", ids: ids)
            precondition(!result.posts.isEmpty && result.posts.allSatisfy { ids.contains($0.uri) })
            count += result.posts.count
        }
        print("Decoded \(profiles.profiles.count) profiles and \(count)/\(catalog.posts.count) posts for \(catalog.artists.count) artists")
    }
}
