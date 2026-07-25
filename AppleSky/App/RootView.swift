import SwiftUI

/// Root tab bar. Liquid Glass is applied automatically to the system tab bar on iOS 26.
/// Feeds / Artboards / Profile are the M1 tabs; Search, Notifications and Chat arrive in M2/M3.
struct RootView: View {
    var body: some View {
        TabView {
            Tab("Feeds", systemImage: "square.grid.2x2") {
                Text("Feeds")
            }
            Tab("Artboards", systemImage: "rectangle.stack") {
                Text("Artboards")
            }
            Tab("Profile", systemImage: "person.crop.circle") {
                Text("Profile")
            }
        }
    }
}

#Preview {
    RootView()
}
