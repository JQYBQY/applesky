import Foundation
import SwiftUI

// MARK: - Feed source model (parity with artsky's FeedSource / FeedMixEntry)

enum FeedKind: String, Codable, Sendable { case timeline, custom, orbit }

struct FeedSource: Codable, Hashable, Identifiable, Sendable {
    var kind: FeedKind
    var label: String
    var uri: String?
    var acceptsInteractions: Bool?
    /// The feed generator's own picture, when it has one — the badge its posts carry in a mix.
    var avatar: String? = nil
    var id: String { kind == .orbit ? "orbit" : (uri ?? "timeline") }
}

/// Where a set of feeds is being read. Home's grid and one post at a time keep their own, so you
/// can leave one feed running in each.
enum FeedChannel: String, Codable, Sendable {
    case home, onePost
}

/// One feed switched on in the home mix, and how hard it pulls.
///
/// The weight is *relative*, not a percentage: everything switched on starts at 1, so a
/// second feed lands at an even 50/50 and a fourth at 25% each without anyone touching a
/// control. − / + are the only things that move a feed off its even share.
struct FeedMixEntry: Codable, Hashable, Sendable {
    static let maxWeight = 5

    var source: FeedSource
    var weight: Int

    init(source: FeedSource, weight: Int = 1) {
        self.source = source
        self.weight = min(max(weight, 1), Self.maxWeight)
    }

    private enum CodingKeys: String, CodingKey { case source, weight, percent }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        source = try c.decode(FeedSource.self, forKey: .source)
        if let stored = try c.decodeIfPresent(Int.self, forKey: .weight) {
            weight = stored
        } else {
            // Older builds stored an absolute percentage per feed, which is exactly what
            // produced the lopsided splits this replaces — a second feed landed at 100/20.
            // Carry the *set* of feeds across but let them fall back to even shares, so the
            // upgrade lands on the same mix a fresh install would give. Zero still meant
            // off; `sanitized` drops those.
            weight = (try c.decodeIfPresent(Int.self, forKey: .percent) ?? 20) > 0 ? 1 : 0
        }
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(source, forKey: .source)
        try c.encode(weight, forKey: .weight)
    }
}

/// One snapshot per presentation of the feed controls.
struct FeedShares {
    private let weights: [String: Int]
    private let total: Int

    init(_ mix: [FeedMixEntry]) {
        weights = Dictionary(mix.map { ($0.source.id, $0.weight) }, uniquingKeysWith: { first, _ in first })
        total = mix.reduce(0) { $0 + $1.weight }
    }

    var hasMultiple: Bool { weights.count > 1 }
    func share(_ feed: FeedSource) -> Int { weights[feed.id] ?? 0 }
    func percent(_ feed: FeedSource) -> Int {
        guard total > 0 else { return 0 }
        return Int((Double(share(feed)) * 100 / Double(total)).rounded())
    }
}

enum BuiltinFeeds {
    static let trendingPosts = FeedSource(kind: .orbit, label: "Trending Posts")
    static let following = FeedSource(kind: .timeline, label: "Following")
    /// spacecowboy17's personalized For You — home's default discovery half.
    static let forYou = FeedSource(kind: .custom, label: "For You",
        uri: "at://did:plc:3guzzweuqraryl3rdkimjamk/app.bsky.feed.generator/for-you")
    /// Same algorithm, video-only — Flow's default.
    static let videosForYou = FeedSource(kind: .custom, label: "Videos For You",
        uri: "at://did:plc:3guzzweuqraryl3rdkimjamk/app.bsky.feed.generator/videos-for-you")
    static let popularWithFriends = FeedSource(kind: .custom, label: "Popular With Friends",
        uri: "at://did:plc:z72i7hdynmk6r22z27h6tvur/app.bsky.feed.generator/with-friends")
    static let art = FeedSource(kind: .custom, label: "Art",
        uri: "at://did:plc:z72i7hdynmk6r22z27h6tvur/app.bsky.feed.generator/art")

    /// Old Bluesky Discover URI — swapped for spacecowboy For You when loading stored mixes.
    static let legacyDiscoverURI =
        "at://did:plc:z72i7hdynmk6r22z27h6tvur/app.bsky.feed.generator/whats-hot"

    static let guestSources = [following, forYou, videosForYou, popularWithFriends, art]

    /// Fresh install: Following and For You split evenly.
    static var defaultHomeMix: [FeedMixEntry] {
        [FeedMixEntry(source: following), FeedMixEntry(source: forYou)]
    }

    /// Fresh install: Flow reads Videos For You on its own.
    static var defaultOnePostMix: [FeedMixEntry] {
        [FeedMixEntry(source: videosForYou)]
    }
}

extension FeedSource {
    /// Custom feed from a generator view — emoji stripped from the title.
    static func fromGenerator(_ feed: GeneratorView) -> FeedSource {
        FeedSource(kind: .custom,
                   label: FeedSource.cleanLabel(feed.displayName),
                   uri: feed.uri,
                   acceptsInteractions: feed.acceptsInteractions,
                   avatar: feed.avatar)
    }

    static func cleanLabel(_ displayName: String?) -> String {
        let cleaned = (displayName ?? "").strippingEmojis
        return cleaned.isEmpty ? "Feed" : cleaned
    }
}

extension String {
    /// Feed titles often start with a decorative emoji (▶️Videos For You) — drop those for the UI.
    var strippingEmojis: String {
        let filtered = unicodeScalars.filter { scalar in
            if scalar.value == 0xFE0F || scalar.value == 0x200D { return false }
            if scalar.properties.isEmojiModifier { return false }
            if scalar.properties.isEmojiPresentation { return false }
            if scalar.properties.isEmoji,
               scalar.properties.generalCategory == .otherSymbol { return false }
            return true
        }
        return String(String.UnicodeScalarView(filtered))
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

// MARK: - Display preference enums (parity with artsky contexts)

enum CardViewMode: String, CaseIterable, Codable {
    case full, oneColumn, artOnly, minimalist
    var label: String {
        switch self {
        case .full: "Grid"
        case .oneColumn: "Timeline"
        case .artOnly: "Photo Feed"
        case .minimalist: "Compact"
        }
    }
    var icon: String {
        switch self {
        // Two columns side by side, which is what the grid actually looks like.
        case .full: "square.grid.2x2"
        case .oneColumn: "list.bullet.rectangle"
        case .artOnly: "photo.on.rectangle"
        case .minimalist: "square.grid.3x3"
        }
    }
    /// Full cards — author row, text and actions. One column is a full-width list
    /// (identity and text above the media, narrow gap between posts).
    var isFull: Bool { self == .full || self == .oneColumn }
    /// Columns this mode insists on, or nil to let the screen's width decide.
    var forcedColumns: Int? { self == .oneColumn || self == .artOnly ? 1 : nil }
}

enum MediaMode: String, CaseIterable, Codable {
    case all, media, video, text

    static let viewOptions: [MediaMode] = [.all, .media, .text]

    static func savedViewOption(_ value: String?) -> MediaMode {
        // Older versions offered a video-only filter in the eye menu.
        guard let mode = MediaMode(rawValue: value ?? "") else { return .all }
        return mode == .video ? .media : mode
    }

    var label: String {
        switch self {
        case .all: "All Posts"
        case .media: "Media Posts"
        case .video: "Video Posts"
        case .text: "Text Only"
        }
    }
    var icon: String {
        switch self {
        case .all: "square.stack"
        case .media: "photo"
        case .video: "play.rectangle"
        case .text: "text.alignleft"
        }
    }
    /// Modes that show only posts carrying media — cards let the media speak and drop the text.
    var postFilter: MediaMode { self == .text ? .all : self }
    var isMediaOnly: Bool { self == .media || self == .video }
}

enum NsfwPreference: String, CaseIterable, Codable {
    case sfw, blurred, nsfw
    var label: String {
        switch self {
        case .sfw: "SFW"
        case .blurred: "Blurred"
        case .nsfw: "NSFW"
        }
    }
    var icon: String {
        switch self {
        case .sfw: "eye.slash"
        case .blurred: "drop.halffull"
        case .nsfw: "eye"
        }
    }
}

enum ThemeMode: String, CaseIterable, Codable {
    case system, light, dark
    var label: String { self == .system ? "Auto" : rawValue.capitalized }
    var colorScheme: ColorScheme? {
        switch self {
        case .system: nil
        case .light: .light
        case .dark: .dark
        }
    }
}

enum AppAccent: String, CaseIterable {
    case blue, teal, green, orange, pink, purple, indigo

    var label: String { rawValue.capitalized }
    var color: Color {
        switch self {
        case .blue: .blue
        case .teal: .teal
        case .green: .green
        case .orange: .orange
        case .pink: .pink
        case .purple: .purple
        case .indigo: .indigo
        }
    }
}

extension View {
    func appAccent(_ accent: AppAccent) -> some View {
        // Controls use tint. Rich text and custom fills also resolve Color.accentColor.
        self.accentColor(accent.color).tint(accent.color)
    }
}

// MARK: - Settings store

/// All user preferences. Persisted to UserDefaults — total footprint well under 200 KB.
/// Per-account preferences are keyed by DID like artsky's per-DID localStorage keys.
@MainActor
@Observable
final class AppSettings {
    private let d: UserDefaults
    var accountDid: String? {
        didSet { if oldValue != accountDid { loadAccountScoped() } }
    }

    // Global
    var accent: AppAccent { didSet { d.set(accent.rawValue, forKey: "appAccent") } }
    var theme: ThemeMode { didSet { d.set(theme.rawValue, forKey: "theme") } }
    var mediaMode: MediaMode {
        didSet {
            if mediaMode == .text, oldValue != .text {
                d.set(oldValue.rawValue, forKey: "beforeTextOnly")
            }
            d.set(mediaMode.rawValue, forKey: "mediaMode")
        }
    }
    // Settings and the eye panel share one selection, including after a relaunch.
    var textOnly: Bool {
        get { mediaMode == .text }
        set {
            guard newValue != textOnly else { return }
            let previous = MediaMode.savedViewOption(d.string(forKey: "beforeTextOnly"))
            mediaMode = newValue ? .text : (previous == .text ? .all : previous)
        }
    }
    var hideRepostsFromDids: [String] { didSet { d.set(hideRepostsFromDids, forKey: "hideRepostsFrom") } }

    // Per-account (falls back to guest keys when logged out)
    var cardView: CardViewMode { didSet { d.set(cardView.rawValue, forKey: key("cardView")) } }
    var nsfw: NsfwPreference { didSet { d.set(nsfw.rawValue, forKey: key("nsfw")) } }
    var activeBoardUri: String? { didSet { d.set(activeBoardUri, forKey: key("activeBoard")) } }
    private(set) var feedMix: [FeedMixEntry] {
        didSet { d.set(try? JSONEncoder().encode(feedMix), forKey: key("feedMix")) }
    }
    var feedMixEnabled: Bool { didSet { d.set(feedMixEnabled, forKey: key("feedMixEnabled")) } }
    /// One post at a time keeps its own feeds. Empty means it simply reads Home's.
    private(set) var onePostMix: [FeedMixEntry] {
        didSet { d.set(try? JSONEncoder().encode(onePostMix), forKey: key("onePostMix")) }
    }
    var selectedFeed: FeedSource {
        didSet { d.set(try? JSONEncoder().encode(selectedFeed), forKey: key("selectedFeed")) }
    }

    /// Masonry column count. There is deliberately no control for this — it was removed in
    /// 0.6.0 — but it does follow the width it's given, so a phone in landscape and an iPad
    /// get more columns instead of two absurdly wide ones. A portrait phone is still 2.
    static func columns(forWidth width: CGFloat) -> Int {
        switch width {
        case ..<500: 2
        case ..<820: 3
        case ..<1150: 4
        default: 5
        }
    }

    // Scrolling should neither redraw every card nor rebuild the entire read
    // history. Persist the same oldest-first array when the write settles.
    static let seenPostsMax = 2000
    @ObservationIgnored private var history: SeenPostHistory
    var seenPostUris: [String] {
        get { history.ordered }
        set {
            history = SeenPostHistory(newValue, capacity: Self.seenPostsMax)
            scheduleSeenPersist()
        }
    }
    var seenSnapshot: Set<String> { history.members }
    @ObservationIgnored private var seenPersistTask: Task<Void, Never>?
    @ObservationIgnored private var seenDeadline = ContinuousClock.now
    /// "Hide read posts", from the eye button's panel or by pressing and holding the eye.
    // Previous builds automatically saved false on every first launch, even
    // without a tap. Store an explicit opt-out from the new default per account.
    private var hidesReadPosts = true
    var hideSeen: Bool {
        get { hidesReadPosts }
        set {
            hidesReadPosts = newValue
            d.set(!newValue, forKey: key("showReadPosts"))
        }
    }

    /// Fullscreen outside Reels. Reels always start automatically.
    var videoAutoplay: Bool {
        didSet { d.set(videoAutoplay, forKey: "videoAutoplay") }
    }

    var reelCaptions: Bool {
        didSet { d.set(reelCaptions, forKey: "reelCaptions") }
    }

    /// Playing the current clip and scrolling away from it are independent choices.
    var videoAutoscroll: Bool {
        didSet { d.set(videoAutoscroll, forKey: "videoAutoscroll") }
    }

    /// Advance after a short pause on images and text in Flow.
    var flowAutoscroll: Bool {
        didSet { d.set(flowAutoscroll, forKey: "flowAutoscroll") }
    }

    private func key(_ name: String) -> String { "\(name):\(accountDid ?? "guest")" }

    init(defaults: UserDefaults = .standard) {
        d = defaults
        accent = AppAccent(rawValue: defaults.string(forKey: "appAccent") ?? "") ?? .blue
        theme = ThemeMode(rawValue: d.string(forKey: "theme") ?? "") ?? .system
        mediaMode = MediaMode.savedViewOption(d.string(forKey: "mediaMode"))
        hideRepostsFromDids = d.stringArray(forKey: "hideRepostsFrom") ?? []
        let seen = d.stringArray(forKey: "seenPosts") ?? []
        history = SeenPostHistory(seen, capacity: Self.seenPostsMax)
        videoAutoplay = d.object(forKey: "videoAutoplay") as? Bool ?? true
        reelCaptions = d.object(forKey: "reelCaptions") as? Bool ?? true
        videoAutoscroll = d.bool(forKey: "videoAutoscroll")
        flowAutoscroll = d.object(forKey: "flowAutoscroll") as? Bool ?? false
        // account-scoped defaults; loadAccountScoped() re-reads once the DID is known
        cardView = .full
        nsfw = .blurred
        activeBoardUri = nil
        feedMix = BuiltinFeeds.defaultHomeMix
        onePostMix = BuiltinFeeds.defaultOnePostMix
        feedMixEnabled = true
        selectedFeed = BuiltinFeeds.following
        loadAccountScoped()
    }

    private func loadAccountScoped() {
        hidesReadPosts = !d.bool(forKey: key("showReadPosts"))
        cardView = CardViewMode(rawValue: d.string(forKey: key("cardView")) ?? "") ?? .full
        nsfw = NsfwPreference(rawValue: d.string(forKey: key("nsfw")) ?? "") ?? .blurred
        activeBoardUri = d.string(forKey: key("activeBoard"))

        // Missing key → first launch for this account: Following + For You. An explicit empty
        // array is still treated as "use defaults" so upgrades from older builds that never
        // wrote a mix land on the new home split.
        func restoredMix(_ name: String) -> [FeedMixEntry]? {
            guard let data = d.data(forKey: key(name)),
                  let mix = try? JSONDecoder().decode([FeedMixEntry].self, from: data) else { return nil }
            // A legacy URI and its replacement can resolve to the same feed.
            let clean = Self.sanitized(mix, migrate: true)
            return clean.isEmpty ? nil : clean
        }
        if let mix = restoredMix("feedMix") {
            feedMix = mix
            feedMixEnabled = d.object(forKey: key("feedMixEnabled")) as? Bool ?? true
        } else {
            feedMix = BuiltinFeeds.defaultHomeMix
            feedMixEnabled = true
            d.set(try? JSONEncoder().encode(feedMix), forKey: key("feedMix"))
            d.set(true, forKey: key("feedMixEnabled"))
        }

        if let mix = restoredMix("onePostMix") {
            onePostMix = mix
        } else {
            // Never customized, or still on the old "follow Home" empty mix → Videos For You.
            onePostMix = BuiltinFeeds.defaultOnePostMix
            d.set(try? JSONEncoder().encode(onePostMix), forKey: key("onePostMix"))
        }

        if let data = d.data(forKey: key("selectedFeed")),
           let f = try? JSONDecoder().decode(FeedSource.self, from: data) {
            selectedFeed = Self.migratedSource(f)
        } else {
            selectedFeed = BuiltinFeeds.following
        }
    }

    // MARK: Feed mix
    //
    // The home feed is a blend. Every feed switched on carries a weight, and its slice of
    // the feed is that weight over the total — so switching a second feed on splits the
    // feed 50/50 by itself, a third makes it thirds, and so on. The panel's − / + buttons
    // are what move a feed off its even share; nothing else does.

    static let maxShare = FeedMixEntry.maxWeight

    /// What actually drives the home feed: the mix when it's on, the single selected feed
    /// otherwise. Never empty — there is always something to read.
    var activeFeeds: [FeedMixEntry] {
        guard feedMixEnabled else { return [FeedMixEntry(source: selectedFeed)] }
        // All assignments go through apply, account migration or the built-in defaults.
        return feedMix.isEmpty ? [FeedMixEntry(source: selectedFeed)] : feedMix
    }

    /// The feeds a channel is reading. One post at a time follows Home's until you pick feeds
    /// for it, and from then on it keeps its own — across launches, restarts and updates.
    func activeFeeds(for channel: FeedChannel) -> [FeedMixEntry] {
        switch channel {
        case .home: return activeFeeds
        case .onePost:
            return onePostHasOwnFeeds ? onePostMix : activeFeeds
        }
    }

    /// Text Only changes the presentation, never the chosen sources.
    var onePostHasOwnFeeds: Bool { !onePostMix.isEmpty }

    /// Puts one-post mode back on Home's feeds.
    func matchHomeFeeds() { onePostMix = [] }

    /// This feed's weight — 0 when it's off, 1 when it's on its even share.
    func share(of feed: FeedSource, in channel: FeedChannel = .home) -> Int {
        activeFeeds(for: channel).first { $0.source.id == feed.id }?.weight ?? 0
    }

    /// The slice of this channel's feed the one takes, as a percentage of the whole.
    func percent(of feed: FeedSource, in channel: FeedChannel = .home) -> Int {
        FeedShares(activeFeeds(for: channel)).percent(feed)
    }

    /// − / +. Zero switches the feed off; switching one on gives it the same weight as
    /// everything else already on, which is what makes a second feed an even 50/50.
    func setShare(_ share: Int, for feed: FeedSource, in channel: FeedChannel = .home) {
        let clamped = min(max(share, 0), Self.maxShare)
        // Starting from the channel's own feeds seeds the mix with what you were already reading,
        // so switching a second one on blends the two instead of replacing the first.
        var mix = activeFeeds(for: channel)
        if let i = mix.firstIndex(where: { $0.source.id == feed.id }) {
            if clamped == 0 { mix.remove(at: i) } else { mix[i].weight = clamped }
        } else if clamped > 0 {
            mix.append(FeedMixEntry(source: feed, weight: clamped))
        }
        // The last feed can't be switched off — there'd be nothing left to read.
        if mix.isEmpty { mix = [FeedMixEntry(source: feed)] }
        apply(mix, to: channel)
    }

    /// Makes this the only feed.
    func soloFeed(_ feed: FeedSource, in channel: FeedChannel = .home) {
        apply([FeedMixEntry(source: feed)], to: channel)
    }

    /// Tapping a feed switches it on or off, and everything left on splits the feed evenly: a
    /// second feed makes it 50/50, a third a third each, and switching one off hands its share
    /// back to the others in equal parts.
    func toggleFeed(_ feed: FeedSource, in channel: FeedChannel = .home) {
        var mix = activeFeeds(for: channel)
        if let i = mix.firstIndex(where: { $0.source.id == feed.id }) {
            // The last feed on stays on — there'd be nothing left to read.
            guard mix.count > 1 else { return }
            mix.remove(at: i)
        } else {
            mix.append(FeedMixEntry(source: feed))
        }
        apply(mix.map { FeedMixEntry(source: $0.source, weight: 1) }, to: channel)
    }

    func restoreMix(home: [FeedMixEntry], reels: [FeedMixEntry]) {
        guard !home.isEmpty else { return }
        apply(home, to: .home)
        apply(reels, to: .onePost)
    }

    private func apply(_ mix: [FeedMixEntry], to channel: FeedChannel) {
        let clean = Self.sanitized(mix)
        switch channel {
        case .home:
            feedMix = clean
            feedMixEnabled = true
            if let only = clean.first, clean.count == 1 { selectedFeed = only.source }
        case .onePost:
            onePostMix = clean
        }
    }

    /// Drops anything a half-written or migrated mix could leave behind — duplicate
    /// sources, feeds that were switched off, weights out of range — so a bad entry can't
    /// skew the split or show a feed twice.
    private static func sanitized(_ mix: [FeedMixEntry], migrate: Bool = false) -> [FeedMixEntry] {
        var seen = Set<String>()
        return mix.compactMap { entry in
            guard entry.weight > 0 else { return nil }
            let source = migrate ? migratedSource(entry.source) : cleanedSource(entry.source)
            guard seen.insert(source.id).inserted else { return nil }
            return FeedMixEntry(source: source, weight: entry.weight)
        }
    }

    /// Bluesky Discover → spacecowboy For You; strip emoji left in older saved labels.
    private static func migratedSource(_ source: FeedSource) -> FeedSource {
        if source.uri == BuiltinFeeds.legacyDiscoverURI {
            return BuiltinFeeds.forYou
        }
        return cleanedSource(source)
    }

    private static func cleanedSource(_ source: FeedSource) -> FeedSource {
        var source = source
        if source.kind == .custom {
            source.label = FeedSource.cleanLabel(source.label)
        }
        return source
    }

    func markSeen(_ uri: String) {
        if history.insert(uri) { scheduleSeenPersist() }
    }

    func hasSeen(_ uri: String) -> Bool { history.members.contains(uri) }

    func clearSeen() {
        history = SeenPostHistory([], capacity: Self.seenPostsMax)
        seenPersistTask?.cancel()
        seenPersistTask = nil
        d.set([] as [String], forKey: "seenPosts")
    }

    private func scheduleSeenPersist() {
        // During a fling just extend the deadline. One sleeper per burst,
        // even when multiple columns leave the screen on the same frame.
        seenDeadline = .now + .milliseconds(750)
        guard seenPersistTask == nil else { return }
        seenPersistTask = Task { @MainActor in
            while seenDeadline > .now {
                do { try await Task.sleep(until: seenDeadline, clock: .continuous) }
                catch { return }
            }
            guard !Task.isCancelled else { return }
            seenPersistTask = nil
            d.set(seenPostUris, forKey: "seenPosts")
        }
    }
}

/// FIFO of distinct post URIs. Only persistence needs a linearized copy.
struct SeenPostHistory {
    let capacity: Int
    private var ring: [String] = []
    private var head = 0
    private(set) var members = Set<String>()

    init(_ values: [String], capacity: Int) {
        precondition(capacity > 0)
        self.capacity = capacity
        for uri in values { insert(uri) }
    }

    @discardableResult
    mutating func insert(_ uri: String) -> Bool {
        guard members.insert(uri).inserted else { return false }
        if ring.count == capacity {
            members.remove(ring[head])
            ring[head] = uri
            head = (head + 1) % capacity
        } else {
            ring.append(uri)
        }
        return true
    }

    var ordered: [String] {
        guard head != 0 else { return ring }
        return Array(ring[head...] + ring[..<head])
    }
}
