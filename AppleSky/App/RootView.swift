import SwiftUI

/// Root tab bar: Home / Boards / Search. Notifications and the profile are reached from the
/// avatar button in the top-right of each screen. The system tab bar gets Liquid Glass
/// automatically on iOS 26; `.tabBarMinimizeBehavior` keeps content edge-to-edge while scrolling.
struct RootView: View {
    @Environment(SessionStore.self) private var session
    @Environment(Router.self) private var router
    @Environment(AppSettings.self) private var settings

    var body: some View {
        @Bindable var router = router
        DrawerContainer {
            tabs
        }
        .environment(\.openURL, OpenURLAction { url in router.handle(url: url) })
        .sheet(isPresented: $router.showingLogin) { LoginScreen() }
        .sheet(isPresented: $router.showingCompose) {
            ComposeScreen(quoting: router.composeQuoting)
                .onDisappear { router.composeQuoting = nil }
        }
        .sheet(isPresented: $router.showingChat) { ChatListScreen() }
        .sheet(isPresented: $router.showingAccountPanel) { AccountPanel() }
        .fullScreenCover(item: $router.browserRequest) { InAppBrowser(request: $0) }
        .onChange(of: router.tab) { old, new in
            // Re-tapping Home hides read posts + scrolls to top (artsky parity).
            if old == .home && new == .home { router.homeRetapSignal += 1 }
        }
        .overlay(alignment: .top) { OfflineBanner() }
        .task {
            if ProcessInfo.processInfo.arguments.contains("--uitest-browser") {
                router.browserRequest = .uiTestSample
            }
        }
    }

    private var tabs: some View {
        @Bindable var router = router
        return TabView(selection: $router.tab) {
            Tab("Home", systemImage: "square.grid.2x2", value: AppTab.home) {
                NavigationStack(path: $router.homePath) {
                    FeedScreen()
                        .navigationDestination(for: Destination.self) { DestinationView(destination: $0) }
                }
            }
            Tab("Boards", systemImage: "rectangle.stack", value: AppTab.boards) {
                NavigationStack(path: $router.boardsPath) {
                    BoardsScreen(actor: nil)
                        .navigationDestination(for: Destination.self) { DestinationView(destination: $0) }
                }
            }
            Tab("Search", systemImage: "magnifyingglass", value: AppTab.search, role: .search) {
                NavigationStack(path: $router.searchPath) {
                    SearchScreen()
                        .navigationDestination(for: Destination.self) { DestinationView(destination: $0) }
                }
            }
        }
        .tabBarMinimizeBehavior(.onScrollDown)
    }
}

#Preview {
    RootView()
        .environment(SessionStore())
        .environment(AppSettings())
        .environment(Router())
}
