import Foundation
import SwiftUI

// MARK: - Feed source model (parity with artsky's FeedSource / FeedMixEntry)

enum FeedKind: String, Codable, Sendable { case timeline, custom }

struct FeedSource: Codable, Hashable, Identifiable, Sendable {
    var kind: FeedKind
    var label: String
    var uri: String?
    var acceptsInteractions: Bool?
    var id: String { uri ?? "timeline" }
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

enum BuiltinFeeds {
    static let following = FeedSource(kind: .timeline, label: "Following")
    static let forYou = FeedSource(kind: .custom, label: "For You",
        uri: "at://did:plc:z72i7hdynmk6r22z27h6tvur/app.bsky.feed.generator/whats-hot")
    static let popularWithFriends = FeedSource(kind: .custom, label: "Popular With Friends",
        uri: "at://did:plc:z72i7hdynmk6r22z27h6tvur/app.bsky.feed.generator/with-friends")
    static let art = FeedSource(kind: .custom, label: "Art",
        uri: "at://did:plc:z72i7hdynmk6r22z27h6tvur/app.bsky.feed.generator/art")

    static let guestSources = [following, forYou, popularWithFriends, art]
}

/// Curated artist accounts for the logged-out feed (same list as artsky's guestFeed.ts).
enum GuestFeed {
    static let accounts: [(handle: String, label: String)] = [
        ("oseanworld.bsky.social", "Osean World"), ("sssvvv.bsky.social", "sssvvv"),
        ("poiandkeely.bsky.social", "Poi and Keely"), ("shio-to-no.bsky.social", "Shio To No"),
        ("asteroidill.bsky.social", "Asteroidill"), ("kianamai.bsky.social", "Kianamai"),
        ("catsuka.bsky.social", "Catsuka"), ("discountvillain.bsky.social", "Discount Villain"),
        ("gaya20001026.bsky.social", "Ga Ya"), ("onepiececolor.bsky.social", "ONE PIECE"),
        ("minbitt.bsky.social", "Minbitt"), ("pyawakit.bsky.social", "Pyawakit"),
        ("goomyloid.bsky.social", "Goomyloid"), ("saredd99.bsky.social", "Saredd99"),
        ("sarenstone.com", "SAREN"), ("certly.bsky.social", "Certly"),
        ("cardbordtoaster.bsky.social", "Toaster"), ("bemmpo.bsky.social", "Bemmpo"),
    ]
}

// MARK: - Display preference enums (parity with artsky contexts)

enum CardViewMode: String, CaseIterable, Codable {
    case full, artOnly, minimalist
    var label: String {
        switch self {
        case .full: "Full Cards"
        case .artOnly: "Art Only"
        case .minimalist: "Minimalist"
        }
    }
    var icon: String {
        switch self {
        case .full: "rectangle.grid.1x2"
        case .artOnly: "photo"
        case .minimalist: "rectangle"
        }
    }
}

enum MediaMode: String, CaseIterable, Codable {
    case all, media, video, text
    var label: String {
        switch self {
        case .all: "All Posts"
        case .media: "Media Posts"
        case .video: "Video Posts"
        case .text: "Text Posts"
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
    var label: String { rawValue.capitalized }
    var colorScheme: ColorScheme? {
        switch self {
        case .system: nil
        case .light: .light
        case .dark: .dark
        }
    }
}

// MARK: - Settings store

/// All user preferences. Persisted to UserDefaults — total footprint well under 200 KB.
/// Per-account preferences are keyed by DID like artsky's per-DID localStorage keys.
@MainActor
@Observable
final class AppSettings {
    private let d = UserDefaults.standard
    var accountDid: String? {
        didSet { if oldValue != accountDid { loadAccountScoped() } }
    }

    // Global
    var theme: ThemeMode { didSet { d.set(theme.rawValue, forKey: "theme") } }
    var mediaMode: MediaMode { didSet { d.set(mediaMode.rawValue, forKey: "mediaMode") } }
    var hideRepostsFromDids: [String] { didSet { d.set(hideRepostsFromDids, forKey: "hideRepostsFrom") } }

    // Per-account (falls back to guest keys when logged out)
    var cardView: CardViewMode { didSet { d.set(cardView.rawValue, forKey: key("cardView")) } }
    var nsfw: NsfwPreference { didSet { d.set(nsfw.rawValue, forKey: key("nsfw")) } }
    var activeBoardUri: String? { didSet { d.set(activeBoardUri, forKey: key("activeBoard")) } }
    var feedMix: [FeedMixEntry] {
        didSet { d.set(try? JSONEncoder().encode(feedMix), forKey: key("feedMix")) }
    }
    var feedMixEnabled: Bool { didSet { d.set(feedMixEnabled, forKey: key("feedMixEnabled")) } }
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

    // Seen posts (capped ring, parity with artsky's 2000-URI cap)
    static let seenPostsMax = 2000
    var seenPostUris: [String] {
        didSet {
            if seenPostUris.count > Self.seenPostsMax { seenPostUris.removeFirst(seenPostUris.count - Self.seenPostsMax) }
            d.set(seenPostUris, forKey: "seenPosts")
        }
    }
    /// When true the feed hides already-seen posts (Home re-tap).
    var hideSeen = false

    private func key(_ name: String) -> String { "\(name):\(accountDid ?? "guest")" }

    init() {
        theme = ThemeMode(rawValue: d.string(forKey: "theme") ?? "") ?? .system
        mediaMode = MediaMode(rawValue: d.string(forKey: "mediaMode") ?? "") ?? .all
        hideRepostsFromDids = d.stringArray(forKey: "hideRepostsFrom") ?? []
        seenPostUris = d.stringArray(forKey: "seenPosts") ?? []
        // account-scoped defaults; loadAccountScoped() re-reads once the DID is known
        cardView = .full
        nsfw = .blurred
        activeBoardUri = nil
        feedMix = []
        feedMixEnabled = false
        selectedFeed = BuiltinFeeds.following
        loadAccountScoped()
    }

    private func loadAccountScoped() {
        cardView = CardViewMode(rawValue: d.string(forKey: key("cardView")) ?? "") ?? .full
        nsfw = NsfwPreference(rawValue: d.string(forKey: key("nsfw")) ?? "") ?? .blurred
        activeBoardUri = d.string(forKey: key("activeBoard"))
        if let data = d.data(forKey: key("feedMix")),
           let mix = try? JSONDecoder().decode([FeedMixEntry].self, from: data) {
            feedMix = Self.sanitized(mix)
        } else {
            feedMix = []
        }
        feedMixEnabled = d.bool(forKey: key("feedMixEnabled"))
        if let data = d.data(forKey: key("selectedFeed")),
           let f = try? JSONDecoder().decode(FeedSource.self, from: data) {
            selectedFeed = f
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
        let on = feedMix.filter { $0.weight > 0 }
        return on.isEmpty ? [FeedMixEntry(source: selectedFeed)] : on
    }

    /// This feed's weight — 0 when it's off, 1 when it's on its even share.
    func share(of feed: FeedSource) -> Int {
        activeFeeds.first { $0.source.id == feed.id }?.weight ?? 0
    }

    /// The slice of the home feed this one takes, as a percentage of the whole.
    func percent(of feed: FeedSource) -> Int {
        let entries = activeFeeds
        let total = entries.reduce(0) { $0 + $1.weight }
        guard total > 0, let weight = entries.first(where: { $0.source.id == feed.id })?.weight else { return 0 }
        return Int((Double(weight) * 100 / Double(total)).rounded())
    }

    /// − / +. Zero switches the feed off; switching one on gives it the same weight as
    /// everything else already on, which is what makes a second feed an even 50/50.
    func setShare(_ share: Int, for feed: FeedSource) {
        let clamped = min(max(share, 0), Self.maxShare)
        // Starting from `activeFeeds` seeds the mix with the feed you were already reading,
        // so switching a second one on blends the two instead of replacing the first.
        var mix = activeFeeds
        if let i = mix.firstIndex(where: { $0.source.id == feed.id }) {
            if clamped == 0 { mix.remove(at: i) } else { mix[i].weight = clamped }
        } else if clamped > 0 {
            mix.append(FeedMixEntry(source: feed, weight: clamped))
        }
        // The last feed can't be switched off — there'd be nothing left to read.
        if mix.isEmpty { mix = [FeedMixEntry(source: feed)] }
        apply(mix)
    }

    /// Makes this the only feed.
    func soloFeed(_ feed: FeedSource) { apply([FeedMixEntry(source: feed)]) }

    private func apply(_ mix: [FeedMixEntry]) {
        feedMix = Self.sanitized(mix)
        feedMixEnabled = true
        if let only = feedMix.first, feedMix.count == 1 { selectedFeed = only.source }
    }

    /// Drops anything a half-written or migrated mix could leave behind — duplicate
    /// sources, feeds that were switched off, weights out of range — so a bad entry can't
    /// skew the split or show a feed twice.
    private static func sanitized(_ mix: [FeedMixEntry]) -> [FeedMixEntry] {
        var seen = Set<String>()
        return mix.compactMap { entry in
            guard entry.weight > 0, seen.insert(entry.source.id).inserted else { return nil }
            return FeedMixEntry(source: entry.source, weight: entry.weight)
        }
    }

    func markSeen(_ uri: String) {
        if seenPostUris.last != uri && !seenPostUris.contains(uri) { seenPostUris.append(uri) }
    }

    func clearSeen() {
        seenPostUris = []
        hideSeen = false
    }
}
