import SwiftUI

/// Everything that can be pushed onto a navigation stack.
enum Destination: Hashable {
    case post(uri: String)
    case profile(actor: String)
    case tag(String)
    case board(did: String, rkey: String)
    case boards
    case boardsOf(actor: String)
    case quotes(uri: String)
    case followers(actor: String)
    case following(actor: String)
    case convo(id: String, title: String)
    case savedThreads
    case notifications
    case settings
    case blockedAndMuted
    case mutedWords
    case feedManager
    case feed(uri: String)
    case list(uri: String)
    case lists(actor: String)
    case starterPack(uri: String)
    case starterPacks(actor: String)
    case labelers
    case account
    case appPasswords
    case bookmarks
    case notificationSettings
    case translationSettings
}

/// The bottom bar, left to right. `compose` is a button that lives in the bar: tapping it
/// opens the composer over whatever tab you're on, and it never becomes the selected tab.
/// Messages, boards and settings stay behind the account button.
enum AppTab: Hashable {
    case home, search, compose, notifications, profile
}

@MainActor
@Observable
final class Router {
    var tab: AppTab = .home
    var homePath: [Destination] = []
    var searchPath: [Destination] = []
    var notificationsPath: [Destination] = []
    var profilePath: [Destination] = []

    /// Sheets presented app-wide.
    var showingLogin = false
    /// The composer is one screen for everything — new posts, replies, quotes, drafts and
    /// anything shared in from another app. Non-nil means it's up.
    var composeRequest: ComposeRequest? = nil
    var showingChat = false
    /// Top-right avatar button: notifications + profile + accounts.
    var showingAccountPanel = false
    /// Liquid Glass quick-settings rail floating over the feed.
    var showingQuickSettings = false
    /// Link opened in the in-app browser, with the post that shared it.
    var browserRequest: BrowserRequest? = nil
    /// Home tab re-tap: feed hides seen posts + scrolls to top (artsky Home-click parity).
    var homeRetapSignal = 0
    /// A bsky.app / at:// link waiting to be resolved into a screen. RootView owns the
    /// resolution because it needs the session; the router only records the intent.
    var pendingLink: URL? = nil
    /// Shown while a link that needs a handle→DID round trip is resolving.
    var resolvingLink = false

    /// True when the visible tab's stack is at its root (no back gesture to conflict with).
    var currentPathIsEmpty: Bool {
        switch tab {
        // `compose` is never actually selected; it shares Home's stack for completeness.
        case .home, .compose: homePath.isEmpty
        case .search: searchPath.isEmpty
        case .notifications: notificationsPath.isEmpty
        case .profile: profilePath.isEmpty
        }
    }

    func compose(replyingTo: PostView? = nil, quoting: PostView? = nil, text: String = "") {
        composeRequest = ComposeRequest(replyingTo: replyingTo, quoting: quoting, initialText: text)
    }

    /// Open a web link inside the app, keeping the sharing post docked below it.
    func openBrowser(url: URL, post: PostView?) {
        browserRequest = BrowserRequest(url: url, post: post)
    }

    func push(_ d: Destination) {
        showingQuickSettings = false
        // Navigating away from a docked post leaves the browser behind.
        browserRequest = nil
        switch tab {
        case .home, .compose: homePath.append(d)
        case .search: searchPath.append(d)
        case .notifications: notificationsPath.append(d)
        case .profile: profilePath.append(d)
        }
    }

    /// Push from inside a sheet: close it first, then navigate on the visible stack.
    func pushDismissingSheets(_ d: Destination) {
        showingAccountPanel = false
        showingChat = false
        push(d)
    }

    /// Queue a Bluesky link for opening inside the app.
    func open(url: URL) {
        pendingLink = url
    }

    /// Handles applesky-mention:// and applesky-tag:// links from rich text, plus any
    /// bsky.app / at:// link, which opens natively instead of in a browser.
    func handle(url: URL) -> OpenURLAction.Result {
        switch url.scheme {
        case RichText.mentionScheme:
            if let did = url.host() { push(.profile(actor: did)); return .handled }
        case RichText.tagScheme:
            let tag = url.lastPathComponent.removingPercentEncoding ?? url.lastPathComponent
            if !tag.isEmpty, tag != "/" { push(.tag(tag)); return .handled }
        default:
            if BskyLink.handles(url) { open(url: url); return .handled }
        }
        return .systemAction
    }
}

/// Shared destination mapping used by every tab's NavigationStack.
struct DestinationView: View {
    let destination: Destination

    var body: some View {
        switch destination {
        case .post(let uri): PostDetailScreen(uri: uri)
        case .profile(let actor): ProfileScreen(actor: actor)
        case .tag(let tag): TagScreen(tag: tag)
        case .board(let did, let rkey): BoardDetailScreen(did: did, rkey: rkey)
        case .boards: BoardsScreen(actor: nil)
        case .boardsOf(let actor): BoardsScreen(actor: actor)
        case .quotes(let uri): QuotesScreen(uri: uri)
        case .followers(let actor): FollowListScreen(actor: actor, mode: .followers)
        case .following(let actor): FollowListScreen(actor: actor, mode: .following)
        case .convo(let id, let title): ConvoScreen(convoId: id, title: title)
        case .savedThreads: SavedThreadsScreen()
        case .notifications: NotificationsScreen()
        case .settings: SettingsScreen()
        case .blockedAndMuted: BlockedAndMutedScreen()
        case .mutedWords: MutedWordsScreen()
        case .feedManager: FeedManagerScreen()
        case .feed(let uri): FeedTimelineScreen(uri: uri)
        case .translationSettings: TranslationSettingsScreen()
        case .list(let uri): ListScreen(uri: uri)
        case .lists(let actor): ListsScreen(actor: actor)
        case .starterPack(let uri): StarterPackScreen(uri: uri)
        case .starterPacks(let actor): StarterPacksScreen(actor: actor)
        case .labelers: LabelersScreen()
        case .account: AccountScreen()
        case .appPasswords: AppPasswordsScreen()
        case .bookmarks: BookmarksScreen()
        case .notificationSettings: NotificationSettingsScreen()
        }
    }
}
