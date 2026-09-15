import SwiftUI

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

    /// Bluesky links open natively; other http(s) links go to the in-app browser;
    /// mention/tag schemes stay with the router.
    private var linkAction: OpenURLAction {
        OpenURLAction { url in
            if BskyLink.handles(url) {
                router.open(url: url)
                return .handled
            }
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
