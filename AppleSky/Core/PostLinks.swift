import Foundation

/// Links carried by a post (external embeds + rich-text link facets), and helpers for
/// "same link elsewhere" search and off-network reverse image lookup.
enum PostLinks {
    /// Distinct http(s) URLs on the post, embeds first, then facets.
    static func urls(in post: PostView) -> [URL] {
        var seen = Set<String>()
        var out: [URL] = []
        func add(_ raw: String?) {
            guard let raw, let url = URL(string: raw), let key = normalizeKey(url) else { return }
            guard seen.insert(key).inserted else { return }
            out.append(url)
        }
        add(post.embed?.external?.uri)
        add(post.embed?.media?.external?.uri)
        for facet in post.record?.facets ?? [] {
            for feature in facet.features where feature.type?.contains("link") == true {
                add(feature.uri)
            }
        }
        return out
    }

    /// Primary URL for "posts with this link" — prefer the card embed when present.
    static func primaryURL(in post: PostView) -> URL? {
        urls(in: post).first
    }

    /// Strip common tracking junk so search matches more copies of the same page.
    static func canonical(_ url: URL) -> URL {
        guard var comps = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return url }
        comps.fragment = nil
        let dropPrefixes = ["utm_", "fbclid", "gclid", "mc_", "igshid", "si"]
        let dropExact: Set<String> = ["ref", "ref_src", "ref_url", "s", "t"]
        if let items = comps.queryItems, !items.isEmpty {
            let kept = items.filter { item in
                let name = item.name.lowercased()
                if dropExact.contains(name) { return false }
                return !dropPrefixes.contains { name.hasPrefix($0) }
            }
            comps.queryItems = kept.isEmpty ? nil : kept
        }
        if comps.scheme?.lowercased() == "http" { comps.scheme = "https" }
        if let host = comps.host?.lowercased() {
            comps.host = host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
        }
        return comps.url ?? url
    }

    /// Stable key used to de-dupe URLs on one post.
    static func normalizeKey(_ url: URL) -> String? {
        let c = canonical(url)
        guard let scheme = c.scheme?.lowercased(), scheme == "http" || scheme == "https" else { return nil }
        var s = c.absoluteString
        while s.hasSuffix("/") { s.removeLast() }
        return s.lowercased()
    }

    /// Public CDN / fullsize image URLs suitable for reverse-image search by URL.
    static func reverseImageCandidates(in post: PostView) -> [URL] {
        guard let media = PostMedia.from(post) else { return [] }
        return media.items.compactMap { item in
            if item.isVideo { return item.thumbURL }
            return item.fullURL ?? item.thumbURL
        }
    }

    /// Google Lens / TinEye / Yandex deep links for a publicly reachable image URL.
    static func reverseSearchDestinations(for imageURL: URL) -> [(title: String, url: URL)] {
        let encoded = imageURL.absoluteString.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? imageURL.absoluteString
        return [
            ("Google Lens", URL(string: "https://lens.google.com/uploadbyurl?url=\(encoded)")!),
            ("TinEye", URL(string: "https://tineye.com/search?url=\(encoded)")!),
            ("Yandex", URL(string: "https://yandex.com/images/search?rpt=imageview&url=\(encoded)")!),
        ]
    }
}
