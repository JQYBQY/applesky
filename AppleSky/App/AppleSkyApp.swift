import SwiftUI

@main
struct AppleSkyApp: App {
    @State private var session: SessionStore
    @State private var settings: AppSettings
    @State private var router = Router()

    init() {
        // UI tests launch with clean preferences so persisted state can't leak between runs.
        if ProcessInfo.processInfo.arguments.contains("--uitest-reset"),
           let bundle = Bundle.main.bundleIdentifier {
            UserDefaults.standard.removePersistentDomain(forName: bundle)
        }
        _session = State(initialValue: SessionStore())
        _settings = State(initialValue: AppSettings())
    }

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
                // applesky:// and at:// links from other apps, and anything the system
                // hands us that we know how to show natively.
                .onOpenURL { router.open(url: $0) }
        }
    }
}
