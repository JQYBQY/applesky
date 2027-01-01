import Foundation

/// A lead is never a credit. Only a fresh AppView post can supply the account and file.
struct MediaOrigin {
    enum Evidence: String {
        case linked = "From"
        case identical = "Earlier upload"
        case photo = "Similar image"
        case poster = "Similar video preview"
    }
    let post: PostView
    let evidence: Evidence
    let slot: Int

    struct Leads {
        var references: [String] = []
        var candidates: [String] = []
    }

    static func isEarlier(_ other: PostView, than source: PostView) -> Bool {
        guard other.uri != source.uri, other.author.did != source.author.did,
              let a = other.indexedAt.flatMap(parseISODate),
              let b = source.indexedAt.flatMap(parseISODate) else { return false }
        return a < b
    }

    static func exact(_ source: PostView, slot: Int?, candidates: [PostView], references: [String]) -> Self? {
        let slots = MatchKey.mediaSlots(source)
        var best: Self?
        for other in candidates where isEarlier(other, than: source) {
            let keys = MatchKey.mediaKeys(other)
            guard let index = slots.indices.first(where: { i in
                (slot == nil || slot == i) && slots[i].map(keys.contains) == true
            }) else { continue }
            let linked = references.contains(other.uri)
            if let best {
                if (best.evidence == .linked) != linked {
                    if !linked { continue }
                } else if let time = other.indexedAt.flatMap(parseISODate),
                          let bestTime = best.post.indexedAt.flatMap(parseISODate), time >= bestTime { continue }
            }
            best = Self(post: other, evidence: linked ? .linked : .identical, slot: index)
        }
        return best
    }

    /// Use only published words. Never send images, private history, or recognized text.
    static func query(_ text: String) -> String? {
        let words = PostImagePolicy.text(text).lowercased().split(whereSeparator: \.isWhitespace)
            .filter { !$0.contains("@") && !$0.contains("/") }
            .flatMap { $0.split(whereSeparator: { !$0.isLetter && !$0.isNumber }) }
            .filter { $0.count >= 4 && $0.count <= 40 }
            .map { String($0) }
        var unique: [String] = []
        for word in words where !unique.contains(word) { unique.append(word) }
        let terms = unique.sorted { $0.count > $1.count }.prefix(2)
        guard terms.count == 2 || (terms.first?.count ?? 0) >= 8 else { return nil }
        return terms.joined(separator: " ")
    }

    static func references(_ post: PostView) -> [String] {
        [post.record?.embed?.recordUri, post.record?.reply?.parent.uri, post.record?.reply?.root.uri]
            .compactMap { $0 }.filter { raw in
                guard let at = ATUri(raw) else { return false }
                return at.collection == "app.bsky.feed.post" && at.did.hasPrefix("did:") &&
                    at.uri == raw && !at.rkey.isEmpty && raw != post.uri
            }
    }

    // Search the public AppView anonymously, including when the user has never opened a feed.
    // Use the uncached endpoint because the CDN can reject search requests.
    static let search = XRPCTransport(service: URL(string: "https://api.bsky.app")!)

    static func discover(_ source: PostView, slot: Int?, extensive: Bool,
                         transport: XRPCTransport = search) async throws -> Leads {
        var leads = Leads(references: references(source))
        let slots = MatchKey.mediaSlots(source)
        let keys = slots.indices.filter { slot == nil || slot == $0 }.compactMap { slots[$0] }
        guard !keys.isEmpty else { return Leads() }
        let media = PostMedia.source(source.embed)
        let links = PostLinks.urls(in: source)
        var external: String?
        for link in links.prefix(3) {
            if case .needsResolve(let actor, "app.bsky.feed.post", let key) = BskyLink.target(for: link) {
                try Task.checkCancellation()
                let did = actor.hasPrefix("did:") ? actor : try? await BskyAPI.resolveHandle(transport, handle: actor)
                if let did, !key.isEmpty { leads.references.append("at://\(did)/app.bsky.feed.post/\(key)") }
            } else if external == nil { external = link.absoluteString }
        }

        var queries: [[String: String?]] = []
        if let external { queries.append(["q": "*", "url": external]) }
        let features = source.record?.facets?.flatMap(\.features) ?? []
        let author = features.first { $0.type?.hasSuffix("#mention") == true && $0.did != source.author.did }?.did
        let alt = media?.items.enumerated().first { slot == nil || $0.offset == slot }?.element.alt
        let terms = [query(source.text), alt.flatMap(query)].compactMap { $0 }
        if let author, let first = terms.first?.split(separator: " ").first {
            // Narrow the mentioned account by time even when its most recent posts are years newer.
            queries.append(["q": String(first), "author": author, "until": source.indexedAt])
        }
        if let author { queries.append(["q": "*", "author": author]) }
        for q in terms { queries.append(["q": q, "until": source.indexedAt]) }
        if let tag = features.compactMap(\.tag).first { queries.append(["q": "*", "tag": tag]) }

        var seen = Set(leads.references)
        var exact: [String] = []
        var previews: [String] = []
        var failure: Error?
        // A bare wildcard plus 'until' is unsupported. Check actual indexing time locally.
        let limit = extensive ? 4 : (leads.references.isEmpty ? 1 : 0)
        for var params in queries.prefix(limit) {
            try Task.checkCancellation()
            params["limit"] = extensive ? "40" : "16"
            params["sort"] = "latest"
            do {
                let response: BskyAPI.PostSearchResponse = try await transport.get("app.bsky.feed.searchPosts", params: params)
                for post in response.posts where isEarlier(post, than: source) && seen.insert(post.uri).inserted {
                    guard let other = PostMedia.source(post.embed), other.isVideo == media?.isVideo else { continue }
                    if MatchKey.mediaKeys(post).contains(where: keys.contains) {
                        exact.append(post.uri)
                    } else if extensive, previews.count < 6 { previews.append(post.uri) }
                }
                if !exact.isEmpty { break }
            } catch {
                failure = error
                if (error as? XRPCError)?.status == 429 { break }
            }
        }
        try Task.checkCancellation()
        if let failure, leads.references.isEmpty && exact.isEmpty && previews.isEmpty { throw failure }
        leads.candidates = Array((exact + previews).prefix(18))
        return leads
    }

    /// Only compare small previews on this device. Even an identical poster can't verify a clip.
    static func similar(_ source: PostView, slot: Int, candidates: [PostView]) async throws -> Self? {
        guard let media = PostMedia.source(source.embed), let ref = media.preview(at: slot) else { return nil }
        var previews: [(PostView, URL)] = []
        for other in candidates where isEarlier(other, than: source) {
            guard let otherMedia = PostMedia.source(other.embed), otherMedia.isVideo == media.isVideo else { continue }
            for index in 0..<4 where previews.count < 8 {
                if let url = otherMedia.preview(at: index) { previews.append((other, url)) }
            }
        }
        guard !previews.isEmpty else { return nil }
        let results = try await VisualRanker.rank(reference: ref, candidates: previews.map(\.1)) { url in
            await ImageLoader.shared.image(for: url, targetWidth: 160)?.cgImage
        }
        guard let first = results.first, first.distance <= 0.15 else { return nil }
        return Self(post: previews[first.index].0, evidence: media.isVideo ? .poster : .photo, slot: slot)
    }
}
