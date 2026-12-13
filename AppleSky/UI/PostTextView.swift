import SwiftUI
import Translation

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
    /// When set, long posts collapse to this many lines with a "more" control that
    /// expands them in place instead of clipping silently.
    var collapsedLineLimit: Int? = nil
    /// Set to have this text auto-translated into the reader's language. Anything without an
    /// identity — a profile bio, a composer preview — is left exactly as written.
    var translationID: String? = nil
    /// The post's own `langs`, a hint for language detection.
    var translationLangs: [String]? = nil

    @Environment(Router.self) private var router
    @State private var revealed = false
    @State private var prompt = TranslationPrompt()
    @State private var expanded = false
    @State private var truncated = false

    private var store: TranslationStore { TranslationStore.shared }

    /// Hard limit from the caller, or the collapsed cap until the reader taps more.
    private var shownLineLimit: Int? {
        if let collapsedLineLimit, !expanded { return collapsedLineLimit }
        return lineLimit
    }

    var body: some View {
        if RichText.hasSpoilers(text) {
            spoilerBody
        } else if let translationID {
            translatableBody(id: translationID)
        } else {
            plain(text: text, facets: facets)
        }
    }

    private func plain(text: String, facets: [Facet]?) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(RichText.attributed(text: text, facets: facets))
                .font(font)
                .lineLimit(shownLineLimit)
                .textSelection(.enabled)
                .environment(\.openURL, linkAction)
            if collapsedLineLimit != nil, truncated, !expanded {
                Button("more") {
                    withAnimation(.snappy(duration: 0.2)) { expanded = true }
                }
                .font(font.weight(.semibold))
                .foregroundStyle(.secondary)
                .buttonStyle(.plain)
                .accessibilityLabel("Show more")
            }
        }
        .onAppear { updateTruncated() }
        .onChange(of: text) { updateTruncated() }
        .onChange(of: expanded) { updateTruncated() }
        .onChange(of: collapsedLineLimit) { updateTruncated() }
    }

    /// Cheap heuristic — a second full-height `Text` probe used to double layout cost on
    /// every masonry card during scroll.
    private func updateTruncated() {
        guard let cap = collapsedLineLimit, !expanded else {
            truncated = false
            return
        }
        truncated = text.count > cap * 40 || text.filter(\.isNewline).count >= cap
    }

    // MARK: Translation

    @ViewBuilder
    private func translatableBody(id: String) -> some View {
        let shown = store.display(id: id, original: text)
        VStack(alignment: .leading, spacing: 4) {
            // A translation has no facets of its own — the original's byte offsets mean nothing
            // once the words change — so its links and tags are found in the new text.
            plain(text: shown.text,
                  facets: shown.translation == nil ? facets : RichText.localFacets(in: shown.text))
            translationFooter(id: id, state: store.state(for: id), isTranslated: shown.translation != nil)
        }
        .onAppear { store.translateIfNeeded(id: id, text: text, langs: translationLangs) }
        .background {
            if let request = prompt.request, request.postID == id,
               store.state(for: id) == .needsDownload(source: request.source) {
                // Mount a fresh task for each explicit tap, even for the same language.
                Color.clear
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
                    .translationTask(request.configuration) { session in
                        guard !Task.isCancelled, prompt.claim(request) else { return }
                        let result = await TranslationStore.runDownload(.init(session), text: text)
                        guard prompt.finish(request), !Task.isCancelled, let result else { return }
                        store.downloadFinished(request, text: result)
                    }
                    .id(request.id)
            }
        }
        .onDisappear { prompt.cancel() }
        .onChange(of: id) { prompt.cancel() }
        .onChange(of: text) { prompt.cancel() }
    }

    @ViewBuilder
    private func translationFooter(id: String, state: TranslationState, isTranslated: Bool) -> some View {
        switch state {
        case .translated(let t):
            Button {
                store.toggleOriginal(id)
            } label: {
                Label(isTranslated
                      ? "Translated from \(TranslationPolicy.name(for: t.source)) · Show original"
                      : "Show translation",
                      systemImage: "translate")
            }
            .buttonStyle(.plain)
            .font(.caption2)
            .foregroundStyle(.secondary)

        case .needsDownload(let source):
            // Only Apple's engine gets here: a DeepL key means nothing is ever downloaded.
            Button {
                prompt.begin(postID: id, source: source)
            } label: {
                Label("Translate from \(TranslationPolicy.name(for: source))", systemImage: "translate")
            }
            .buttonStyle(.plain)
            .font(.caption2)
            .foregroundStyle(.tint)

        case .pending, .notNeeded, .unavailable, .failed:
            EmptyView()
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
            .lineLimit(shownLineLimit)
            .onTapGesture { withAnimation(.snappy) { revealed.toggle() } }
            .accessibilityHint(revealed ? "Tap to hide spoiler" : "Tap to reveal spoiler")
    }
}

// MARK: - Relative timestamps (artsky date.ts parity)
