import Foundation

/// The AppView applies the account's audience filters. Also respect both
/// delivery flags and ignore unknown or missing settings.
enum ActivityAlertPolicy {
    @MainActor
    static func check(session: SessionStore, did: String, since: Date,
                      stillEnabled: () -> Bool) async throws -> Date? {
        func eligible() -> Bool {
            !Task.isCancelled && session.active?.did == did && stillEnabled()
        }
        guard eligible() else { return nil }
        let preferences = try await session.withAuthRetry { try await BskyAPI.notificationPreferences($0) }
        let reasons = reasons(preferences)
        guard eligible(), !reasons.isEmpty else { return nil }
        let page = try await session.withAuthRetry {
            try await BskyAPI.notifications($0, reasons: reasons, limit: 30)
        }
        guard eligible() else { return nil }
        return newestUnread(page.notifications, reasons: reasons, since: since)
    }

    static func reasons(_ preferences: [String: NotificationPreference]) -> [String] {
        NotificationKind.allCases.compactMap { kind in
            guard let preference = preferences[kind.rawValue], preference.list, preference.push else { return nil }
            return kind.reason
        }
    }

    static func newestUnread(_ items: [NotificationView], reasons: [String], since: Date) -> Date? {
        items.compactMap { item -> Date? in
            guard item.isRead == false, reasons.contains(item.reason),
                  item.author.viewer?.muted != true, item.author.viewer?.blockedBy != true,
                  item.author.viewer?.blocking == nil, let stamp = item.indexedAt,
                  let date = parseISODate(stamp), date > since else { return nil }
            return date
        }.max()
    }
}
