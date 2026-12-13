import Foundation
import Testing
@testable import AppleSky

struct ActivityAlertTests {
    private func activity(_ reason: String, second: Int, read: Bool? = false,
                          viewer: ViewerState? = nil) -> NotificationView {
        let author = ProfileViewBasic(did: "did:plc:example", handle: "example.test", viewer: viewer)
        return NotificationView(uri: "at://did:plc:example/app.bsky.feed.post/\(second)", cid: "test",
                                author: author, reason: reason, isRead: read,
                                indexedAt: "2026-12-13T10:00:\(second).000Z")
    }

    @Test func onlyEnabledBlueskyTypesCanTriggerAlerts() {
        let prefs = ["like": NotificationPreference(push: false),
                     "reply": NotificationPreference(list: false),
                     "likeViaRepost": NotificationPreference(include: "follows"),
                     "subscribedPost": NotificationPreference(),
                     "unknown": NotificationPreference()]
        #expect(ActivityAlertPolicy.reasons(prefs) == ["like-via-repost", "subscribed-post"])
        #expect(ActivityAlertPolicy.reasons([:]).isEmpty)
    }

    @Test func skipsReadOlderUnknownAndBlockedActivity() throws {
        let checkpoint = try #require(parseISODate("2026-12-13T10:00:20Z"))
        let items = [activity("reply", second: 21, read: true),
                     activity("reply", second: 22, read: nil),
                     activity("reply", second: 19),
                     activity("reply", second: 20),
                     activity("like", second: 27),
                     activity("reply", second: 24, viewer: ViewerState(blockedBy: true)),
                     activity("reply", second: 25, viewer: ViewerState(blocking: "blocked")),
                     activity("reply", second: 26, viewer: ViewerState(muted: true))]
        #expect(ActivityAlertPolicy.newestUnread(items, reasons: ["reply"], since: checkpoint) == nil)
    }

    @Test func newestTimestampPreventsRepeatingTheSameBatch() throws {
        let start = try #require(parseISODate("2026-12-13T10:00:20Z"))
        let items = [activity("mention", second: 32), activity("reply", second: 28)]
        let reasons = ["reply", "mention"]
        let latest = try #require(ActivityAlertPolicy.newestUnread(items, reasons: reasons, since: start))
        #expect(latest == parseISODate("2026-12-13T10:00:32Z"))
        #expect(ActivityAlertPolicy.newestUnread(items, reasons: reasons, since: latest) == nil)
        let more = items + [activity("reply", second: 35)]
        #expect(ActivityAlertPolicy.newestUnread(more, reasons: reasons, since: latest) != nil)
    }
}
