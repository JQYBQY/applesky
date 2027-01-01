import Foundation

/// Turns a Bluesky web URL or an `applesky://` link into somewhere in the app.
///
/// Two limits worth knowing, both external:
///
/// - iOS only lets an app claim domains it can prove it owns, so a `bsky.app` link tapped in
///   Messages or Safari cannot open AppleSky — that's Bluesky's domain, not ours. What this
///   does cover is every bsky.app link *inside* the app (post text, profile bios, the in-app
///   browser, anything pasted in), so links that used to bounce out to Safari now land on the
///   right native screen.
/// - `at://` URIs cannot be delivered as URLs at all: a DID's colons are illegal in an
///   authority, and `URL(string:)` returns nil for them. Other apps hand us a record through
///   `applesky://open?uri=<percent-encoded at-uri>`, which `atTarget` parses from the string.
enum BskyLink {
    /// Resolved lazily: post and list URLs name their author by handle, and a Destination
    /// needs the DID, so some links take a round trip to resolve.
    enum Target: Equatable {
        case ready(Destination)
        /// `at://<handle-or-did>/<collection>/<rkey>` still needing a handle→DID resolve.
        case needsResolve(actor: String, collection: String, rkey: String)
    }

    /// Search accepts a whole post link, leaving prose and unrelated URLs as queries.
    /// Route a canonical URL so share parameters never reach search or the browser fallback.
    static func postURL(in text: String) -> URL? {
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard value.contains("/"), !value.contains(where: \.isWhitespace) else { return nil }
        let actor: String, key: String
        if let at = ATUri(value), at.uri == value, at.collection == "app.bsky.feed.post" {
            (actor, key) = (at.did, at.rkey)
        } else {
            let raw = value.hasPrefix("bsky.app/") || value.hasPrefix("www.bsky.app/") ? "https://" + value : value
            guard let url = URL(string: raw), url.user == nil, url.password == nil, url.port == nil,
                  url.pathComponents.filter({ $0 != "/" }).count == 4,
                  case .needsResolve(let name, "app.bsky.feed.post", let id) = target(for: url) else { return nil }
            (actor, key) = (name, id)
        }
        guard BskyAPI.validHost(actor) || (try? BskyAPI.documentURL(actor)) != nil,
              key != ".", key != "..",
              key.range(of: #"^[a-zA-Z0-9._~:-]{1,512}$"#, options: .regularExpression) != nil else { return nil }
        return URL(string: "https://bsky.app/profile/\(actor)/post/\(key)")
    }

    static func target(for url: URL) -> Target? {
        switch url.scheme?.lowercased() {
        case "http", "https":
            guard let host = url.host()?.lowercased(),
                  host == "bsky.app" || host == "www.bsky.app" || host == "staging.bsky.app" else { return nil }
            return webTarget(path: url.pathComponents.filter { $0 != "/" })
        // Note there is deliberately no `case "at"`. `URL(string: "at://did:plc:…/…")`
        // returns nil — a DID's colons are illegal in an authority under RFC 3986, and
        // Foundation's parser refuses it even with `encodingInvalidCharacters`. iOS
        // therefore can never hand us an at:// URL, so registering the scheme would be
        // theatre. `applesky://open?uri=<percent-encoded at-uri>` is the way in.
        case "applesky":
            guard let host = url.host() else { return nil }
            let rest = url.pathComponents.filter { $0 != "/" }
            switch host {
            case "profile": return rest.first.map { .ready(.profile(actor: $0)) }
            case "tag": return rest.first.map { .ready(.tag($0)) }
            // `applesky://open?uri=<at-uri>` takes any record we know how to show. A bare
            // at:// URL can't always survive being passed between apps — the authority holds
            // colons — so this is the form to hand us one.
            case "open":
                guard let raw = URLComponents(url: url, resolvingAgainstBaseURL: false)?
                    .queryItems?.first(where: { $0.name == "uri" })?.value else { return nil }
                return atTarget(raw)
            case "compose": return nil
            default: return nil
            }
        default:
            return nil
        }
    }

    /// bsky.app URL shapes AppleSky knows how to open.
    private static func webTarget(path: [String]) -> Target? {
        switch path.first {
        case "profile":
            guard path.count >= 2 else { return nil }
            let actor = path[1]
            guard path.count >= 4 else { return .ready(.profile(actor: actor)) }
            switch path[2] {
            case "post": return .needsResolve(actor: actor, collection: "app.bsky.feed.post", rkey: path[3])
            case "lists": return .needsResolve(actor: actor, collection: "app.bsky.graph.list", rkey: path[3])
            case "feed": return .needsResolve(actor: actor, collection: "app.bsky.feed.generator", rkey: path[3])
            default: return .ready(.profile(actor: actor))
            }
        case "starter-pack", "start":
            // /starter-pack/<actor>/<rkey> and the /start/<actor>/<rkey> share link.
            guard path.count >= 3 else { return nil }
            return .needsResolve(actor: path[1], collection: "app.bsky.graph.starterpack", rkey: path[2])
        case "hashtag":
            guard path.count >= 2 else { return nil }
            return .ready(.tag(path[1].removingPercentEncoding ?? path[1]))
        case "search":
            return nil
        default:
            return nil
        }
    }

    private static func atTarget(_ uri: String) -> Target? {
        guard uri.hasPrefix("at://") else { return nil }
        let parts = uri.dropFirst(5).split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard let authority = parts.first, !authority.isEmpty else { return nil }
        guard parts.count >= 3 else { return .ready(.profile(actor: authority)) }
        return .needsResolve(actor: authority, collection: parts[1], rkey: parts[2])
    }

    /// Maps a resolved DID + collection to the screen that shows that record.
    static func destination(did: String, collection: String, rkey: String) -> Destination? {
        let uri = "at://\(did)/\(collection)/\(rkey)"
        switch collection {
        case "app.bsky.feed.post": return .post(uri: uri)
        case "app.bsky.graph.list": return .list(uri: uri)
        case "app.bsky.feed.generator": return .feed(uri: uri)
        case "app.bsky.graph.starterpack": return .starterPack(uri: uri)
        case "app.purplesky.collection": return .board(did: did, rkey: rkey)
        default: return nil
        }
    }

    /// True for links this app would rather open itself than hand to a browser.
    static func handles(_ url: URL) -> Bool { target(for: url) != nil }
}
