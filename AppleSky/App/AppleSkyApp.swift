import SwiftUI

@main
struct AppleSkyApp: App {
    @State private var session = SessionStore()
    @State private var settings = AppSettings()
    @State private var router = Router()

    var body: some Scene {
        WindowGroup {
            RootView()
                .environment(session)
                .environment(settings)
                .environment(router)
                .preferredColorScheme(settings.theme.colorScheme)
                .task(priority: .background) {
                    settings.accountDid = session.activeDid
                    await ImageLoader.shared.trimDisk()
                }
                .onChange(of: session.activeDid) { _, did in
                    settings.accountDid = did
                }
        }
    }
}
