import SwiftUI
import Translation

/// One rendered value per mounted post view. A translated string needs its
/// own detected facets. Byte equality matters because offsets are UTF-8.
final class PostTextRenderCache {
    private var last: (text: String, facets: [Facet]?, translated: Bool, timestamps: Bool, value: AttributedString)?

    func value(text: String, facets: [Facet]?, translated: Bool, timestamps: Bool = false) -> AttributedString {
        if let last, last.translated == translated, last.timestamps == timestamps, last.facets == facets,
           last.text.utf8.elementsEqual(text.utf8) { return last.value }
        let resolved = translated ? RichText.localFacets(in: text) : facets
        let base = RichText.attributed(text: text, facets: resolved)
        let value = timestamps ? VideoTimestamp.linked(base, text: text) : base
        last = (text, facets, translated, timestamps, value)
        return value
    }
}

/// Hold the text and its footer together for one visit to the row. Explicit
/// actions, such as downloading a language, can replace this snapshot.
struct TranslationPresentation {
    private var shown: (trigger: TranslationStore.Trigger, state: TranslationState)?

    func state(for trigger: TranslationStore.Trigger?) -> TranslationState? {
        guard let shown, shown.trigger == trigger else { return nil }
        return shown.state
    }

    mutating func capture(_ state: TranslationState, for trigger: TranslationStore.Trigger?) {
        shown = trigger.map { ($0, state) }
    }

    mutating func reset() { shown = nil }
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
    /// Set to have this text auto-translated into the reader's language. Anything without an
    /// identity — a profile bio, a composer preview — is left exactly as written.
    var translationID: String? = nil
    /// The post's own `langs`, a hint for language detection.
    var translationLangs: [String]? = nil
    var showsOriginalLanguageOnly = false

    @Environment(Router.self) private var router
    var jump: ((Double) -> Void)? = nil
    @State private var rendered = PostTextRenderCache()
    @State private var revealed = false
    @State private var prompt = TranslationPrompt()
    @State private var presentation = TranslationPresentation()
    private var store: TranslationStore { TranslationStore.shared }

    // A Bluesky edit keeps the URI but replaces the record. Late results
    // for the previous CID must stay attached to that version only.
    var translationVersion: String? {
        guard let translationID else { return nil }
        return TranslationPolicy.version(id: translationID, cid: sourcePost?.cid)
    }

    var body: some View {
        if RichText.hasSpoilers(text) {
            spoilerBody
        } else if let translationVersion {
            translatableBody(id: translationVersion)
        } else {
            plain(text: text, facets: facets)
        }
    }

    private func plain(text: String, facets: [Facet]?, translated: Bool = false) -> some View {
        // Literal text needs neither attributed runs nor facet resolution.
        // Translations still need local detection even with no server facets.
        let times = jump != nil && text.utf8.contains(UInt8(ascii: ":"))
        let label: Text
        if !times && !translated && facets?.isEmpty != false && !text.utf8.contains(UInt8(ascii: "@")) {
            label = Text(verbatim: text)
        } else {
            label = Text(rendered.value(text: text, facets: facets, translated: translated, timestamps: times))
        }
        return label
            .font(font)
            .lineLimit(lineLimit)
            .fixedSize(horizontal: false, vertical: lineLimit == nil)
            .environment(\.openURL, linkAction)
    }

    // MARK: Translation

    @ViewBuilder
    private func translatableBody(id: String) -> some View {
        let trigger = store.trigger(for: id)
        let state = presentation.state(for: trigger) ?? store.state(for: id)
        let translated: TranslatedText? = if case .translated(let result) = state, !store.isShowingOriginal(id) {
            result
        } else { nil }
        VStack(alignment: .leading, spacing: 4) {
            // A translation has no facets of its own — the original's byte offsets mean nothing
            // once the words change — so its links and tags are found in the new text.
            plain(text: translated?.text ?? text, facets: translated == nil ? facets : nil,
                  translated: translated != nil)
            translationFooter(id: id, state: state, isTranslated: translated != nil)
        }
        .onAppear { prepareTranslation(id: id) }
        .onChange(of: trigger) { prepareTranslation(id: id) }
        .background {
            if let request = prompt.request, request.postID == id,
               state == .needsDownload(source: request.source) {
                // Mount a fresh task for each explicit tap, even for the same language.
                Color.clear
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
                    .translationTask(request.configuration) { session in
                        guard !Task.isCancelled, prompt.claim(request) else { return }
                        let result = await TranslationStore.runDownload(.init(session), text: text)
                        guard prompt.finish(request), !Task.isCancelled, let result else { return }
                        store.downloadFinished(request, text: result)
                        presentation.capture(store.state(for: id), for: store.trigger(for: id))
                    }
                    .id(request.id)
            }
        }
        .onDisappear {
            prompt.cancel()
            presentation.reset()
        }
        .onChange(of: id) { prompt.cancel() }
        .onChange(of: text) { prompt.cancel() }
    }

    private func prepareTranslation(id: String) {
        let trigger = store.trigger(for: id)
        presentation.capture(store.state(for: id), for: trigger)
        store.translateIfNeeded(id: id, text: text, langs: translationLangs)
    }

    @ViewBuilder
    private func translationFooter(id: String, state: TranslationState, isTranslated: Bool) -> some View {
        switch state {
        case .translated(let t):
            let language = TranslationPolicy.name(for: t.source)
            let actionTitle = isTranslated ? "Show original in \(language)" : "Show translation"
            let title = isTranslated && showsOriginalLanguageOnly ? language : actionTitle
            translationButton(title) { store.toggleOriginal(id) }
                .accessibilityLabel(actionTitle)

        case .needsDownload(let source):
            // Only Apple's engine gets here: a DeepL key means nothing is ever downloaded.
            translationButton("Translate from \(TranslationPolicy.name(for: source))") {
                prompt.begin(postID: id, source: source)
            }

        case .pending, .notNeeded, .unavailable, .failed:
            EmptyView()
        }
    }

    private func translationButton(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: "translate")
                .font(.caption)
                .foregroundStyle(.blue)
                .padding(.bottom, 10)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private var linkAction: OpenURLAction {
        OpenURLAction { url in
            if url.scheme == VideoTimestamp.scheme {
                guard let jump, let seconds = Int(url.lastPathComponent), (0...359999).contains(seconds) else { return .discarded }
                jump(Double(seconds))
                return .handled
            }
            // Inline Bluesky links navigate natively. The post menu's
            // explicit “Open in Bluesky” action opens the docked web view.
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
                let value = RichText.attributed(text: seg.text, facets: RichText.localFacets(in: seg.text))
                combined += jump == nil ? value : VideoTimestamp.linked(value, text: seg.text)
            }
        }
        return Text(combined)
            .environment(\.openURL, linkAction)
            .font(font)
            .lineLimit(lineLimit)
            .fixedSize(horizontal: false, vertical: lineLimit == nil)
            .onTapGesture { withAnimation(.snappy) { revealed.toggle() } }
            .accessibilityHint(revealed ? "Tap to hide spoiler" : "Tap to reveal spoiler")
    }
}

// MARK: - Relative timestamps (artsky date.ts parity)
