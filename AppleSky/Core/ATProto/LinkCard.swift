import Foundation

/// Builds `app.bsky.embed.external` cards for links in a post.
///
/// Metadata comes from the page's own Open Graph tags — fetched and parsed here rather than
/// through a third-party unfurling service, so composing a post doesn't tell anyone but the
/// site itself what you're linking to. Bluesky's CardyB is the fallback for pages that refuse
/// a plain fetch (Cloudflare interstitials, JS-only sites).
struct LinkCard: Identifiable, Hashable, Sendable {
    var id: String { uri }
    var uri: String
    var title: String
    var description: String
    var thumbURL: URL?
    /// Downloaded thumbnail bytes, uploaded as a blob at post time.
    var thumbData: Data?

    var host: String { URL(string: uri)?.host()?.replacingOccurrences(of: "www.", with: "") ?? uri }
}

enum LinkCardFetcher {
    private static let session: URLSession = {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 12
        cfg.httpAdditionalHeaders = [
            // Plain URLSession gets served junk by a lot of sites; ask like a browser.
            "User-Agent": "Mozilla/5.0 (iPhone; CPU iPhone OS 26_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/26.0 Mobile Safari/605.1.15",
            "Accept": "text/html,application/xhtml+xml",
        ]
        return URLSession(configuration: cfg)
    }()

    static func card(for url: URL) async -> LinkCard? {
        var found = await openGraphCard(for: url)
        if found == nil { found = await cardyBCard(for: url) }
        guard var built = found else { return nil }
        if built.title.isEmpty { built.title = url.host() ?? url.absoluteString }
        if let thumb = built.thumbURL { built.thumbData = await thumbnail(from: thumb) }
        return built
    }

    // MARK: Open Graph

    private static func openGraphCard(for url: URL) async -> LinkCard? {
        guard let (data, resp) = try? await session.data(from: url),
              let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode),
              let html = decodeHTML(data) else { return nil }

        let title = meta(html, "og:title") ?? meta(html, "twitter:title") ?? titleTag(html) ?? ""
        let desc = meta(html, "og:description") ?? meta(html, "twitter:description")
            ?? meta(html, "description") ?? ""
        let image = meta(html, "og:image") ?? meta(html, "twitter:image")
        guard !title.isEmpty || !desc.isEmpty else { return nil }

        let base = (resp.url ?? url)
        return LinkCard(uri: url.absoluteString,
                        title: unescape(title), description: unescape(desc),
                        thumbURL: image.flatMap { URL(string: $0, relativeTo: base)?.absoluteURL })
    }

    /// HTML is usually UTF-8; older pages are Latin-1 and would otherwise come back nil.
    private static func decodeHTML(_ data: Data) -> String? {
        String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1)
    }

    /// Matches `<meta property="og:title" content="…">` in either attribute order.
    private static func meta(_ html: String, _ name: String) -> String? {
        let n = NSRegularExpression.escapedPattern(for: name)
        let patterns = [
            "<meta[^>]+(?:property|name)\\s*=\\s*[\"']\(n)[\"'][^>]+content\\s*=\\s*[\"']([^\"']*)[\"']",
            "<meta[^>]+content\\s*=\\s*[\"']([^\"']*)[\"'][^>]+(?:property|name)\\s*=\\s*[\"']\(n)[\"']",
        ]
        for p in patterns {
            guard let re = try? NSRegularExpression(pattern: p, options: [.caseInsensitive, .dotMatchesLineSeparators]),
                  let m = re.firstMatch(in: html, range: NSRange(html.startIndex..., in: html)),
                  let r = Range(m.range(at: 1), in: html) else { continue }
            let value = String(html[r]).trimmingCharacters(in: .whitespacesAndNewlines)
            if !value.isEmpty { return value }
        }
        return nil
    }

    private static func titleTag(_ html: String) -> String? {
        guard let re = try? NSRegularExpression(pattern: "<title[^>]*>(.*?)</title>",
                                                options: [.caseInsensitive, .dotMatchesLineSeparators]),
              let m = re.firstMatch(in: html, range: NSRange(html.startIndex..., in: html)),
              let r = Range(m.range(at: 1), in: html) else { return nil }
        return String(html[r]).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Minimal entity decoding — enough for the handful that show up in titles.
    private static func unescape(_ s: String) -> String {
        var out = s
        let map = ["&amp;": "&", "&lt;": "<", "&gt;": ">", "&quot;": "\"", "&#39;": "'",
                   "&apos;": "'", "&nbsp;": " ", "&mdash;": "—", "&ndash;": "–", "&hellip;": "…"]
        for (k, v) in map { out = out.replacingOccurrences(of: k, with: v) }
        return out.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: Fallback

    private struct CardyBResponse: Decodable {
        var error: String?
        var title: String?
        var description: String?
        var image: String?
    }

    private static func cardyBCard(for url: URL) async -> LinkCard? {
        var comps = URLComponents(string: "https://cardyb.bsky.app/v1/extract")!
        comps.queryItems = [URLQueryItem(name: "url", value: url.absoluteString)]
        guard let endpoint = comps.url,
              let (data, _) = try? await URLSession.shared.data(from: endpoint),
              let r = try? JSONDecoder().decode(CardyBResponse.self, from: data),
              (r.error ?? "").isEmpty else { return nil }
        let title = r.title ?? ""
        let desc = r.description ?? ""
        guard !title.isEmpty || !desc.isEmpty else { return nil }
        return LinkCard(uri: url.absoluteString, title: title, description: desc,
                        thumbURL: r.image.flatMap(URL.init(string:)))
    }

    /// Card thumbnails share the same blob limit as post images, and the same encoder.
    private static func thumbnail(from url: URL) async -> Data? {
        guard let (data, _) = try? await URLSession.shared.data(from: url) else { return nil }
        return UploadEncoder.image(from: data, maxSide: 1200)?.data
    }
}
