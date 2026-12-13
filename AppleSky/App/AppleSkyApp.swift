import SwiftUI
import UIKit
import UserNotifications

@main
struct AppleSkyApp: App {
    @State private var session: SessionStore
    @State private var settings: AppSettings
    @State private var router = Router()
    @Environment(\.scenePhase) private var scenePhase

    init() {
        // UI tests launch with clean preferences so persisted state can't leak between runs.
        if ProcessInfo.processInfo.arguments.contains("--uitest-reset"),
           let bundle = Bundle.main.bundleIdentifier {
            UserDefaults.standard.removePersistentDomain(forName: bundle)
        }
        UNUserNotificationCenter.current().delegate = ActivityAlerts.shared
        let session = SessionStore()
        let settings = AppSettings()
        settings.accountDid = session.active?.did
        _session = State(initialValue: session)
        _settings = State(initialValue: settings)
    }

    var body: some Scene {
        WindowGroup {
            RootView()
                .environment(session)
                .environment(settings)
                .environment(router)
                .scrollBounceBehavior(.always, axes: .vertical)
                .preferredColorScheme(settings.theme.colorScheme)
                .background(Color.canvas.ignoresSafeArea())
                .task(priority: .background) {
                    InteractionStore.shared.activate(did: session.activeDid)
                    session.syncVault()
                    await ImageLoader.shared.trimDisk()
                }
                .onChange(of: session.active?.did) { _, did in
                    settings.accountDid = did
                    InteractionStore.shared.activate(did: did)
                    ActivityAlerts.shared.accountChanged(to: did)
                }
                // Going to the background is the last dependable moment to refresh the
                // session backup file — it's what a re-signed update installs restores from.
                .onChange(of: scenePhase) { _, phase in
                    if phase == .background {
                        session.syncVault()
                        ActivityAlerts.shared.enteredBackground(session.active?.did)
                    }
                }
                // applesky:// and at:// links from other apps, and anything the system
                // hands us that we know how to show natively.
                .onOpenURL { router.open(url: $0) }
        }
        .backgroundTask(.appRefresh(ActivityAlerts.identifier)) { [session] in
            await ActivityAlerts.shared.refresh(session: session)
        }
    }
}
