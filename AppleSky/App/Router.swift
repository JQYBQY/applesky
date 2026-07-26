import SwiftUI

/// Everything that can be pushed onto a navigation stack.
enum Destination: Hashable {
    case post(uri: String)
    case profile(actor: String)
    case tag(String)
    case board(did: String, rkey: String)
    case boardsOf(actor: String)
    case quotes(uri: String)
    case followers(actor: String)
    case following(actor: String)
    case convo(id: String, title: String)
    case notifications
    case settings
    case blockedAndMuted
    case mutedWords
    case feedManager
}

/// Home / Boards / Search. Notifications and the profile live in the account panel
/// behind the top-right avatar button instead of taking their own tabs.
enum AppTab: Hashable {
    case home, boards, search
}

@MainActor
@Observable
final class Router {
    var tab: AppTab = .home
    var homePath: [Destination] = []
    var boardsPath: [Destination] = []
    var searchPath: [Destination] = []

    /// Sheets presented app-wide.
    var showingLogin = false
    var showingCompose = false
    var composeQuoting: PostView? = nil
    var showingChat = false
    /// Top-right avatar button: notifications + profile + accounts.
    var showingAccountPanel = false
    /// Liquid Glass quick-settings rail floating over the feed.
    var showingQuickSettings = false
    /// Link opened in the in-app browser, with the post that shared it.
    var browserRequest: BrowserRequest? = nil
    /// Home tab re-tap: feed hides seen posts + scrolls to top (artsky Home-click parity).
    var homeRetapSignal = 0

    /// True when the visible tab's stack is at its root (no back gesture to conflict with).
    var currentPathIsEmpty: Bool {
        switch tab {
        case .home: homePath.isEmpty
        case .boards: boardsPath.isEmpty
        case .search: searchPath.isEmpty
        }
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
        case .home: homePath.append(d)
        case .boards: boardsPath.append(d)
        case .search: searchPath.append(d)
        }
    }

    /// Push from inside a sheet: close it first, then navigate on the visible stack.
    func pushDismissingSheets(_ d: Destination) {
        showingAccountPanel = false
        showingChat = false
        push(d)
    }

    /// Handles applesky-mention:// and applesky-tag:// links from rich text; web links open externally.
    func handle(url: URL) -> OpenURLAction.Result {
        switch url.scheme {
        case RichText.mentionScheme:
            if let did = url.host() { push(.profile(actor: did)); return .handled }
        case RichText.tagScheme:
            let tag = url.lastPathComponent.removingPercentEncoding ?? url.lastPathComponent
            if !tag.isEmpty, tag != "/" { push(.tag(tag)); return .handled }
        default:
            break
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
        case .boardsOf(let actor): BoardsScreen(actor: actor)
        case .quotes(let uri): QuotesScreen(uri: uri)
        case .followers(let actor): FollowListScreen(actor: actor, mode: .followers)
        case .following(let actor): FollowListScreen(actor: actor, mode: .following)
        case .convo(let id, let title): ConvoScreen(convoId: id, title: title)
        case .notifications: NotificationsScreen()
        case .settings: SettingsScreen()
        case .blockedAndMuted: BlockedAndMutedScreen()
        case .mutedWords: MutedWordsScreen()
        case .feedManager: FeedManagerScreen()
        }
    }
}
