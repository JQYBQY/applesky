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
        guard let facets, !facets.isEmpty else { return out }
        let bytes = Array(text.utf8)
        for facet in facets.sorted(by: { $0.index.byteStart < $1.index.byteStart }) {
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
        return out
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

/// Renders post text with tappable facets and tap-to-reveal ||spoilers||.
///
/// Web links open in the in-app browser with `sourcePost` docked beneath them, so the
/// post that shared a link stays reachable while reading it.
struct PostTextView: View {
    let text: String
    let facets: [Facet]?
    var lineLimit: Int? = nil
    var font: Font = .callout
    var sourcePost: PostView? = nil

    @Environment(Router.self) private var router
    @State private var revealed = false

    var body: some View {
        if RichText.hasSpoilers(text) {
            spoilerBody
        } else {
            Text(RichText.attributed(text: text, facets: facets))
                .font(font)
                .lineLimit(lineLimit)
                .textSelection(.enabled)
                .environment(\.openURL, linkAction)
        }
    }

    /// http(s) links go to the in-app browser; mention/tag schemes stay with the router.
    private var linkAction: OpenURLAction {
        OpenURLAction { url in
            if let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" {
                router.openBrowser(url: url, post: sourcePost)
                return .handled
            }
            return router.handle(url: url)
        }
    }

    private var spoilerBody: some View {
        let segments = RichText.spoilerSegments(text)
        var combined = AttributedString()
        for seg in segments {
            if seg.isSpoiler && !revealed {
                var hidden = AttributedString(String(repeating: "█", count: max(3, min(12, seg.text.count))))
                hidden.foregroundColor = .secondary
                combined += hidden
            } else {
                combined += AttributedString(seg.text)
            }
        }
        return Text(combined)
            .font(font)
            .lineLimit(lineLimit)
            .onTapGesture { withAnimation(.snappy) { revealed.toggle() } }
            .accessibilityHint(revealed ? "Tap to hide spoiler" : "Tap to reveal spoiler")
    }
}

// MARK: - Relative timestamps (artsky date.ts parity)

func relativeTime(_ iso: String?) -> String {
    guard let iso, let date = parseISODate(iso) else { return "" }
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
