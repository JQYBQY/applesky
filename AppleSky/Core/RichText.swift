import Foundation
import Synchronization
import SwiftUI

/// One rendered value per mounted post view. A translated string needs its
/// own detected facets. Byte equality matters because offsets are UTF-8.
final class PostTextRenderCache {
    private var last: (text: String, facets: [Facet]?, translated: Bool, value: AttributedString)?

    func value(text: String, facets: [Facet]?, translated: Bool) -> AttributedString {
        if let last, last.translated == translated, last.facets == facets,
           last.text.utf8.elementsEqual(text.utf8) { return last.value }
        let resolved = translated ? RichText.localFacets(in: text) : facets
        let value = RichText.attributed(text: text, facets: resolved)
        last = (text, facets, translated, value)
        return value
    }
}

/// Rich text rendering + facet detection for the AT Protocol.
enum RichText {

    /// Deep-link scheme routed inside the app (mentions, tags).
    static let mentionScheme = "applesky-mention"
    static let tagScheme = "applesky-tag"

    /// Build an AttributedString from post text + facets (byte offsets are UTF-8).
    static func attributed(text: String, facets: [Facet]?) -> AttributedString {
        var out = AttributedString(text)
        let bytes = text.utf8
        // Only run mention detection if a literal @ remains outside the links
        // supplied by the server. The facets and this cursor are both byte-based.
        var unlinked = bytes.firstIndex(of: UInt8(ascii: "@"))
        let facets = facets ?? []
        let ordered = facets.count < 2 ? facets : facets.sorted { $0.index.byteStart < $1.index.byteStart }
        for facet in ordered {
            guard facet.index.byteStart >= 0, facet.index.byteEnd <= bytes.count,
                  facet.index.byteStart < facet.index.byteEnd,
                  let start = bytes.index(bytes.startIndex, offsetBy: facet.index.byteStart).samePosition(in: text.unicodeScalars),
                  let end = bytes.index(bytes.startIndex, offsetBy: facet.index.byteEnd).samePosition(in: text.unicodeScalars),
                  let lower = AttributedString.Index(start, within: out),
                  let upper = AttributedString.Index(end, within: out) else { continue }
            // The wire offsets identify the exact occurrence, even for repeated labels.
            let range = lower..<upper
            for f in facet.features {
                var link: URL? = nil
                if f.type?.hasSuffix("#link") == true, let uri = f.uri { link = URL(string: uri) }
                if f.type?.hasSuffix("#mention") == true, let did = f.did { link = URL(string: "\(mentionScheme)://\(did)") }
                if f.type?.hasSuffix("#tag") == true, let tag = f.tag {
                    link = URL(string: "\(tagScheme)://x/\(tag.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? tag)")
                }
                if let link {
                    out[range].link = link
                    out[range].foregroundColor = .accentColor
                    if let at = unlinked, start <= at, at < end {
                        unlinked = bytes[end...].firstIndex(of: UInt8(ascii: "@"))
                    }
                }
            }
        }
        if unlinked != nil { linkBareMentions(in: &out, plain: text) }
        return out
    }

    private static let bareMention = try? NSRegularExpression(pattern: "(?<![\\p{L}\\p{N}_.])@([a-zA-Z0-9](?:[a-zA-Z0-9.-]*[a-zA-Z0-9])?)")

    /// "@name" written without a mention facet — in a profile bio, which has no facets at all,
    /// or from a client that didn't resolve it — still opens that profile when tapped. A handle
    /// with no domain is taken as a bsky.social one, which is what people mean by "@alice".
    private static func linkBareMentions(in out: inout AttributedString, plain: String) {
        guard let re = bareMention else { return }
        let ns = plain as NSString
        for match in re.matches(in: plain, range: NSRange(location: 0, length: ns.length)) {
            guard let whole = Range(match.range, in: plain),
                  let lower = AttributedString.Index(whole.lowerBound, within: out),
                  let upper = AttributedString.Index(whole.upperBound, within: out) else { continue }
            let range = lower..<upper
            // A real mention facet already links this text; leave it be.
            guard !out[range].runs.contains(where: { $0.link != nil }) else { continue }
            var handle = ns.substring(with: match.range(at: 1)).lowercased()
            if !handle.contains(".") { handle += ".bsky.social" }
            guard let link = URL(string: "\(mentionScheme)://\(handle)") else { continue }
            out[range].link = link
            out[range].foregroundColor = .accentColor
        }
    }

    // MARK: Spoilers (||text|| — artsky/Discord syntax)

    /// Split text into normal and spoiler runs.
    static func spoilerSegments(_ text: String) -> [(text: String, isSpoiler: Bool)] {
        var out: [(String, Bool)] = []
        var rest = Substring(text)
        while let start = rest.range(of: "||") {
            let afterStart = rest[start.upperBound...]
            guard let end = afterStart.range(of: "||") else { break }
            let before = String(rest[..<start.lowerBound])
            if !before.isEmpty { out.append((before, false)) }
            out.append((String(afterStart[..<end.lowerBound]), true))
            rest = afterStart[end.upperBound...]
        }
        if !rest.isEmpty { out.append((String(rest), false)) }
        return out.isEmpty ? [(text, false)] : out
    }

    static func hasSpoilers(_ text: String) -> Bool {
        guard text.utf8.contains(0x7C), let first = text.range(of: "||") else { return false }
        return text[first.upperBound...].contains("||")
    }

    static let linkDetector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue)
    private static let hashtag = try! NSRegularExpression(pattern: #"(?<=^|\s)#([\p{L}\p{N}_]+)"#)
    private static let mention = try! NSRegularExpression(pattern: #"(?<=^|\s)@([a-zA-Z0-9.-]+)"#)

    /// First http(s) link in composed text — what the composer offers to turn into a card.
    static func firstLink(in text: String) -> URL? {
        var link: URL?
        linkDetector?.enumerateMatches(in: text, range: NSRange(text.startIndex..., in: text)) { match, _, stop in
            guard let url = match?.url, url.scheme?.hasPrefix("http") == true else { return }
            link = url
            stop.pointee = true
        }
        return link
    }

    // MARK: Facets for text we produced ourselves (translations)

    /// Facets for text that never came from a post record — a translation, whose byte offsets no
    /// longer line up with the original's facets. Everything here is found locally: a handle is
    /// linked as itself rather than resolved to a DID, which the router handles the same way it
    /// handles a mention written without a facet.
    static func localFacets(in text: String) -> [Facet] {
        var facets: [Facet] = []
        let ns = text as NSString

        func byteRange(_ r: NSRange) -> Facet.ByteSlice? {
            guard let swiftRange = Range(r, in: text) else { return nil }
            let start = text.utf8.distance(from: text.utf8.startIndex,
                                           to: swiftRange.lowerBound.samePosition(in: text.utf8) ?? text.utf8.startIndex)
            return Facet.ByteSlice(byteStart: start, byteEnd: start + text[swiftRange].utf8.count)
        }

        if let detector = linkDetector {
            for m in detector.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
                guard let url = m.url, url.scheme?.hasPrefix("http") == true, let slice = byteRange(m.range) else { continue }
                facets.append(Facet(index: slice, features: [FacetFeature(type: "app.bsky.richtext.facet#link", uri: url.absoluteString)]))
            }
        }
        if text.contains("#") {
            for m in hashtag.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
                guard let slice = byteRange(m.range(at: 0)) else { continue }
                facets.append(Facet(index: slice, features: [FacetFeature(type: "app.bsky.richtext.facet#tag", tag: ns.substring(with: m.range(at: 1)))]))
            }
        }
        return facets.sorted { $0.index.byteStart < $1.index.byteStart }
    }

    // MARK: Facet detection for composing (links, mentions, tags)

    /// Detect facets in composed text. Mentions are resolved to DIDs by the caller-supplied resolver.
    static func detectFacets(in text: String, resolveMention: @Sendable (String) async -> String?) async -> [Facet] {
        var facets: [Facet] = []
        let ns = text as NSString

        func byteRange(_ r: NSRange) -> Facet.ByteSlice? {
            guard let swiftRange = Range(r, in: text) else { return nil }
            let start = text.utf8.distance(from: text.utf8.startIndex,
                                           to: swiftRange.lowerBound.samePosition(in: text.utf8) ?? text.utf8.startIndex)
            let len = text[swiftRange].utf8.count
            return Facet.ByteSlice(byteStart: start, byteEnd: start + len)
        }

        // Links
        if let detector = linkDetector {
            for m in detector.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
                guard let url = m.url, url.scheme?.hasPrefix("http") == true, let slice = byteRange(m.range) else { continue }
                facets.append(Facet(index: slice, features: [FacetFeature(type: "app.bsky.richtext.facet#link", uri: url.absoluteString)]))
            }
        }

        // Mentions + tags via regex
        for (re, isMention) in [(mention, true), (hashtag, false)] {
            for m in re.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
                guard let slice = byteRange(m.range(at: 0)) else { continue }
                let captured = ns.substring(with: m.range(at: 1))
                if isMention {
                    if let did = await resolveMention(captured) {
                        facets.append(Facet(index: slice, features: [FacetFeature(type: "app.bsky.richtext.facet#mention", did: did)]))
                    }
                } else {
                    facets.append(Facet(index: slice, features: [FacetFeature(type: "app.bsky.richtext.facet#tag", tag: captured)]))
                }
            }
        }
        return facets.sorted { $0.index.byteStart < $1.index.byteStart }
    }
}

func relativeTime(_ iso: String?) -> String {
    guard let iso, let date = parseISODate(iso) else { return "" }
    return relativeTime(date)
}

func relativeTime(_ date: Date) -> String {
    let s = Int(-date.timeIntervalSinceNow)
    switch s {
    case ..<60: return "\(max(s, 0))s"
    case ..<3600: return "\(s / 60)m"
    case ..<86400: return "\(s / 3600)h"
    case ..<(86400 * 30): return "\(s / 86400)d"
    default:
        return date.formatted(date: .abbreviated, time: .omitted)
    }
}

/// Different cards, previews and ranking passes often read the same timestamp.
/// Only the parsed instant is cached. Relative labels still use the current time.
private struct TimestampCache: Sendable {
    static let shared = Mutex(TimestampCache())
    private static let capacity = 2048
    private var keys: [String] = []
    private var dates: [String: Date] = [:]
    private var next = 0

    func lookup(_ key: String) -> Date? { dates[key] }

    mutating func insert(_ date: Date, for key: String) {
        // A different task may have parsed the same value outside the lock.
        guard dates[key] == nil else { return }
        if keys.count == Self.capacity {
            dates.removeValue(forKey: keys[next])
            keys[next] = key
            next = (next + 1) % Self.capacity
        } else {
            keys.append(key)
        }
        dates[key] = date
    }
}

func parseISODate(_ s: String) -> Date? {
    guard !s.isEmpty else { return nil }
    let cacheable = s.utf8.count <= 64
    if cacheable, let date = TimestampCache.shared.withLock({ $0.lookup(s) }) { return date }
    let fractional = Date.ISO8601FormatStyle.iso8601.year().month().day()
        .dateTimeSeparator(.standard).time(includingFractionalSeconds: true)
    let date = (try? Date(s, strategy: fractional)) ?? (try? Date(s, strategy: .iso8601))
    if cacheable, let date { TimestampCache.shared.withLock { $0.insert(date, for: s) } }
    return date
}
