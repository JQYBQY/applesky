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

struct FeedMixEntry: Codable, Hashable, Sendable {
    var source: FeedSource
    var percent: Int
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
    /// Compact form for the drawer's one-tap pills.
    var short: String {
        switch self {
        case .full: "Full"
        case .artOnly: "Art"
        case .minimalist: "Minimal"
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
    var short: String {
        switch self {
        case .all: "All"
        case .media: "Media"
        case .video: "Video"
        case .text: "Text"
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
    var short: String { label }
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

    /// Masonry column count. Fixed: the per-feed column control was removed in favour of
    /// the three one-tap view toggles.
    static let feedColumns = 2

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
            feedMix = mix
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

    func markSeen(_ uri: String) {
        if seenPostUris.last != uri && !seenPostUris.contains(uri) { seenPostUris.append(uri) }
    }

    func clearSeen() {
        seenPostUris = []
        hideSeen = false
    }
}
