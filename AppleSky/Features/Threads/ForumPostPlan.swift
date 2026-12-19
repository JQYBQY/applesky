import Foundation

/// The composer previews and publishes this same partition. Swift Character counts
/// extended grapheme clusters. Bluesky also caps the UTF-8 representation.
struct ForumPostPlan {
    static let limit = 300
    static let byteLimit = 3000
    private static let tokenPattern = try! NSRegularExpression(
        pattern: #"(?i)\|\|[\s\S]*?\|\||(?:https?://|www\.|[@#])\S+"#
    )
    private(set) var parts: [String] = []
    private(set) var issue: String?
    private(set) var forcedBreak = false

    static func fits(_ text: String) -> Bool {
        text.utf8.count <= byteLimit && text.count <= limit
    }

    init(_ source: String, spoiler: Bool = false) {
        let text = source.trimmingCharacters(in: .whitespacesAndNewlines)
        let overhead = spoiler ? 4 : 0
        let maxCount = Self.limit - overhead
        let maxBytes = Self.byteLimit - overhead
        guard text.utf8.count > maxBytes || text.count > maxCount else { parts = [text]; return }
        let chars = Array(text)
        // Mark positions *inside* links, handles, tags and inline spoilers.
        var protected = Set<Int>()
        var offset = 0
        var cursor = text.startIndex
        for match in Self.tokenPattern.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
            guard let range = Range(match.range, in: text) else { continue }
            offset += text.distance(from: cursor, to: range.lowerBound)
            let end = offset + text.distance(from: range.lowerBound, to: range.upperBound)
            if end > offset + 1 { protected.formUnion((offset + 1)..<end) }
            cursor = range.upperBound
            offset = end
        }

        var start = 0
        while start < chars.count {
            var end = start
            var bytes = 0
            var best: (rank: Int, position: Int)?
            while end < chars.count && end - start < maxCount {
                let ch = chars[end]
                let size = ch.utf8.count
                guard bytes + size <= maxBytes else { break }
                bytes += size
                end += 1
                if end == chars.count { best = (6, end); break }
                guard !protected.contains(end) else { continue }
                let next = chars[end]
                var rank = 0
                if ch.isNewline { rank = end > start + 1 && chars[end-2].isNewline ? 5 : 4 }
                else if ch == "。" || ch == "！" || ch == "？" { rank = 3 }
                else if next.isWhitespace {
                    rank = (ch == "." || ch == "?" || ch == "!" || ch == "…") ? 3 : 2
                } else if ch.isWhitespace { rank = 2 }
                else if ch == "," || ch == ";" || ch == ":" || ch == "、" || ch == "，" { rank = 1 }
                if rank > 0 && (end - start) * 2 < maxCount && bytes * 2 < maxBytes { rank = 1 }
                if rank >= (best?.rank ?? 0) { best = (rank, end) }
            }
            guard let best else {
                issue = "Shorten a link, handle, tag, spoiler or oversized character that can’t fit in one Bluesky post."
                parts = []
                return
            }
            if best.rank == 0 { forcedBreak = true }
            let part = String(chars[start..<best.position]).trimmingCharacters(in: .whitespacesAndNewlines)
            if !part.isEmpty { parts.append(part) }
            start = best.position
            while start < chars.count && chars[start].isWhitespace { start += 1 }
        }
    }
}
