import SwiftUI

enum VideoTimestamp {
    static let scheme = "applesky-time"
    private static let pattern = try! NSRegularExpression(
        pattern: #"(?<![\p{L}\p{N}_:/])(?:[0-9]{1,2}:[0-5][0-9]|[0-9]{1,3}):[0-5][0-9](?![\p{L}\p{N}_:])"#)

    static func linked(_ input: AttributedString, text: String) -> AttributedString {
        guard text.contains(":") else { return input }
        var value = input
        for match in pattern.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
            guard let range = Range(match.range, in: text),
                  let lower = AttributedString.Index(range.lowerBound, within: value),
                  let upper = AttributedString.Index(range.upperBound, within: value),
                  !value[lower..<upper].runs.contains(where: { $0.link != nil }) else { continue }
            let seconds = text[range].split(separator: ":").reduce(0) { $0 * 60 + (Int($1) ?? 0) }
            value[lower..<upper].link = URL(string: "\(scheme)://seek/\(seconds)")
            value[lower..<upper].foregroundColor = .accentColor
            value[lower..<upper].underlineStyle = .single
        }
        return value
    }
}
