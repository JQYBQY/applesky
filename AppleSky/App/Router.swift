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
    case blockedAndMuted
    case mutedWords
    case feedManager
}

enum AppTab: Hashable {
    case home, search, boards, notifications, profile
}

@MainActor
@Observable
final class Router {
    var tab: AppTab = .home
    var homePath: [Destination] = []
    var searchPath: [Destination] = []
    var boardsPath: [Destination] = []
    var notificationsPath: [Destination] = []
    var profilePath: [Destination] = []

    /// Sheets presented app-wide.
    var showingLogin = false
    var showingCompose = false
    var composeQuoting: PostView? = nil
    var showingChat = false
    /// Home tab re-tap: feed hides seen posts + scrolls to top (artsky Home-click parity).
    var homeRetapSignal = 0

    func push(_ d: Destination) {
        switch tab {
        case .home: homePath.append(d)
        case .search: searchPath.append(d)
        case .boards: boardsPath.append(d)
        case .notifications: notificationsPath.append(d)
        case .profile: profilePath.append(d)
        }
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
        case .blockedAndMuted: BlockedAndMutedScreen()
        case .mutedWords: MutedWordsScreen()
        case .feedManager: FeedManagerScreen()
        }
    }
}
