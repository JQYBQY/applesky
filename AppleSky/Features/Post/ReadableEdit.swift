import SwiftUI

/// Compare words rather than bytes. Emoji stay intact, and changing punctuation
/// doesn't mark the entire adjacent word as removed.
struct ReadableEdit {
    let before: [String]
    let after: [String]
    let removed: Set<Int>
    let added: Set<Int>

    init(from original: String, to revised: String) {
        let old = Self.tokens(original), new = Self.tokens(revised)
        before = old
        after = new
        var minus = Set<Int>(), plus = Set<Int>()
        // Long alt descriptions can be almost entirely different. Bound the
        // quadratic worst case and show the full replacement for those.
        if old.count * new.count > 1_000_000 {
            removed = Set(old.indices)
            added = Set(new.indices)
            return
        }
        for change in new.difference(from: old) {
            switch change {
            case .remove(let offset, _, _): minus.insert(offset)
            case .insert(let offset, _, _): plus.insert(offset)
            }
        }
        removed = minus
        added = plus
    }

    private static func tokens(_ text: String) -> [String] {
        var result: [String] = []
        var word = ""
        for ch in text {
            if ch.isLetter || ch.isNumber {
                word.append(ch)
            } else {
                if !word.isEmpty { result.append(word); word = "" }
                result.append(String(ch))
            }
        }
        if !word.isEmpty { result.append(word) }
        return result
    }

    func highlighted(earlier: Bool) -> AttributedString {
        let changed = earlier ? removed : added
        var output = AttributedString()
        let spacesOnly = changed.allSatisfy { (earlier ? before : after)[$0] == " " }
        for (i, token) in (earlier ? before : after).enumerated() {
            var part = AttributedString(token)
            if changed.contains(i) {
                if token == "\n" { part = AttributedString("↵\n") }
                else if token == " ", spacesOnly {
                    part = AttributedString("·")
                }
                part.backgroundColor = (earlier ? Color.red : Color.green).opacity(0.19)
                if earlier { part.strikethroughStyle = .single }
                else { part.inlinePresentationIntent = .stronglyEmphasized }
            }
            output += part
        }
        return output
    }
}

struct EditComparison: View {
    let previous: PostView
    let current: PostView

    private func metadata(_ post: PostView) -> [String] {
        let languages = post.record?.langs?.joined(separator: ", ") ?? ""
        let labels = post.record?.labels?.values?.map(\.val).joined(separator: ", ") ?? ""
        return [languages, labels] + (PostMedia.from(post)?.items.map { $0.alt ?? "" } ?? [])
    }

    var body: some View {
        let old = metadata(previous), new = metadata(current)
        if previous.text != current.text {
            comparison(previous.text, current.text)
        } else {
            Text(old == new ? "Post text unchanged" : "Only post details changed")
                .font(.footnote).foregroundStyle(.secondary)
        }
        ForEach(0..<max(old.count, new.count), id: \.self) { i in
            let a = i < old.count ? old[i] : ""
            let b = i < new.count ? new[i] : ""
            if a != b {
                Text(i == 0 ? "Languages" : i == 1 ? "Content warnings" : "Alt text \(i - 1)")
                    .font(.subheadline.bold())
                comparison(a, b)
            }
        }
    }

    @ViewBuilder private func comparison(_ old: String, _ new: String) -> some View {
        let diff = ReadableEdit(from: old, to: new)
        if !diff.removed.isEmpty {
            section("Removed", symbol: "minus.circle.fill", tint: .red, text: diff.highlighted(earlier: true))
        }
        if !diff.added.isEmpty {
            section("Added", symbol: "plus.circle.fill", tint: .green, text: diff.highlighted(earlier: false))
        } else if !new.isEmpty {
            section("After edit", symbol: "checkmark.circle", tint: .secondary, text: AttributedString(new))
        }
    }

    private func section(_ title: String, symbol: String, tint: Color, text: AttributedString) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Label(title, systemImage: symbol).font(.caption.bold()).foregroundStyle(tint)
            Text(text).textSelection(.enabled).lineSpacing(3)
        }
        .padding(12).frame(maxWidth: .infinity, alignment: .leading)
        .background(tint.opacity(0.055), in: .rect(cornerRadius: 12))
    }
}
