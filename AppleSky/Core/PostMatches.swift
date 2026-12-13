import Foundation
import Observation

/// Compare record content, never captions of link cards, quoted media, or thumbnail URLs.
enum MatchKey: Hashable {
    case image(String), video(String), text(String)

    var title: String {
        switch self {
        case .image: "Same image"
        case .video: "Same video"
        case .text: "Same text"
        }
    }

    static func keys(_ post: PostView) -> [Self] {
        var keys: [Self] = []
        if let media = post.record?.embed?.media {
            // SHA-256 raw blob CIDs. Don't let legacy placeholders match each other.
            func valid(_ cid: String) -> Bool {
                cid.hasPrefix("bafkrei") && cid.utf8.count == 59 &&
                cid.utf8.allSatisfy { (97...122).contains($0) || (50...55).contains($0) }
            }
            for image in media.images ?? media.items ?? [] {
                if let cid = image.image?.ref?.link, valid(cid) { keys.append(.image(cid)) }
            }
            if let cid = media.video?.ref?.link, valid(cid) { keys.append(.video(cid)) }
        }
        let words = post.text.split(whereSeparator: \.isWhitespace)
        let prose = words.filter { !$0.contains("://") && !$0.hasPrefix("#") && !$0.hasPrefix("@") }
        if prose.reduce(0, { $0 + $1.filter(\.isLetter).count }) >= 32 {
            keys.append(.text(words.joined(separator: " ")))
        }
        return keys
    }
}

struct EarlierMatch {
    let key: MatchKey
    let earlier: PostView

    func attribution(in post: PostView) -> String {
        if post.author.did == earlier.author.did { return "Same account" }
        if post.record?.embed?.recordUri == earlier.uri || post.record?.reply?.parent.uri == earlier.uri ||
            post.record?.reply?.root.uri == earlier.uri { return "Earlier post linked" }
        let author = earlier.author
        let id = earlier.uri.split(separator: "/").last.map(String.init) ?? ""
        for feature in post.record?.facets?.flatMap(\.features) ?? [] {
            if feature.type?.hasSuffix("#mention") == true && feature.did == author.did {
                return "Author mentioned"
            }
            if let raw = feature.uri, let link = URL(string: raw), link.host()?.lowercased() == "bsky.app" {
                let parts = link.pathComponents
                if parts.count >= 3, parts[1] == "profile",
                   [author.did, author.handle].contains(parts[2]) {
                    if parts.count == 5, parts[3] == "post", parts[4] == id { return "Earlier post linked" }
                    if parts.count == 3 { return "Profile linked" }
                }
            }
        }
        if post.text.lowercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber && !"@.-".contains($0) })
            .contains(where: { $0.trimmingCharacters(in: CharacterSet(charactersIn: ".")) == "@" + author.handle.lowercased() }) {
            return "Handle in text"
        }
        return "No direct tag or post link found"
    }
}

/// A bounded, in-memory index for one account. No uploads or per-card lookups.
@MainActor @Observable
final class PostMatchIndex {
    private struct Entry {
        let post: PostView
        let time: Date
        let keys: [MatchKey]
    }
    private let limit: Int
    private var byKey: [MatchKey: Set<String>] = [:]
    private var entries: [String: Entry] = [:]
    private var order: [String] = []

    init(limit: Int = 500) { self.limit = max(1, limit) }

    private var excludedAuthors: Set<String> = []

    func exclude(author: String) {
        excludedAuthors.insert(author)
        for uri in order where entries[uri]?.post.author.did == author { remove(uri) }
    }

    func eligible(_ post: PostView) -> Bool {
        !excludedAuthors.contains(post.author.did) && PostImagePolicy.allows(post) && !ContentLabels.isNsfw(post)
            && !InteractionStore.shared.isHidden(post.uri)
    }

    func remember(_ post: PostView) {
        if post.author.viewer?.muted == true || post.author.viewer?.blocking != nil || post.author.viewer?.blockedBy == true {
            exclude(author: post.author.did)
            return
        }
        if !eligible(post) {
            remove(post.uri)
            return
        }
        guard let date = post.indexedAt.flatMap(parseISODate) else { remove(post.uri); return }
        if let old = entries[post.uri], old.post.cid == post.cid, old.post.author.handle == post.author.handle,
           old.time == date { return }
        remove(post.uri)
        let keys = MatchKey.keys(post)
        guard !keys.isEmpty else { return }
        entries[post.uri] = Entry(post: post, time: date, keys: keys)
        order.append(post.uri)
        for key in keys { byKey[key, default: []].insert(post.uri) }
        if order.count > limit, let oldest = order.first { remove(oldest) }
    }

    func remove(_ uri: String) {
        guard let old = entries.removeValue(forKey: uri) else { return }
        order.removeAll { $0 == uri }
        for key in old.keys {
            byKey[key]?.remove(uri)
            if byKey[key]?.isEmpty == true { byKey[key] = nil }
        }
    }

    func earlier(than post: PostView) -> [EarlierMatch] {
        guard eligible(post) else { return [] }
        let cached = entries[post.uri].flatMap { $0.post.cid == post.cid && $0.post.indexedAt == post.indexedAt ? $0 : nil }
        guard let date = cached?.time ?? post.indexedAt.flatMap(parseISODate) else { return [] }
        var seen = Set<String>()
        return (cached?.keys ?? MatchKey.keys(post)).compactMap { key in
            guard let candidates = byKey[key],
                  let earliest = candidates.compactMap({ entries[$0] })
                    .filter({ $0.time < date && $0.post.uri != post.uri && eligible($0.post) })
                    .min(by: { ($0.time, $0.post.uri) < ($1.time, $1.post.uri) }),
                  seen.insert(earliest.post.uri).inserted else { return nil }
            return EarlierMatch(key: key, earlier: earliest.post)
        }
    }

    var recent: [PostView] { order.reversed().compactMap { entries[$0]?.post }.filter { eligible($0) } }
}
