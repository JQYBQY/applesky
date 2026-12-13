import Foundation
import Testing
@testable import AppleSky

@MainActor
struct NavigationResumeTests {
    private let viewer = "did:plc:viewer"
    private let uri = "at://did:plc:artist/app.bsky.feed.post/reply"

    @Test func relaunchRestoresSelectedStackAndFeedPositionsOnlyForItsViewer() throws {
        let url = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let original = Router()
        original.restore(for: viewer, from: url)
        original.tab = .search
        original.profileSection = .init(actor: "did:plc:artist", section: "replies")
        original.homePath = [.settings]
        original.homePane = .immersive
        original.feedItem = "feed-id"
        original.flowItem = "flow-id"
        original.searchPath = [.search(query: "printmaking"), .profile(actor: "did:plc:artist"),
                               .post(uri: uri, videos: ProfileVideoSource { _ in nil })]
        original.location(wide: false).save(to: url)
        let restored = Router()
        restored.restore(for: viewer, from: url)
        #expect(restored.tab == .search)
        #expect(restored.pendingProfileSection == original.profileSection)
        #expect(restored.homePath.isEmpty)
        #expect(restored.searchPath == [.search(query: "printmaking"), .profile(actor: "did:plc:artist"), .post(uri: uri)])
        #expect(restored.homePane == .immersive)
        #expect(restored.pendingFeedItem == "feed-id")
        #expect(restored.pendingFlowItem == "flow-id")
        #expect(NavigationResume.load(viewer: nil, from: url) == nil)
        #expect(NavigationResume.load(viewer: "did:plc:other", from: url) == nil)
        try Data("invalid".utf8).write(to: url)
        #expect(NavigationResume.load(viewer: viewer, from: url) == nil)
    }

    @Test func browserReturnsToSourceOnceWithoutSavingWebURLsOrPostText() throws {
        let router = Router()
        let author = ProfileViewBasic(did: "did:plc:artist", handle: "artist.example")
        let source = PostView(uri: uri, cid: "cid", author: author, record: PostRecord(text: "Do not persist this text"))
        router.browserRequest = BrowserRequest(url: URL(string: "https://private.example/?sensitive")!, post: source)
        router.tab = .notifications
        router.notificationsPath = [.linkPosts(url: "https://private.example/"), .post(uri: uri)]
        let saved = router.location(wide: false)
        #expect(saved.screens == [.post(uri)])
        let json = String(decoding: try JSONEncoder().encode(saved), as: UTF8.self)
        #expect(!json.contains("private.example") && !json.contains("persist this text"))
        router.notificationsPath = []
        #expect(router.location(wide: false).screens == [.post(uri)])
    }

    @Test func filterAndSectionBelongToTheirOwnScreens() {
        let router = Router()
        router.notificationFilter = "subscribed"
        router.profileSection = .init(actor: "did:plc:a", section: "text")
        router.tab = .notifications
        #expect(router.location(wide: false).notificationFilter == "subscribed")
        #expect(router.location(wide: false).profileSection == nil)
        router.tab = .home
        router.homePath = [.profile(actor: "did:plc:b")]
        #expect(router.location(wide: false).notificationFilter == nil)
        #expect(router.location(wide: false).profileSection == nil)
    }

    @Test func tabletAndLongStacks() {
        let router = Router()
        router.sidebar = .settings
        router.homePath = [.settings, .moderationSettings]
        #expect(router.location(wide: true).sidebar == .settings)
        #expect(router.location(wide: true).screens == [.settings, .moderationSettings])
        router.homePath = Array(repeating: .feedManager, count: 20) + [.post(uri: uri)]
        let saved = router.location(wide: true)
        #expect(saved.screens.count == 12)
        #expect(saved.screens.last == .post(uri))
    }

    @Test func replyLinksStartWithActionsOnly() {
        let author = ProfileViewBasic(did: "did:plc:artist", handle: "artist.example")
        var post = PostView(uri: uri, cid: "cid", author: author, record: PostRecord(text: "Link"))
        #expect(!BrowserDock.startsMinimized(nil))
        #expect(!BrowserDock.startsMinimized(post))
        let parent = StrongRef(uri: "at://did:plc:other/app.bsky.feed.post/parent", cid: "parent")
        post.record?.reply = ReplyRef(root: parent, parent: parent)
        #expect(BrowserDock.startsMinimized(post))
    }
}
