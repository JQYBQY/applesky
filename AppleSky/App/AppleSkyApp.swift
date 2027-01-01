import SwiftUI
import UIKit
import Combine
import UserNotifications

@main
struct AppleSkyApp: App {
    @State private var session: SessionStore
    @State private var settings: AppSettings
    @State private var router: Router
    @Environment(\.scenePhase) private var scenePhase

    init() {
        // UI tests launch with clean preferences so persisted state can't leak between runs.
        if ProcessInfo.processInfo.arguments.contains("--uitest-reset"),
           let bundle = Bundle.main.bundleIdentifier {
            UserDefaults.standard.removePersistentDomain(forName: bundle)
            NavigationResume.clear()
        }
        UNUserNotificationCenter.current().delegate = ActivityAlerts.shared
        let session = SessionStore()
        let settings = AppSettings()
        PostSeed.shared.settings = settings
        PostSeed.shared.session = session
        settings.accountDid = session.active?.did
        Notebook.shared.activate(session.activeDid)
        DiscoveryLibrary.shared.activate(session.activeDid)
        ReadingLog.shared.activate(session.activeDid)
        let router = Router()
        router.restore(for: session.active?.did)
        _router = State(initialValue: router)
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
                .appAccent(settings.accent)
                .background(Color.canvas.ignoresSafeArea())
                .task(priority: .background) {
                    InteractionStore.shared.activate(did: session.activeDid)
                    session.syncVault()
                    await ImageLoader.shared.trimDisk()
                }
                .onChange(of: session.active?.did) { _, did in
                    PostSeed.shared.clear()
                    Notebook.shared.activate(did)
                    DiscoveryLibrary.shared.activate(did)
                    ReadingLog.shared.activate(did)
                    router.changeViewer(to: did)
                    settings.accountDid = did
                    InteractionStore.shared.activate(did: did)
                    ActivityAlerts.shared.accountChanged(to: did)
                }
                // Going to the background is the last dependable moment to refresh the
                // session backup file — it's what a re-signed update installs restores from.
                .onChange(of: scenePhase) { _, phase in
                    if phase == .active {
                        NetworkMonitor.shared.refreshPower()
                        TranslationStore.shared.refreshLanguage()
                    }
                    if phase == .background {
                        VideoWarmup.shared.releaseInactivePlayers()
                        ReadingLog.shared.flush()
                        session.syncVault()
                        ActivityAlerts.shared.enteredBackground(session.active?.did)
                    }
                }
                .onOpenURL { url in
                    if BskyLink.handles(url) { router.open(url: url) }
                }
                // LiveContainer delivers shared HTTPS links as browsing activities.
                .onContinueUserActivity(NSUserActivityTypeBrowsingWeb) { activity in
                    guard let url = activity.webpageURL, BskyLink.handles(url) else { return }
                    router.open(url: url)
                }
                .onReceive(NotificationCenter.default.publisher(for: .NSProcessInfoPowerStateDidChange).receive(on: DispatchQueue.main)) { _ in
                    NetworkMonitor.shared.refreshPower()
                }
                .onReceive(NotificationCenter.default.publisher(for: ProcessInfo.thermalStateDidChangeNotification).receive(on: DispatchQueue.main)) { _ in
                    NetworkMonitor.shared.refreshPower()
                }
                .onReceive(NotificationCenter.default.publisher(for: UIApplication.didReceiveMemoryWarningNotification).receive(on: DispatchQueue.main)) { _ in
                    VideoWarmup.shared.releaseInactivePlayers()
                }
        }
        .backgroundTask(.appRefresh(ActivityAlerts.identifier)) { [session] in
            await ActivityAlerts.shared.refresh(session: session)
        }
    }
}
