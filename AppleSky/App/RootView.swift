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
    @State private var notificationVisit = 0
    /// The signed-in account's picture, cut to a circle for the Profile tab.
    @State private var profileTabAvatar: UIImage?

    var body: some View {
        @Bindable var router = router
        Group {
            if horizontalSizeClass == .regular { splitLayout } else { tabs }
        }
        .environment(\.openURL, OpenURLAction { url in router.handle(url: url) })
        .modifier(PostPresentations())
        // Checkpoint navigation while visible as an update can replace the running process.
        // Background refreshes must never overwrite the last foreground location.
        .onChange(of: router.location(wide: horizontalSizeClass == .regular)) { _, location in
            if scenePhase == .active, location.viewer == session.active?.did { location.save() }
        }
        .onChange(of: scenePhase) { previous, phase in
            if previous == .active, phase != .active, router.viewer == session.active?.did {
                router.location(wide: horizontalSizeClass == .regular).save()
            }
        }
        // A session the server ended opens sign-in by itself, with that account first in line.
        .onChange(of: session.endedSession) { _, ended in
            if ended != nil { router.showingLogin = true }
        }
        .sheet(isPresented: $router.showingAccountPanel) { AccountPanel() }
        .sheet(isPresented: $router.showingAccountSwitcher) {
            AccountSwitcherSheet()
                .presentationDetents([.medium, .large])
        }
        .overlay(alignment: .top) { OfflineBanner() }
        .onChange(of: ActivityAlerts.shared.openFor, initial: true) { _, did in
            guard let did else { return }
            ActivityAlerts.shared.openFor = nil
            guard did == session.active?.did else { return }
            // A tap can resume a still-mounted tab with an old filter.
            session.notificationReads.clearBadge()
            ActivityAlerts.shared.clearNotification()
            router.notificationFilter = nil
            notificationVisit += 1
            if horizontalSizeClass == .regular {
                router.sidebar = .notifications
                router.homePath.removeAll()
            } else {
                router.notificationsPath.removeAll()
                router.tab = .notifications
            }
        }
        .task {
            if ProcessInfo.processInfo.arguments.contains("--uitest-browser") {
                router.browserRequest = .uiTestSample
            }
        }
    }

    /// Tab selection that also notices a tap on the tab you're already on — `onChange`
    /// never sees that, since the value doesn't change. Tapping Home again goes home:
    /// back to the feed pane, at the top.
    private var tabSelection: Binding<AppTab> {
        Binding {
            router.tab
        } set: { tapped in
            // Ignore a trailing system selection while the hold sheet is presented.
            if tapped == .profile && router.showingAccountSwitcher { return }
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
            List(selection: $router.sidebar) {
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
            ZoomNavigationStack(path: $router.homePath, rootItem: router.sidebar ?? .home) { sidebarRoot }
        }
        .onChange(of: router.sidebar) {
            // Keep the tab in step so `router.push` targets the stack that's on screen.
            router.tab = .home
            router.homePath.removeAll()
        }
    }

    @ViewBuilder
    private var sidebarRoot: some View {
        switch router.sidebar ?? .home {
        case .home: HomePager().id(session.active?.did)
        case .search: SearchScreen()
        case .notifications: NotificationsScreen().id(notificationVisit)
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
                stack($router.homePath, rootItem: .home) { HomePager().id(session.active?.did) }
            }
            // No `role: .search`: that turns the tab into a search field, and Search here is a
            // whole screen of its own.
            Tab("Search", systemImage: "magnifyingglass", value: AppTab.search) {
                stack($router.searchPath, rootItem: .search) { SearchScreen() }
            }
            Tab("New post", systemImage: "plus.app", value: AppTab.compose) {
                // Never shown: choosing this tab opens the composer instead (`tabSelection`).
                Color.clear
            }
            Tab("Notifications", systemImage: "bell", value: AppTab.notifications) {
                stack($router.notificationsPath, rootItem: .notifications) { NotificationsScreen().id(notificationVisit) }
            }
            .badge(session.notificationReads.badge)
            Tab(value: AppTab.profile) {
                stack($router.profilePath, rootItem: .profile) {
                    profileRoot
                        .toolbar {
                            ToolbarItem(placement: .topBarLeading) { AccountToolbarButton() }
                        }
                }
            } label: {
                Label {
                    Text("Profile")
                } icon: {
                    // Your own picture once there's one to show.
                    if let profileTabAvatar {
                        Image(uiImage: profileTabAvatar)
                    } else {
                        Image(systemName: "person.crop.circle")
                    }
                }
            }
        }
        // A bar that shrinks while you scroll swallows the first tap on it.
        .tabBarMinimizeBehavior(.never)
        // Double tap Profile to jump back to your last account; press and hold for all of them.
        .background(ProfileTabGestures(onDoubleTap: switchToPreviousAccount,
                                       onLongPress: { router.showingAccountSwitcher = true }))
        .task(id: session.active?.avatar) {
            profileTabAvatar = await Self.tabAvatar(from: session.active?.avatar)
        }
        .task(id: session.generation) { await refreshUnread() }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { Task { await refreshUnread() } }
        }
    }

    /// Double tap on Profile: straight back to the account you were on before. With nothing to go
    /// back to, the account list opens instead, so there's somewhere to add one.
    private func switchToPreviousAccount() {
        guard let previous = session.previousAccount else {
            router.showingAccountSwitcher = true
            return
        }
        session.switchAccount(to: previous.did)
        router.tab = .profile
    }

    /// A small circle of the account's picture, drawn as-is — a tab icon is otherwise tinted
    /// like a symbol.
    private static func tabAvatar(from string: String?) async -> UIImage? {
        guard let string, let url = URL(string: string),
              let image = await ImageLoader.shared.image(for: url, targetWidth: 84),
              image.size.width > 0, image.size.height > 0 else { return nil }
        let side: CGFloat = 28
        let circle = UIGraphicsImageRenderer(size: CGSize(width: side, height: side)).image { _ in
            UIBezierPath(ovalIn: CGRect(x: 0, y: 0, width: side, height: side)).addClip()
            let scale = max(side / image.size.width, side / image.size.height)
            let width = image.size.width * scale, height = image.size.height * scale
            image.draw(in: CGRect(x: (side - width) / 2, y: (side - height) / 2, width: width, height: height))
        }
        return circle.withRenderingMode(.alwaysOriginal)
    }

    private func stack<Root: View>(_ path: Binding<[Destination]>, rootItem: SidebarItem,
                                   @ViewBuilder root: () -> Root) -> some View {
        ZoomNavigationStack(path: path, rootItem: rootItem) {
            root()
                .background(Color.canvas.ignoresSafeArea())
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
        guard let viewer = session.activeDid else { return }
        let version = session.notificationReads.revision
        let generation = session.generation
        guard let count = try? await session.withAuthRetry({ t in
            try await BskyAPI.unreadNotificationCount(t)
        }), !Task.isCancelled, viewer == session.activeDid, generation == session.generation else { return }
        session.notificationReads.applyBadge(count, requestedAt: version)
    }
}

#Preview {
    RootView()
        .environment(SessionStore())
        .environment(AppSettings())
        .environment(Router())
}

extension SidebarItem {
    static let primary: [SidebarItem] = [.home, .search, .savedThreads]
    static let secondary: [SidebarItem] = [.notifications, .messages, .profile, .boards, .lists, .settings]

    var title: String {
        switch self {
        case .home: "Home"
        case .search: "Search"
        case .notifications: "Notifications"
        case .messages: "Messages"
        case .boards: "Boards"
        case .savedThreads: "Watched Threads"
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
        case .savedThreads: "bell"
        case .lists: "list.bullet.rectangle"
        case .profile: "person.crop.circle"
        case .settings: "gearshape"
        }
    }
}

/// Present from the current screen, including when a thread is already in a sheet.
struct PostPresentations: ViewModifier {
    @Environment(SessionStore.self) private var session
    @Environment(Router.self) private var router

    func body(content: Content) -> some View {
        @Bindable var router = router
        content
            .sheet(isPresented: $router.showingLogin) { LoginScreen() }
            .sheet(item: $router.composeRequest) { request in
                ComposeScreen(request: request)
            }
            .sheet(item: $router.gridShareRequest) { GridPostShare(request: $0) }
            .sheet(item: $router.postEdit) { request in
                if request.history { EditHistorySheet(post: request.post) }
                else { EditPostSheet(post: request.post) }
            }
            .sheet(item: $router.postImageRequest) { PostImageSheet(post: $0) }
            .sheet(item: $router.postInfoRequest) { post in
                PostInfoScreen(uri: post.uri)
                    .presentationDetents([.medium, .large])
                    .presentationDragIndicator(.visible)
                    .presentationContentInteraction(.scrolls)
            }
            .fullScreenCover(item: $router.browserRequest) { InAppBrowser(request: $0) }
            .task(id: router.pendingLink) { await openPendingLink() }
    }

    /// Bluesky links carry handles, but a Destination needs a DID, so opening one can mean
    /// a resolve round trip. Kept here rather than in Router because it needs the session.
    private func openPendingLink() async {
        guard let url = router.pendingLink else { return }
        // Clearing the task ID before the await cancels handle resolution.
        defer {
            if router.pendingLink == url, !Task.isCancelled {
                router.pendingLink = nil
                router.resolvingLink = false
            }
        }
        guard let target = BskyLink.target(for: url) else { return }
        switch target {
        case .ready(let destination):
            router.push(destination)
        case .needsResolve(let actor, let collection, let rkey):
            router.resolvingLink = true
            let did: String?
            if actor.hasPrefix("did:") {
                did = actor
            } else {
                did = try? await session.withAuthRetry { t in
                    try await BskyAPI.resolveHandleAnywhere(t, handle: actor)
                }
            }
            guard !Task.isCancelled, router.pendingLink == url else { return }
            guard let did, let destination = BskyLink.destination(did: did, collection: collection, rkey: rkey) else {
                // Nothing native fits — fall back to the in-app browser rather than dead-ending.
                router.openBrowser(url: url, post: nil)
                return
            }
            router.push(destination)
        }
    }
}
