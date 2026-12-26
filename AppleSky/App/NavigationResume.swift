import Foundation

/// The bottom bar, left to right. `compose` is a button that lives in the bar: tapping it
/// opens the composer over whatever tab you're on, and it never becomes the selected tab.
/// The old Messages tab value is retained for decoding saved navigation.
enum AppTab: String, Codable {
    case home, search, compose, notifications, profile, messages
}

/// Physical page order. Preserve old raw values in navigation snapshots.
enum HomePane: String, Codable, CaseIterable {
    case boards, threads, feed, immersive

    /// Initial offset is a fraction of the scrollable distance, not the content width.
    var initialFraction: CGFloat {
        CGFloat(Self.allCases.firstIndex(of: self) ?? 0) / CGFloat(max(1, Self.allCases.count - 1))
    }
}

/// Rows in the iPad sidebar. On a phone the bottom bar carries the main destinations and
/// the rest live behind the account button.
enum SidebarItem: String, CaseIterable, Codable {
    case home, search, notifications, messages, profile, boards, savedThreads, lists, settings
}

/// Keep only stable identifiers. Live profile requests, playback closures, private
/// message contents and external browser URLs never enter the navigation file.
enum SavedScreen: Codable, Equatable {
    case forumTopic(String)
    case post(String), profile(String), tag(String), search(String), trend(String, String)
    case board(String, String), boards, boardsOf(String), quotes(String)
    case related(String), followers(String), following(String), convo(String)
    case messages, savedThreads, notifications, newPostNotifications, settings, moderationSettings, feedManager
    case feed(String), list(String), lists(String), starterPack(String), starterPacks(String)
    case account, bookmarks, notificationSettings, translationSettings

    init?(_ destination: Destination) {
        switch destination {
        case .post(let uri, _): self = .post(uri)
        case .profile(let actor, _): self = .profile(actor)
        case .tag(let tag): self = .tag(tag)
        case .search(let query): self = .search(query)
        case .trend(let title, let feed): self = .trend(title, feed)
        case .board(let did, let key): self = .board(did, key)
        case .boards: self = .boards
        case .boardsOf(let actor): self = .boardsOf(actor)
        case .quotes(let uri): self = .quotes(uri)
        case .related(let uri, _): self = .related(uri)
        case .followers(let actor): self = .followers(actor)
        case .following(let actor): self = .following(actor)
        case .convo(let id, _): self = .convo(id)
        case .messages: self = .messages
        case .savedThreads: self = .savedThreads
        case .forumTopic(let uri): self = .forumTopic(uri)
        case .notifications: self = .notifications
        case .newPostNotifications: self = .newPostNotifications
        case .settings: self = .settings
        case .moderationSettings: self = .moderationSettings
        case .feedManager: self = .feedManager
        case .feed(let uri): self = .feed(uri)
        case .list(let uri): self = .list(uri)
        case .lists(let actor): self = .lists(actor)
        case .starterPack(let uri): self = .starterPack(uri)
        case .starterPacks(let actor): self = .starterPacks(actor)
        case .account: self = .account
        case .bookmarks: self = .bookmarks
        case .notificationSettings: self = .notificationSettings
        case .translationSettings: self = .translationSettings
        case .linkPosts, .appPasswords, .library: return nil
        }
    }

    func destination(viewer: String?) -> Destination {
        switch self {
        case .post(let uri): .post(uri: uri)
        case .profile(let actor): .profile(actor: actor)
        case .tag(let tag): .tag(tag)
        case .search(let query): .search(query: query)
        case .trend(let title, let feed): .trend(title: title, feed: feed)
        case .board(let did, let key): .board(did: did, rkey: key)
        case .boards: .boards
        case .boardsOf(let actor): .boardsOf(actor: actor)
        case .quotes(let uri): .quotes(uri: uri)
        case .related(let uri): .related(uri: uri, account: viewer)
        case .followers(let actor): .followers(actor: actor)
        case .following(let actor): .following(actor: actor)
        case .convo(let id): .convo(id: id, title: "Messages")
        case .messages: .messages
        case .savedThreads: .savedThreads
        case .forumTopic(let uri): .forumTopic(uri: uri)
        case .notifications: .notifications
        case .newPostNotifications: .newPostNotifications
        case .settings: .settings
        case .moderationSettings: .moderationSettings
        case .feedManager: .feedManager
        case .feed(let uri): .feed(uri: uri)
        case .list(let uri): .list(uri: uri)
        case .lists(let actor): .lists(actor: actor)
        case .starterPack(let uri): .starterPack(uri: uri)
        case .starterPacks(let actor): .starterPacks(actor: actor)
        case .account: .account
        case .bookmarks: .bookmarks
        case .notificationSettings: .notificationSettings
        case .translationSettings: .translationSettings
        }
    }
}

struct NavigationResume: Codable, Equatable {
    let viewer: String?
    private(set) var tab: AppTab
    private(set) var sidebar: SidebarItem
    let pane: HomePane
    let feedItem: String?
    let flowItem: String?
    private(set) var screens: [SavedScreen]
    struct ProfileSection: Codable, Equatable {
        let actor: String
        let section: String
    }
    var profileSection: ProfileSection?
    var notificationFilter: String?

    init(viewer: String?, tab: AppTab, sidebar: SidebarItem, pane: HomePane,
         feedItem: String?, flowItem: String?, path: [Destination], browserPost: String?) {
        self.viewer = viewer
        self.tab = tab
        self.sidebar = sidebar
        self.pane = pane
        self.feedItem = feedItem
        self.flowItem = flowItem
        var stack = path.compactMap(SavedScreen.init)
        if let browserPost, stack.last != .post(browserPost) { stack.append(.post(browserPost)) }
        screens = Array(stack.suffix(12))
    }

    static let file = URL.cachesDirectory.appending(path: "navigation-v1.json")

    // Routine scroll checkpoints must not make a frame wait on an atomic
    // file replacement. Keep lifecycle saves and clears ordered with them.
    private static let writes = DispatchQueue(label: "navigation-checkpoints", qos: .utility)

    func checkpoint(to url: URL = file) {
        Self.writes.async { write(to: url) }
    }

    func save(to url: URL = file) {
        Self.writes.sync { write(to: url) }
    }

    private func write(to url: URL) {
        guard let data = try? JSONEncoder().encode(self) else { return }
        try? data.write(to: url, options: [.atomic, .completeFileProtection])
    }

    static func load(viewer: String?, from url: URL = file) -> Self? {
        guard let data = writes.sync(execute: { try? Data(contentsOf: url) }) else { return nil }
        guard var saved = try? JSONDecoder().decode(Self.self, from: data),
              saved.viewer == viewer, saved.tab != .compose, saved.screens.count <= 12 else { return nil }
        if saved.tab == .messages {
            saved.tab = .home
            saved.sidebar = .home
            saved.screens = [.messages] + saved.screens.suffix(11)
        } else if saved.tab == .home, saved.sidebar == .home, saved.screens.first == .notifications {
            saved.tab = .notifications
            saved.screens.removeFirst()
        }
        return saved
    }

    static func clear(at url: URL = file) {
        writes.sync { try? FileManager.default.removeItem(at: url) }
    }
}
