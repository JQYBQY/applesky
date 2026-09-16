import Foundation
import SwiftUI

/// Rich text rendering + facet detection for the AT Protocol.
enum RichText {

    /// Deep-link scheme routed inside the app (mentions, tags).
    static let mentionScheme = "applesky-mention"
    static let tagScheme = "applesky-tag"

    /// Build an AttributedString from post text + facets (byte offsets are UTF-8).
    static func attributed(text: String, facets: [Facet]?) -> AttributedString {
        var out = AttributedString(text)
        let bytes = Array(text.utf8)
        for facet in (facets ?? []).sorted(by: { $0.index.byteStart < $1.index.byteStart }) {
            guard facet.index.byteStart >= 0, facet.index.byteEnd <= bytes.count,
                  facet.index.byteStart < facet.index.byteEnd,
                  let sub = String(bytes: bytes[facet.index.byteStart..<facet.index.byteEnd], encoding: .utf8),
                  let range = out.range(of: sub) else { continue }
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
                }
            }
        }
        linkBareMentions(in: &out)
        return out
    }

    /// "@name" written without a mention facet — in a profile bio, which has no facets at all,
    /// or from a client that didn't resolve it — still opens that profile when tapped. A handle
    /// with no domain is taken as a bsky.social one, which is what people mean by "@alice".
    private static func linkBareMentions(in out: inout AttributedString) {
        let plain = String(out.characters)
        guard plain.contains("@"),
              // Not after a letter, digit, underscore or dot, so an email address isn't a mention.
              let re = try? NSRegularExpression(pattern: "(?<![\\p{L}\\p{N}_.])@([a-zA-Z0-9](?:[a-zA-Z0-9.-]*[a-zA-Z0-9])?)")
        else { return }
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
        spoilerSegments(text).contains { $0.isSpoiler }
    }

    /// First http(s) link in composed text — what the composer offers to turn into a card.
    static func firstLink(in text: String) -> URL? {
        guard let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue) else { return nil }
        let matches = detector.matches(in: text, range: NSRange(location: 0, length: (text as NSString).length))
        return matches.compactMap(\.url).first { $0.scheme?.hasPrefix("http") == true }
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

        if let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue) {
            for m in detector.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
                guard let url = m.url, url.scheme?.hasPrefix("http") == true, let slice = byteRange(m.range) else { continue }
                facets.append(Facet(index: slice, features: [FacetFeature(type: "app.bsky.richtext.facet#link", uri: url.absoluteString)]))
            }
        }
        if let re = try? NSRegularExpression(pattern: "(?<=^|\\s)#([\\p{L}\\p{N}_]+)") {
            for m in re.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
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
        if let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue) {
            for m in detector.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
                guard let url = m.url, url.scheme?.hasPrefix("http") == true, let slice = byteRange(m.range) else { continue }
                facets.append(Facet(index: slice, features: [FacetFeature(type: "app.bsky.richtext.facet#link", uri: url.absoluteString)]))
            }
        }

        // Mentions + tags via regex
        let patterns: [(String, Bool)] = [("(?<=^|\\s)@([a-zA-Z0-9.-]+)", true), ("(?<=^|\\s)#([\\p{L}\\p{N}_]+)", false)]
        for (pattern, isMention) in patterns {
            guard let re = try? NSRegularExpression(pattern: pattern) else { continue }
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
        let f = DateFormatter()
        f.dateStyle = .medium
        return f.string(from: date)
    }
}

func parseISODate(_ s: String) -> Date? {
    // ISO8601DateFormatter isn't Sendable; parse with the modern strategy instead.
    if let d = try? Date(s, strategy: .iso8601.year().month().day()
        .dateTimeSeparator(.standard).time(includingFractionalSeconds: true)) { return d }
    return try? Date(s, strategy: .iso8601)
}
