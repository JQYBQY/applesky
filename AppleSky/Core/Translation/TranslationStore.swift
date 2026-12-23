import Foundation
import NaturalLanguage
import Observation
import Translation

/// Which engine does the work.
///
/// Apple's is on-device, free and private, but it downloads a language pack the first time it
/// meets a new language. DeepL is better at slang and needs nothing downloaded, so a user who
/// supplies their own key is never asked to download anything — see `engine`.
enum TranslationEngine: String, Sendable {
    case apple, deepL
}

struct TranslatedText: Sendable, Equatable {
    var text: String
    /// Language the original was written in, as a bare code ("ja").
    var source: String
    var engine: TranslationEngine
}

enum TranslationState: Equatable {
    /// Nothing to do: already in a language the reader knows, or too short to judge.
    case notNeeded
    case pending
    case translated(TranslatedText)
    /// Apple supports this language but hasn't downloaded it. Tapping asks iOS to fetch it.
    case needsDownload(source: String)
    /// Neither engine handles this language pair.
    case unavailable
    case failed
}

/// Detection usually confirms the original text. Keep that result for revisits
/// without asking SwiftUI to redraw a card that already shows the original.
final class TranslationResults {
    private let values = PostLookup<String, TranslationState>()
    private var checked = Set<String>()
    private var order: [String] = []
    private let limit: Int

    init(limit: Int = 600) { self.limit = max(1, limit) }

    func contains(_ key: String) -> Bool { checked.contains(key) }

    subscript(key: String) -> TranslationState {
        values[key] ?? .notNeeded
    }

    func set(_ key: String, _ state: TranslationState) {
        if checked.insert(key).inserted {
            order.append(key)
            if order.count > limit {
                let evicted = order.removeFirst()
                checked.remove(evicted)
                if values.storage[evicted] != nil { values[evicted] = nil }
            }
        }
        if state == .notNeeded && values.storage[key] == nil { return }
        values[key] = state == .notNeeded ? nil : state
    }

    func retry(_ key: String) {
        if checked.remove(key) != nil { order.removeAll { $0 == key } }
        if values.storage[key] != nil { values[key] = nil }
    }
}

/// A tap owns one SwiftUI translation session. A view update may invoke its task
/// more than once, and a cancelled task may finish after the next tap.
struct TranslationPrompt {
    struct Request: Identifiable {
        let id = UUID()
        let postID: String
        let source: String
        let target: String

        var configuration: TranslationSession.Configuration {
            .init(source: Locale.Language(identifier: source), target: Locale.Language(identifier: target))
        }
    }

    private(set) var request: Request?
    private var claimed = false

    mutating func begin(postID: String, source: String) {
        request = Request(postID: postID, source: source, target: TranslationPolicy.targetLanguage)
        claimed = false
    }

    mutating func claim(_ attempt: Request) -> Bool {
        guard request?.id == attempt.id, !claimed else { return false }
        claimed = true
        return true
    }

    mutating func finish(_ attempt: Request) -> Bool {
        guard request?.id == attempt.id, claimed else { return false }
        cancel()
        return true
    }

    mutating func cancel() {
        request = nil
        claimed = false
    }
}

/// Post text translated into the reader's own language.
///
/// One shared store rather than per-view state: a post keeps its translation (and its
/// "show original" choice) while it scrolls out of the feed and back, and the same post
/// appearing in a thread and in a card only gets translated once.
@MainActor
@Observable
final class TranslationStore {
    static let shared = TranslationStore()

    private var states = TranslationResults()
    private(set) var target = TranslationPolicy.targetLanguage
    @ObservationIgnored private var inFlight: Set<String> = []

    /// Posts the reader asked to see untranslated, by post ID.
    private var showingOriginal = PostLookup<String, Bool>()

    // MARK: Preferences

    private let d = UserDefaults.standard

    /// On by default. Off means posts are left alone and no "Translate" button appears.
    var isEnabled: Bool {
        didSet {
            d.set(isEnabled, forKey: "autoTranslate")
            if !isEnabled { clear() }
        }
    }

    /// A DeepL key of the reader's own. Kept in the Keychain, never in preferences.
    var deepLKey: String? {
        didSet {
            guard deepLKey != oldValue else { return }
            DeepL.saveKey(deepLKey)
            clear()
        }
    }

    var engine: TranslationEngine { deepLKey == nil ? .apple : .deepL }

    init() {
        isEnabled = d.object(forKey: "autoTranslate") as? Bool ?? true
        deepLKey = DeepL.loadKey()
    }

    // MARK: Reading state

    struct Trigger: Equatable {
        let id: String
        let generation: ObjectIdentifier
    }

    // Revisit visible cards when the store clears for a language, engine
    // or key change, and when translation is turned back on.
    func trigger(for id: String) -> Trigger? {
        isEnabled ? Trigger(id: id, generation: ObjectIdentifier(states)) : nil
    }

    func state(for id: String) -> TranslationState {
        states[cacheKey(id)]
    }

    func isShowingOriginal(_ id: String) -> Bool { showingOriginal[id] == true }

    func toggleOriginal(_ id: String) {
        showingOriginal[id] = isShowingOriginal(id) ? nil : true
    }

    /// Refresh on return from Settings, outside the card rendering path.
    func refreshLanguage() {
        let preferred = TranslationPolicy.targetLanguage
        guard preferred != target else { return }
        target = preferred
        clear()
    }

    // MARK: Translating

    /// Warm the next few posts without competing with an unlimited number
    /// of offscreen translations during a fast scroll.
    func prefetch(_ posts: some Sequence<PostView>, allowSensitive: Bool) {
        guard isEnabled else { return }
        for post in posts.prefix(8) {
            guard inFlight.count < 12 else { break }
            guard MediaWindow.eligible(post, allowSensitive: allowSensitive),
                  !post.text.isEmpty, !RichText.hasSpoilers(post.text) else { continue }
            translateIfNeeded(id: TranslationPolicy.version(id: post.uri, cid: post.cid),
                              text: post.text, langs: post.record?.langs)
        }
    }

    /// Called as a post comes on screen. Cheap and idempotent: it returns immediately for text
    /// already translated, already in the reader's language, or already being worked on.
    func translateIfNeeded(id: String, text: String, langs: [String]?) {
        guard isEnabled else { return }
        let key = cacheKey(id)
        guard !states.contains(key), inFlight.insert(key).inserted else { return }
        let generation = states
        Task { [weak self] in
            let source = await LanguageDetection.shared.detect(text, declared: langs)
            guard let self, self.states === generation else { return }
            self.inFlight.remove(key)
            guard self.isEnabled, key == self.cacheKey(id) else { return }
            if let source {
                self.start(key: key, text: text, source: source)
            } else {
                self.set(key, .notNeeded)
            }
        }
    }

    /// Runs the download prompt and the translation that follows it.
    ///
    /// SwiftUI hands `translationTask` its session on the main actor while `TranslationSession`'s
    /// own methods run off it, a combination Swift 6 won't let us express directly. The box carries
    /// it across; it is safe because this is the session's only use — one task, start to finish,
    /// and the view drops the session as soon as this returns.
    struct SessionBox: @unchecked Sendable {
        let session: TranslationSession
        init(_ session: TranslationSession) { self.session = session }
    }

    nonisolated static func runDownload(_ box: SessionBox, text: String) async -> String? {
        // translate already asks for missing languages. Calling prepareTranslation
        // first gives the system a second opportunity to prompt after dismissal.
        await withTaskCancellationHandler {
            guard !Task.isCancelled else { return nil }
            return try? await box.session.translate(text).targetText
        } onCancel: {
            box.session.cancel()
        }
    }

    /// Keep needsDownload until success. Cancellation, dismissal and an interrupted
    /// session leave every copy of this post with a working Translate button.
    func downloadFinished(_ request: TranslationPrompt.Request, text: String) {
        guard isEnabled, engine == .apple, request.target == TranslationPolicy.targetLanguage,
              state(for: request.postID) == .needsDownload(source: request.source) else { return }
        set(cacheKey(request.postID), .translated(TranslatedText(text: text, source: request.source, engine: .apple)))
    }

    private func start(key: String, text: String, source: String) {
        inFlight.insert(key)
        set(key, .pending)
        let engine = engine
        let target = self.target
        let deepLKey = deepLKey
        let generation = states

        Task { [weak self] in
            var result: TranslationState
            switch engine {
            case .deepL:
                if let deepLKey {
                    do {
                        let out = try await DeepL.translate(text, to: target, key: deepLKey)
                        result = .translated(TranslatedText(text: out.text, source: out.detected ?? source, engine: .deepL))
                    } catch DeepL.Failure.unsupportedLanguage {
                        result = .unavailable
                    } catch {
                        result = .failed
                    }
                } else {
                    result = .failed
                }
            case .apple:
                result = await AppleTranslator.translate(text, from: source, to: target)
            }
            // A translation identical to the original (the detector was wrong) is just noise.
            if case .translated(let t) = result, t.text.trimmed == text.trimmed { result = .notNeeded }
            await MainActor.run {
                guard let self, self.states === generation else { return }
                self.inFlight.remove(key)
                self.set(key, result)
            }
        }
    }

    /// Re-run a post that failed or needs a download and the engine has since changed.
    func retry(id: String, text: String, langs: [String]?) {
        let key = cacheKey(id)
        states.retry(key)
        translateIfNeeded(id: id, text: text, langs: langs)
    }

    // MARK: Cache

    private func cacheKey(_ id: String) -> String {
        "\(id)|\(target)|\(engine.rawValue)"
    }

    private func set(_ key: String, _ state: TranslationState) {
        states.set(key, state)
    }

    private func clear() {
        states = TranslationResults()
        inFlight.removeAll()
        showingOriginal = PostLookup()
    }
}

// MARK: - What to translate

/// Serialize CPU-heavy language recognition away from scrolling and layout.
private actor LanguageDetection {
    static let shared = LanguageDetection()
    func detect(_ text: String, declared: [String]?) -> String? {
        TranslationPolicy.sourceLanguage(of: text, declared: declared)
    }
}

enum TranslationPolicy {
    /// The reader's language, as a bare code ("en").
    static var targetLanguage: String {
        Locale.preferredLanguages.first.flatMap { Locale(identifier: $0).language.languageCode?.identifier } ?? "en"
    }

    /// Every language the reader has set up, so someone who reads both English and Spanish
    /// isn't handed a translation of a Spanish post.
    static var readerLanguages: Set<String> {
        let codes = Locale.preferredLanguages.compactMap { Locale(identifier: $0).language.languageCode?.identifier }
        return Set(codes.isEmpty ? ["en"] : codes)
    }

    /// The language a post is written in, or nil when it shouldn't be translated at all.
    ///
    /// A post's own `langs` tag is only a hint: plenty of clients stamp every post `en` whatever
    /// it says, so the text itself decides and the tag breaks ties.
    static func sourceLanguage(of text: String, declared: [String]?) -> String? {
        let body = strippedForDetection(text)
        // Too little to go on — "lol", an emoji, a bare link.
        guard body.prefix(12).count == 12, body.contains(where: { $0.isLetter }) else { return nil }

        let declaredCodes = (declared ?? []).compactMap { Locale(identifier: $0).language.languageCode?.identifier }

        let recognizer = NLLanguageRecognizer()
        if !declaredCodes.isEmpty {
            recognizer.languageHints = Dictionary(uniqueKeysWithValues: Set(declaredCodes).map { (NLLanguage($0), 0.4) })
        }
        recognizer.processString(body)
        let guesses = recognizer.languageHypotheses(withMaximum: 1)

        var source: String?
        if let (language, confidence) = guesses.first, confidence >= 0.55 {
            source = language.rawValue
        } else if declaredCodes.count == 1 {
            // Undetectable text (short, heavy on names) with a single tag: trust the tag.
            source = declaredCodes.first
        }

        guard let source, !readerLanguages.contains(source) else { return nil }
        return source
    }

    /// Links, @handles and #tags say nothing about the language and skew the detector.
    private static let detectionPatterns = [
        ("http", #"https?://\S+"#),
        ("@", #"(?<![\p{L}\p{N}_.])@[a-zA-Z0-9.-]+"#),
        ("#", #"#[\p{L}\p{N}_]+"#)
    ].map { ($0.0, try! NSRegularExpression(pattern: $0.1)) }

    static func strippedForDetection(_ text: String) -> String {
        var s = text
        for (marker, regex) in detectionPatterns where s.contains(marker) {
            s = regex.stringByReplacingMatches(in: s, range: NSRange(s.startIndex..., in: s), withTemplate: " ")
        }
        return s.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Edits keep the URI but must never inherit the previous text's translation.
    static func version(id: String, cid: String?) -> String {
        guard let cid, !cid.isEmpty else { return id }
        return id + "|" + cid
    }

    /// Display name for a language code ("ja" → "Japanese").
    static func name(for code: String) -> String {
        Locale.current.localizedString(forLanguageCode: code) ?? code.uppercased()
    }
}

// MARK: - Apple's on-device engine

enum AppleTranslator {
    /// Translates only when the language pack is already downloaded. Anything else comes back as
    /// `.needsDownload`, because iOS only downloads one from a prompt the reader tapped for —
    /// nothing should interrupt a scroll.
    static func translate(_ text: String, from source: String, to target: String) async -> TranslationState {
        let src = Locale.Language(identifier: source)
        let dst = Locale.Language(identifier: target)
        switch await LanguageAvailability().status(from: src, to: dst) {
        case .installed:
            do {
                let session = TranslationSession(installedSource: src, target: dst)
                let out = try await session.translate(text)
                return .translated(TranslatedText(text: out.targetText, source: source, engine: .apple))
            } catch {
                return .failed
            }
        case .supported:
            return .needsDownload(source: source)
        case .unsupported:
            return .unavailable
        @unknown default:
            return .unavailable
        }
    }
}

extension String {
    fileprivate var trimmed: String { trimmingCharacters(in: .whitespacesAndNewlines) }
}
