import SwiftUI

/// Root tabs along an Instagram-style bottom bar: Home, Search, New post, Notifications and
/// your Profile. It's the system tab bar, so every screen — pushed ones included — insets its
/// content above it for free. Messages, boards and settings stay behind the avatar button.
struct RootView: View {
    @Environment(SessionStore.self) private var session
    @Environment(Router.self) private var router
    @Environment(AppSettings.self) private var settings
    /// iPad and a phone in landscape get a sidebar; a portrait phone gets the bottom bar.
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.scenePhase) private var scenePhase
    @State private var sidebar: SidebarItem? = .home
    /// Badge on the Notifications tab.
    @State private var unreadNotifications = 0

    var body: some View {
        @Bindable var router = router
        Group {
            if horizontalSizeClass == .regular { splitLayout } else { tabs }
        }
        .environment(\.openURL, OpenURLAction { url in router.handle(url: url) })
        .sheet(isPresented: $router.showingLogin) { LoginScreen() }
        .sheet(item: $router.composeRequest) { request in
            ComposeScreen(request: request)
        }
        .sheet(isPresented: $router.showingChat) { ChatListScreen() }
        .sheet(isPresented: $router.showingAccountPanel) { AccountPanel() }
        .fullScreenCover(item: $router.browserRequest) { InAppBrowser(request: $0) }
        .overlay(alignment: .top) { OfflineBanner() }
        .task(id: router.pendingLink) { await openPendingLink() }
        .task {
            if ProcessInfo.processInfo.arguments.contains("--uitest-browser") {
                router.browserRequest = .uiTestSample
            }
        }
    }

    /// Bluesky links carry handles, but a Destination needs a DID, so opening one can mean
    /// a resolve round trip. Kept here rather than in Router because it needs the session.
    private func openPendingLink() async {
        guard let url = router.pendingLink, let target = BskyLink.target(for: url) else { return }
        router.pendingLink = nil
        switch target {
        case .ready(let destination):
            router.push(destination)
        case .needsResolve(let actor, let collection, let rkey):
            router.resolvingLink = true
            defer { router.resolvingLink = false }
            let did: String?
            if actor.hasPrefix("did:") {
                did = actor
            } else {
                did = try? await session.withAuthRetry { t in
                    try await BskyAPI.resolveHandleAnywhere(t, handle: actor)
                }
            }
            guard let did, let destination = BskyLink.destination(did: did, collection: collection, rkey: rkey) else {
                // Nothing native fits — fall back to the in-app browser rather than dead-ending.
                router.openBrowser(url: url, post: nil)
                return
            }
            router.push(destination)
        }
    }

    /// Tab selection that also notices a tap on the tab you're already on — `onChange`
    /// never sees that, since the value doesn't change. Tapping Home again goes home:
    /// back to the feed pane, at the top.
    private var tabSelection: Binding<AppTab> {
        Binding {
            router.tab
        } set: { tapped in
            // New post is a button, not a place: it opens the composer over the tab you're
            // on, and the bar's selection never moves to it.
            if tapped == .compose {
                if session.isLoggedIn { router.compose() } else { router.showingLogin = true }
                return
            }
            if tapped == router.tab, tapped == .home { router.homeRetapSignal += 1 }
            // Leaving Notifications is when they've just been marked seen — clear the badge.
            if router.tab == .notifications, tapped != .notifications {
                Task { await refreshUnread() }
            }
            router.tab = tapped
        }
    }

    /// Wide layout: the destinations that hide behind the account button on a phone get a
    /// permanent sidebar, and the detail column keeps using `homePath` so `router.push`
    /// works from either layout without knowing which one is on screen.
    private var splitLayout: some View {
        @Bindable var router = router
        return NavigationSplitView {
            List(selection: $sidebar) {
                Section {
                    ForEach(SidebarItem.primary, id: \.self) { item in
                        Label(item.title, systemImage: item.systemImage).tag(item)
                    }
                }
                Section {
                    ForEach(SidebarItem.secondary, id: \.self) { item in
                        Label(item.title, systemImage: item.systemImage).tag(item)
                    }
                }
            }
            .navigationTitle("AppleSky")
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        router.showingAccountPanel = true
                    } label: {
                        Image(systemName: "person.crop.circle")
                    }
                    .accessibilityLabel("Account")
                }
            }
        } detail: {
            NavigationStack(path: $router.homePath) {
                sidebarRoot
                    .navigationDestination(for: Destination.self) { DestinationView(destination: $0) }
            }
        }
        .onChange(of: sidebar) {
            // Keep the tab in step so `router.push` targets the stack that's on screen.
            router.tab = .home
            router.homePath.removeAll()
        }
    }

    @ViewBuilder
    private var sidebarRoot: some View {
        switch sidebar ?? .home {
        case .home: HomePager()
        case .search: SearchScreen()
        case .notifications: NotificationsScreen()
        case .messages: ChatListScreen()
        case .boards: BoardsScreen(actor: nil)
        case .savedThreads: SavedThreadsScreen()
        case .lists: ListsScreen(actor: session.activeDid ?? "")
        case .profile: profileRoot
        case .settings: SettingsScreen()
        }
    }

    private var tabs: some View {
        @Bindable var router = router
        return TabView(selection: tabSelection) {
            Tab("Home", systemImage: "house", value: AppTab.home) {
                stack($router.homePath) { HomePager() }
            }
            // No `role: .search`: that turns the tab into a search field, and Search here is a
            // whole screen of its own.
            Tab("Search", systemImage: "magnifyingglass", value: AppTab.search) {
                stack($router.searchPath) { SearchScreen() }
            }
            Tab("New post", systemImage: "plus.app", value: AppTab.compose) {
                // Never shown: choosing this tab opens the composer instead (`tabSelection`).
                Color.clear
            }
            Tab("Notifications", systemImage: "bell", value: AppTab.notifications) {
                stack($router.notificationsPath) { NotificationsScreen() }
            }
            .badge(unreadNotifications)
            Tab("Profile", systemImage: "person.crop.circle", value: AppTab.profile) {
                stack($router.profilePath) { profileRoot }
            }
        }
        // A bar that shrinks while you scroll swallows the first tap on it.
        .tabBarMinimizeBehavior(.never)
        .task(id: session.generation) { await refreshUnread() }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { Task { await refreshUnread() } }
        }
    }

    private func stack<Root: View>(_ path: Binding<[Destination]>,
                                   @ViewBuilder root: () -> Root) -> some View {
        let content = root()
        return NavigationStack(path: path) {
            content.navigationDestination(for: Destination.self) { DestinationView(destination: $0) }
        }
    }

    /// Your own profile, or a sign-in prompt for a guest.
    @ViewBuilder
    private var profileRoot: some View {
        if let did = session.activeDid {
            ProfileScreen(actor: did)
        } else {
            SignInPrompt(feature: "Your profile")
        }
    }

    /// The Notifications badge. Refreshed when the account changes, when the app comes back
    /// to the foreground, and when you leave the Notifications tab (which marks them seen).
    private func refreshUnread() async {
        guard session.isLoggedIn else { unreadNotifications = 0; return }
        unreadNotifications = (try? await session.withAuthRetry { t in
            try await BskyAPI.unreadNotificationCount(t)
        }) ?? 0
    }
}

#Preview {
    RootView()
        .environment(SessionStore())
        .environment(AppSettings())
        .environment(Router())
}

/// Rows in the iPad sidebar. On a phone the bottom bar carries the main destinations and
/// the rest live behind the account button.
enum SidebarItem: Hashable, CaseIterable {
    case home, search, notifications, messages, profile, boards, savedThreads, lists, settings

    static let primary: [SidebarItem] = [.home, .search, .savedThreads]
    static let secondary: [SidebarItem] = [.notifications, .messages, .profile, .boards, .lists, .settings]

    var title: String {
        switch self {
        case .home: "Home"
        case .search: "Search"
        case .notifications: "Notifications"
        case .messages: "Messages"
        case .boards: "Boards"
        case .savedThreads: "Saved threads"
        case .lists: "Lists"
        case .profile: "Profile"
        case .settings: "Settings"
        }
    }

    var systemImage: String {
        switch self {
        case .home: "square.grid.2x2"
        case .search: "magnifyingglass"
        case .notifications: "bell"
        case .messages: "bubble.left.and.bubble.right"
        case .boards: "rectangle.stack"
        case .savedThreads: "bookmark"
        case .lists: "list.bullet.rectangle"
        case .profile: "person.crop.circle"
        case .settings: "gearshape"
        }
    }
}
