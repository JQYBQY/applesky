import SwiftUI

/// Everything that can be pushed onto a navigation stack.
enum Destination: Hashable {
    case library(LibraryRoute)
    case post(uri: String)
    case profile(actor: String, arrival: ProfileArrival? = nil)
    case tag(String)
    /// Post search results (trending topic, typed query) with Top / Latest.
    case search(query: String)
    case trend(title: String, feed: String?)
    case board(did: String, rkey: String)
    case boards
    case boardsOf(actor: String)
    case quotes(uri: String)
    case linkPosts(url: String)
    case related(uri: String, account: String?)
    case followers(actor: String)
    case following(actor: String)
    case convo(id: String, title: String)
    case messages
    case savedThreads
    case forumTopic(uri: String)
    case notifications
    case newPostNotifications
    case settings
    case moderationSettings
    case feedManager
    case feed(uri: String)
    case list(uri: String)
    case lists(actor: String)
    case starterPack(uri: String)
    case starterPacks(actor: String)
    case account
    case appPasswords
    case bookmarks
    case notificationSettings
    case translationSettings
}

@MainActor
@Observable
final class Router {
    var tab: AppTab = .home
    var sidebar: SidebarItem? = .home
    var homePane: HomePane = .feed
    var forumOrder = ForumOrder.mix
    var forumRequest: UUID?
    var forumSelection = ForumFilter.all
    var showCommunities = false
    func openForum(_ filter: ForumFilter, communities: Bool = false) {
        tab = .home
        sidebar = .home
        homePath.removeAll()
        homePane = .threads
        forumSelection = filter
        showCommunities = communities
        forumRequest = UUID()
    }
    var feedItem: String?
    var flowItem: String?
    @ObservationIgnored var pendingFeedItem: String?
    @ObservationIgnored var pendingFlowItem: String?

    var homePath: [Destination] = []
    var searchPath: [Destination] = []
    var notificationsPath: [Destination] = []
    var profilePath: [Destination] = []

    private(set) var viewer: String?
    var profileSection: NavigationResume.ProfileSection?
    @ObservationIgnored var pendingProfileSection: NavigationResume.ProfileSection?
    var notificationFilter: String?
    private(set) var notificationVisit = 0
    private(set) var notificationCache = NotificationCache()

    func openNotificationAlert(wide: Bool) {
        notificationFilter = nil
        notificationVisit += 1
        if wide {
            sidebar = .notifications
            homePath.removeAll()
        } else {
            tab = .notifications
            notificationsPath.removeAll()
            showingQuickSettings = false
            browserRequest = nil
            postInfoRequest = nil
        }
    }

    /// Only the window router restores state. Sheets create their own empty routers.
    func restore(for did: String?, from url: URL = NavigationResume.file) {
        if did != viewer { notificationCache = NotificationCache() }
        viewer = did
        guard let state = NavigationResume.load(viewer: did, from: url) else { return }
        profileSection = state.profileSection
        pendingProfileSection = state.profileSection
        notificationFilter = state.notificationFilter
        tab = state.tab
        sidebar = state.sidebar
        homePane = state.pane
        feedItem = state.feedItem
        pendingFeedItem = state.feedItem
        flowItem = state.flowItem
        pendingFlowItem = state.flowItem
        let path = state.screens.map { $0.destination(viewer: did) }
        switch tab {
        case .home, .compose, .messages: homePath = path
        case .search: searchPath = path
        case .profile: profilePath = path
        case .notifications: notificationsPath = path
        }
    }

    func location(wide: Bool) -> NavigationResume {
        let selected = wide ? AppTab.home : tab
        let path = switch selected {
        case .home, .compose, .messages: homePath
        case .search: searchPath
        case .profile: profilePath
        case .notifications: notificationsPath
        }
        var result = NavigationResume(viewer: viewer, tab: selected, sidebar: sidebar ?? .home,
                                      pane: homePane, feedItem: feedItem, flowItem: flowItem,
                                      path: path, browserPost: browserRequest?.post?.uri)
        if let profileSection,
           result.screens.contains(.profile(profileSection.actor)) ||
            ((wide ? sidebar == .profile : selected == .profile) && profileSection.actor == viewer) {
            result.profileSection = profileSection
        }
        if (wide ? sidebar == .notifications : selected == .notifications) || result.screens.contains(.notifications) {
            result.notificationFilter = notificationFilter
        }
        return result
    }

    @ObservationIgnored private var switchKeepingLocation: String?

    func preserveLocationOnSwitch(to did: String) {
        switchKeepingLocation = did
    }

    func changeViewer(to did: String?) {
        guard did != viewer else { return }
        tuning = nil
        saveOptions = nil
        UndoCenter.shared.clear()
        let keepLocation = did != nil && switchKeepingLocation == did
        switchKeepingLocation = nil
        let previousViewer = viewer
        NavigationResume.clear()
        notificationCache = NotificationCache()
        viewer = did
        forumRequest = nil
        showCommunities = false
        translationText = nil
        gridShareRequest = nil
        postEdit = nil
        gridShareDirectory.clear()
        browserRequest = nil
        postInfoRequest = nil
        postImageRequest = nil
        composeRequest = nil
        showingQuickSettings = false

        if keepLocation {
            homePath = pathAfterAccountSwitch(homePath)
            searchPath = pathAfterAccountSwitch(searchPath)
            notificationsPath = pathAfterAccountSwitch(notificationsPath)
            profilePath = pathAfterAccountSwitch(profilePath)
            if let section = profileSection, let did, section.actor == previousViewer,
               profilePath.isEmpty, tab == .profile || sidebar == .profile {
                profileSection = .init(actor: did, section: section.section)
            }
            pendingProfileSection = profileSection
            pendingFeedItem = feedItem
            pendingFlowItem = flowItem
        } else {
            profileSection = nil
            pendingProfileSection = nil
            notificationFilter = nil
            sidebar = .home
            homePath = []
            searchPath = []
            notificationsPath = []
            profilePath = []
            homePane = .feed
            feedItem = nil
            pendingFeedItem = nil
            flowItem = nil
            pendingFlowItem = nil
        }
    }

    private func pathAfterAccountSwitch(_ path: [Destination]) -> [Destination] {
        // Reopen stable routes with the new viewer. The old account's chat and
        // in-progress library actions belong to the old account's stack.
        path.prefix { route in
            switch route {
            case .convo, .library(.smart), .library(.note), .library(.download), .library(.edit): false
            default: true
            }
        }.map { route in
            switch route {
            case let .profile(actor, _): .profile(actor: actor)
            case let .related(uri, _): .related(uri: uri, account: viewer)
            default: route
            }
        }
    }

    /// Sheets presented app-wide.
    var translationText: String?
    var showingLogin = false
    /// The composer is one screen for everything — new posts, replies, quotes, drafts and
    /// anything shared in from another app. Non-nil means it's up.
    var composeRequest: ComposeRequest? = nil
    /// Top-right avatar button: notifications + profile + accounts.
    var showingAccountPanel = false
    /// Press and hold the Profile tab: every signed-in account, and a way to add one.
    var showingAccountSwitcher = false
    /// Liquid Glass quick-settings rail floating over the feed.
    var showingQuickSettings = false
    /// Link opened in the in-app browser, with the post that shared it.
    var browserRequest: BrowserRequest? = nil
    /// Post info drawer (same-link browse, reverse media search, Flow autoscroll).
    let gridShareDirectory = GridShareDirectory()
    var gridShareRequest: GridShareRequest?
    var postEdit: PostEditPresentation?
    var tuning: TuneRequest?
    var saveOptions: PostView?
    var postImageRequest: PostView?
    var postInfoRequest: PostView? = nil
    /// Returning from another screen must leave the saved card and offset intact.
    var homeRetapSignal = 0
    var homeReturnSignal = 0

    /// Switching tabs resumes its stack. Selecting Profile again returns to the account root.
    func selectProfile() {
        guard !showingAccountSwitcher else { return }
        if tab == .profile {
            profilePath.removeAll()
        } else {
            tab = .profile
        }
    }

    func selectHome() {
        let atFeed = tab == .home && homePath.isEmpty && homePane == .feed
        tab = .home
        if atFeed {
            homeRetapSignal += 1
        } else {
            homePath.removeAll()
            homePane = .feed
            homeReturnSignal += 1
        }
    }

    /// A bsky.app / at:// link waiting to be resolved into a screen. RootView owns the
    /// resolution because it needs the session; the router only records the intent.
    var pendingLink: URL? = nil
    /// Shown while a link that needs a handle→DID round trip is resolving.
    var resolvingLink = false

    /// True when the visible tab's stack is at its root (no back gesture to conflict with).
    var currentPathIsEmpty: Bool {
        switch tab {
        // `compose` is never actually selected; it shares Home's stack for completeness.
        case .home, .compose, .messages: homePath.isEmpty
        case .search: searchPath.isEmpty
        case .notifications: notificationsPath.isEmpty
        case .profile: profilePath.isEmpty
        }
    }

    func compose(replyingTo: PostView? = nil, quoting: PostView? = nil, text: String = "", forum: Bool = false) {
        composeRequest = ComposeRequest(replyingTo: replyingTo, quoting: quoting, initialText: text, forumReply: forum)
    }

    /// Open a web link inside the app, keeping the sharing post docked below it.
    func openBrowser(url: URL, post: PostView?) {
        ReadingLog.shared.link(url)
        let request = BrowserRequest(url: url, post: post)
        // A sheet and a full-screen cover can't both come up from RootView in one turn.
        guard postInfoRequest != nil else {
            browserRequest = request
            return
        }
        postInfoRequest = nil
        Task { @MainActor in
            await Task.yield()
            browserRequest = request
        }
    }

    func push(_ d: Destination) {
        showingQuickSettings = false
        // Navigating away from a docked post or the info drawer leaves them behind.
        browserRequest = nil
        postInfoRequest = nil
        switch tab {
        case .home, .compose, .messages: homePath.append(d)
        case .search: searchPath.append(d)
        case .notifications: notificationsPath.append(d)
        case .profile: profilePath.append(d)
        }
    }

    func showRelated(_ post: PostView, account: String?) {
        PostSeed.shared.store(post, warmMedia: false)
        push(.related(uri: post.uri, account: account))
    }

    private var activePostPath: [Destination] {
        switch tab {
        case .home, .compose, .messages: homePath
        case .search: searchPath
        case .notifications: notificationsPath
        case .profile: profilePath
        }
    }

    /// Seed the first frame and start fetching replies while the post opens.
    func open(_ post: PostView) {
        let destination = Destination.post(uri: post.uri)
        let origin = tab
        let path = activePostPath
        guard path.last != destination else { return }
        PostSeed.shared.prepare(post)
        let anchors = PostZoomAnchors.shared
        anchors.pin(post.uri)
        if let source = anchors.returns[post.uri], source.canEnter {
            // The destination is live immediately. Animate its appearance separately
            // so the system push does not lock out scroll, reply and video gestures.
            var transaction = Transaction(animation: nil)
            transaction.disablesAnimations = true
            withTransaction(transaction) { push(destination) }
        } else if anchors.cardSources[post.uri] != nil || !anchors.hasFrame(for: post.uri) {
            // Grid cards already have a live matched source.
            push(destination)
        } else {
            // Only a synthetic source needs a layout turn before the push.
            Task { @MainActor in
                await Task.yield()
                guard origin == tab, path == activePostPath else { return }
                push(destination)
            }
        }
    }

    /// Post info drawer (same-link browse, reverse media search, Flow autoscroll).
    func openInfo(_ post: PostView) {
        PostSeed.shared.store(post, warmMedia: false)
        showingQuickSettings = false
        postInfoRequest = post
    }

    /// Push from inside a sheet: close it first, then navigate on the visible stack.
    func pushDismissingSheets(_ d: Destination) {
        showingAccountPanel = false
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
    @Environment(Router.self) private var router
    let destination: Destination

    var body: some View {
        switch destination {
        case .library(let page): LibraryView(page: page)
        case .post(let uri):
            PostDetailScreen(uri: uri, compactHeader: PostSeed.shared.post(for: uri))
        case .profile(let actor, let arrival): ProfileScreen(actor: actor, arrival: arrival)
        case .tag(let tag): TagScreen(tag: tag)
        case .search(let query): SearchResultsScreen(query: query)
        case .trend(let title, let feed): SearchResultsScreen(query: title, isTrendingTopic: true, trendFeed: feed)
        case .board(let did, let rkey): BoardDetailScreen(did: did, rkey: rkey)
        case .boards: BoardsScreen(actor: nil)
        case .boardsOf(let actor): BoardsScreen(actor: actor)
        case .quotes(let uri): QuotesScreen(uri: uri)
        case .related(let uri, let account): RelatedPostsScreen(uri: uri, account: account)
        case .linkPosts(let url): LinkPostsScreen(urlString: url)
        case .followers(let actor): FollowListScreen(actor: actor, mode: .followers)
        case .following(let actor): FollowListScreen(actor: actor, mode: .following)
        case .convo(let id, let title): ConvoScreen(convoId: id, title: title)
        case .messages: ChatListScreen()
        case .savedThreads: SavedThreadsScreen()
        case .forumTopic(let uri): ForumDiscussion(uri: uri)
        case .notifications: NotificationsScreen(pushed: true).id(router.notificationVisit)
        case .newPostNotifications: NewPostNotificationsScreen()
        case .settings: SettingsScreen()
        case .moderationSettings: ModerationSettingsScreen()
        case .translationSettings: TranslationSettingsScreen()
        case .feedManager: FeedManagerScreen()
        case .feed(let uri): FeedTimelineScreen(uri: uri)
        case .list(let uri): ListScreen(uri: uri)
        case .lists(let actor): ListsScreen(actor: actor)
        case .starterPack(let uri): StarterPackScreen(uri: uri)
        case .starterPacks(let actor): StarterPacksScreen(actor: actor)
        case .account: AccountScreen()
        case .appPasswords: AppPasswordsScreen()
        case .bookmarks: BookmarksScreen()
        case .notificationSettings: NotificationSettingsScreen()
        }
    }
}
