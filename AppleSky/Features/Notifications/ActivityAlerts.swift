import BackgroundTasks
import SwiftUI
import UserNotifications

/// Local, opt-in checks. No push token, relay, or copy of the user's session.
@MainActor @Observable
final class ActivityAlerts: NSObject, UNUserNotificationCenterDelegate {
    static let shared = ActivityAlerts()
    nonisolated static let identifier = "art.purplesky.applesky.activity"
    private let center = UNUserNotificationCenter.current()
    private let scheduler = BGTaskScheduler.shared
    var reminderFor: String?
    var openFor: String?

    private func key(_ did: String) -> String { "localActivitySince." + did }

    func since(_ did: String) -> Date? {
        UserDefaults.standard.object(forKey: key(did)) as? Date
    }

    func enable(_ did: String) throws {
        try schedule()
        UserDefaults.standard.set(Date(), forKey: key(did))
    }

    func disable(_ did: String) {
        UserDefaults.standard.removeObject(forKey: key(did))
        accountChanged(to: nil)
    }

    func accountChanged(to did: String?) {
        clearNotification()
        scheduler.cancel(taskRequestWithIdentifier: Self.identifier)
        if let did, since(did) != nil { try? schedule() }
    }

    func clearNotification() {
        center.removePendingNotificationRequests(withIdentifiers: [Self.identifier])
        center.removeDeliveredNotifications(withIdentifiers: [Self.identifier])
    }

    private func schedule() throws {
        let request = BGAppRefreshTaskRequest(identifier: Self.identifier)
        request.earliestBeginDate = Date(timeIntervalSinceNow: 30 * 60)
        try scheduler.submit(request)
    }

    func enteredBackground(_ did: String?) {
        guard let did, since(did) != nil else { return }
        try? schedule()
    }

    func refresh(session: SessionStore) async {
        guard let did = session.active?.did, let checkpoint = since(did) else { return }
        // Request the next opportunity even if this check fails or expires.
        try? schedule()
        let authorization = await center.notificationSettings().authorizationStatus
        guard authorization == .authorized || authorization == .provisional else { return }

        do {
            let latest = try await ActivityAlertPolicy.check(session: session, did: did, since: checkpoint) {
                UIApplication.shared.applicationState == .background && self.since(did) == checkpoint
            }
            guard let latest, !Task.isCancelled, UIApplication.shared.applicationState == .background,
                  session.active?.did == did, since(did) == checkpoint else { return }
            let content = UNMutableNotificationContent()
            content.title = "AppleSky"
            content.body = "You have new notifications."
            content.sound = .default
            content.userInfo = ["account": did]
            try await center.add(UNNotificationRequest(identifier: Self.identifier, content: content, trigger: nil))
            guard session.active?.did == did, since(did) == checkpoint else {
                clearNotification()
                return
            }
            UserDefaults.standard.set(latest, forKey: key(did))
        } catch {
            // Leave the checkpoint intact. No immediate retries or alerts about network failures.
        }
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
                                             didReceive response: UNNotificationResponse) async {
        let request = response.notification.request
        if request.identifier.hasPrefix("AppleSky.reminder."), let did = request.content.userInfo["account"] as? String {
            await MainActor.run { self.reminderFor = did }
            return
        }
        guard request.identifier == Self.identifier, let did = request.content.userInfo["account"] as? String else { return }
        await MainActor.run { self.openFor = did }
    }
}
