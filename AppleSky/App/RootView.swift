import SwiftUI

/// Root tab bar. System tab bar gets Liquid Glass automatically on iOS 26+;
/// `.tabBarMinimizeBehavior` keeps content edge-to-edge while scrolling.
struct RootView: View {
    @Environment(SessionStore.self) private var session
    @Environment(Router.self) private var router
    @Environment(AppSettings.self) private var settings

    var body: some View {
        @Bindable var router = router
        TabView(selection: $router.tab) {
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
            Tab("Notifications", systemImage: "bell", value: AppTab.notifications) {
                NavigationStack(path: $router.notificationsPath) {
                    NotificationsScreen()
                        .navigationDestination(for: Destination.self) { DestinationView(destination: $0) }
                }
            }
            Tab("Profile", systemImage: "person.crop.circle", value: AppTab.profile) {
                NavigationStack(path: $router.profilePath) {
                    MyProfileScreen()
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
        .environment(\.openURL, OpenURLAction { url in router.handle(url: url) })
        .sheet(isPresented: $router.showingLogin) { LoginScreen() }
        .sheet(isPresented: $router.showingCompose) {
            ComposeScreen(quoting: router.composeQuoting)
                .onDisappear { router.composeQuoting = nil }
        }
        .sheet(isPresented: $router.showingChat) { ChatListScreen() }
        .overlay(alignment: .top) { OfflineBanner() }
    }
}

#Preview {
    RootView()
        .environment(SessionStore())
        .environment(AppSettings())
        .environment(Router())
}
