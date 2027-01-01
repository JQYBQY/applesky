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

    static func mediaKeys(_ post: PostView) -> [Self] {
        mediaSlots(post).compactMap { $0 }
    }

    /// Keep gallery positions stable even when a record contains a malformed blob.
    static func mediaSlots(_ post: PostView) -> [Self?] {
        guard let media = post.record?.embed?.media else { return [] }
        func valid(_ blob: RawEmbed.Blob?) -> String? {
            guard let cid = blob?.ref?.link, cid.hasPrefix("bafkrei"), cid.utf8.count == 59,
                  cid.utf8.allSatisfy({ (97...122).contains($0) || (50...55).contains($0) }) else { return nil }
            return cid
        }
        if let video = media.video { return [valid(video).map(Self.video)] }
        return (media.images ?? media.items ?? []).map { valid($0.image).map(Self.image) }
    }

    /// Count prose in ASCII captions without splitting every line into words.
    /// Only normalize whitespace if this caption will actually enter the index.
    /// Return false for Unicode so Character determines its word boundaries.
    private static func appendPlainCaption(_ text: String, to keys: inout [Self]) -> Bool {
        var normalize = false
        var letters = 0
        var wordLetters = 0
        var space = true
        var excluded = false
        var previous: UInt8 = 0
        var beforePrevious: UInt8 = 0
        for byte in text.utf8 {
            switch byte {
            case 65...90, 97...122: wordLetters += 1
            case 9...13, 32:
                if space || byte != 32 { normalize = true }
                if !excluded { letters += wordLetters }
                wordLetters = 0
                excluded = false
            case UInt8(ascii: "#"), UInt8(ascii: "@"):
                if space { excluded = true }
            case UInt8(ascii: "/"):
                if beforePrevious == UInt8(ascii: ":") && previous == UInt8(ascii: "/") { excluded = true }
            case 0...8, 14...31, 127...255: return false
            default: break
            }
            space = byte == 32 || (9...13).contains(byte)
            beforePrevious = previous
            previous = byte
        }
        if !excluded { letters += wordLetters }
        guard letters >= 32 else { return true }
        if normalize || space {
            var bytes = [UInt8]()
            bytes.reserveCapacity(text.utf8.count)
            for byte in text.utf8 {
                if byte == 32 || (9...13).contains(byte) {
                    if !bytes.isEmpty && bytes.last != 32 { bytes.append(32) }
                } else { bytes.append(byte) }
            }
            if bytes.last == 32 { bytes.removeLast() }
            keys.append(.text(String(decoding: bytes, as: UTF8.self)))
        } else {
            keys.append(.text(text))
        }
        return true
    }

    static func keys(_ post: PostView) -> [Self] {
        var keys = mediaKeys(post)
        // A shorter string cannot contain 32 letters, even in UTF-8.
        let text = post.text
        guard text.utf8.count >= 32 else { return keys }
        if appendPlainCaption(text, to: &keys) { return keys }
        // Short multilingual captions can clear the byte check but still
        // have fewer than 32 letters. Each scalar occupies at most four bytes.
        guard text.utf8.count >= 128 || text.unicodeScalars.count >= 32 else { return keys }
        let words = text.split(whereSeparator: \.isWhitespace)
        var letters = 0
        prose: for word in words where !word.hasPrefix("#") && !word.hasPrefix("@") && !(word.utf8.contains(UInt8(ascii: ":")) && word.contains("://")) {
            for ch in word where ch.isLetter {
                letters += 1
                if letters == 32 {
                    keys.append(.text(words.joined(separator: " ")))
                    break prose
                }
            }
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

/// Observe one lookup at a time. A translation or a match for one post
/// should not invalidate every other card that read the same dictionary.
@Observable
final class PostLookup<Key: Hashable, Value> {
    @ObservationIgnored private(set) var storage: [Key: Value]

    init(_ values: [Key: Value] = [:]) { storage = values }

    func update(_ key: Key, _ body: (inout Value?) -> Void) {
        withMutation(keyPath: \.[key]) { body(&storage[key]) }
    }

    subscript(key: Key) -> Value? {
        get {
            access(keyPath: \.[key])
            return storage[key]
        }
        set {
            withMutation(keyPath: \.[key]) { storage[key] = newValue }
        }
    }
}

/// A bounded, in-memory index for one account. No uploads or per-card lookups.
@MainActor @Observable
final class PostMatchIndex {
    private final class Entry {
        let post: PostView
        let time: Date
        let keys: [MatchKey]

        init(post: PostView, time: Date, keys: [MatchKey]) {
            self.post = post
            self.time = time
            self.keys = keys
        }
    }
    private let limit: Int
    // Hold references to the same immutable entries in each bucket. A card
    // observes one bucket, without registering every matching URI separately.
    private let byKey = PostLookup<MatchKey, [String: Entry]>()
    private let entries = PostLookup<String, Entry>()
    // Sliding the head is constant time. Periodically release the old prefix.
    private var order: ArraySlice<String> = []

    init(limit: Int = 500) { self.limit = max(1, limit) }

    private var excludedAuthors: Set<String> = []

    func exclude(author: String) {
        guard excludedAuthors.insert(author).inserted else { return }
        for uri in order where entries[uri]?.post.author.did == author { remove(uri) }
    }

    func eligible(_ post: PostView) -> Bool {
        !excludedAuthors.contains(post.author.did) && PostImagePolicy.allows(post) && !ContentLabels.isNsfw(post)
            && !InteractionStore.shared.isHidden(post.uri)
    }

    func canFindRelated(_ post: PostView) -> Bool {
        eligible(post) && (PostMedia.source(post.embed) != nil || !MatchKey.keys(post).isEmpty)
    }

    func remember(_ post: PostView) {
        if post.author.viewer?.muted == true || post.author.viewer?.blocking != nil || post.author.viewer?.blockedBy == true {
            exclude(author: post.author.did)
            return
        }
        // Page reconciliation usually indexed this exact immutable snapshot
        // before SwiftUI mounted the card. No observed lookup is needed to write.
        let old = entries.storage[post.uri]
        if let old, old.post.sharesStorage(with: post), !InteractionStore.shared.isHidden(post.uri) { return }
        if !eligible(post) {
            remove(post.uri)
            return
        }
        let unchanged = old?.post.cid == post.cid && old?.post.author.handle == post.author.handle
        if unchanged && old?.post.indexedAt == post.indexedAt { return }
        let keys = unchanged ? old?.keys ?? [] : MatchKey.keys(post)
        guard !keys.isEmpty, let date = post.indexedAt.flatMap(parseISODate) else {
            if old != nil { remove(post.uri) }
            return
        }
        if unchanged && old?.time == date { return }
        if old != nil { remove(post.uri) }
        let entry = Entry(post: post, time: date, keys: keys)
        entries[post.uri] = entry
        order.append(post.uri)
        for key in keys {
            byKey.update(key) { members in
                if members == nil { members = [:] }
                members?[post.uri] = entry
            }
        }
        if order.count > limit, let oldest = order.first { remove(oldest) }
    }

    func remove(_ uri: String) {
        guard let old = entries.storage[uri] else { return }
        entries[uri] = nil
        if order.first == uri {
            order.removeFirst()
            if order.startIndex >= limit { order = ArraySlice(Array(order)) }
        } else { order.removeAll { $0 == uri } }
        for key in old.keys {
            byKey.update(key) { members in
                members?[uri] = nil
                if members?.isEmpty == true { members = nil }
            }
        }
    }

    func earlier(than post: PostView, firstOnly: Bool = false) -> [EarlierMatch] {
        guard eligible(post) else { return [] }
        let cached = entries[post.uri].flatMap { $0.post.cid == post.cid && $0.post.indexedAt == post.indexedAt ? $0 : nil }
        let keys = cached?.keys ?? MatchKey.keys(post)
        guard !keys.isEmpty, let date = cached?.time ?? post.indexedAt.flatMap(parseISODate) else { return [] }
        var seen = Set<String>()
        var results: [EarlierMatch] = []
        for key in keys {
            guard let candidates = byKey[key] else { continue }
            var earliest: Entry?
            for (uri, candidate) in candidates where uri != post.uri && candidate.time < date {
                if let earliest, (candidate.time, uri) >= (earliest.time, earliest.post.uri) { continue }
                if eligible(candidate.post) { earliest = candidate }
            }
            guard let earliest, seen.insert(earliest.post.uri).inserted else { continue }
            results.append(EarlierMatch(key: key, earlier: earliest.post))
            if firstOnly { break }
        }
        return results
    }

    var recent: [PostView] {
        order.reversed().compactMap { uri in
            guard let entry = entries[uri], eligible(entry.post) else { return nil }
            return entry.post
        }
    }
}
