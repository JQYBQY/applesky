import Foundation
import UIKit
import Testing
@testable import AppleSky

@MainActor
struct NavigationResumeTests {
    @Test func onlyRootsWithTheirOwnHeadersNeedPopBarHandling() {
        #expect(SidebarItem.allCases.filter(\.hidesStackBar) == [.home, .search])
    }

    @Test func outgoingBarKeepsItsInsetDuringDragAndCancellation() {
        let container = UIView(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        let page = UIView(frame: container.bounds)
        let bar = UIView(frame: CGRect(x: 0, y: 47, width: 390, height: 44))
        container.addSubview(page)
        container.addSubview(bar)
        let image = UIView()
        let button = CGPoint(x: 16, y: 0)
        for end in [CGFloat(0), 390] {
            let cover = PopBarCover(bar: bar, page: page, snapshot: image, frame: bar.frame)
            #expect(bar.mask != nil)
            #expect(image.superview === page)
            #expect(!image.isUserInteractionEnabled)
            #expect(image.accessibilityElementsHidden)
            for x in [0, 26, 47, 36, end] {
                page.frame.origin.x = x
                let visible = image.convert(button, to: container)
                #expect(visible.x == page.frame.minX + 16)
                #expect(visible.y == bar.frame.minY)
            }
            cover.finish()
            #expect(bar.mask == nil)
            #expect(image.superview == nil)
            page.frame.origin.x = 0
        }
    }

    @Test func completedPopDoesNotClearAnotherBarsMask() {
        let bar = UIView()
        let cover = PopBarCover(bar: bar, page: UIView(), snapshot: UIView(), frame: .zero)
        let replacement = UIView()
        bar.mask = replacement
        cover.finish()
        #expect(bar.mask === replacement)
    }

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
        router.tab = .messages
        router.messagesPath = [.linkPosts(url: "https://private.example/"), .post(uri: uri)]
        let saved = router.location(wide: false)
        #expect(saved.screens == [.post(uri)])
        let json = String(decoding: try JSONEncoder().encode(saved), as: UTF8.self)
        #expect(!json.contains("private.example") && !json.contains("persist this text"))
        router.messagesPath = []
        #expect(router.location(wide: false).screens == [.post(uri)])
    }

    @Test func messageTabKeepsItsConversationWhenAnAlertOpens() throws {
        let router = Router()
        router.tab = .messages
        let chat = Destination.convo(id: "abc", title: "Private title")
        router.push(chat)
        #expect(!router.currentPathIsEmpty)
        let saved = router.location(wide: false)
        #expect(saved.tab == .messages && saved.screens == [.convo("abc")])
        let url = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        saved.save(to: url)
        let restored = Router()
        restored.restore(for: nil, from: url)
        #expect(restored.tab == .messages)
        #expect(restored.messagesPath == [.convo(id: "abc", title: "Messages")])
        router.notificationFilter = "mentions"
        router.openNotificationAlert(wide: false)
        #expect(router.tab == .home && router.homePath == [.notifications])
        #expect(router.notificationFilter == nil && router.messagesPath == [chat])
        router.push(.post(uri: uri))
        router.openNotificationAlert(wide: false)
        #expect(router.homePath == [.notifications] && router.notificationVisit == 2)
        router.openNotificationAlert(wide: true)
        #expect(router.sidebar == .notifications && router.homePath.isEmpty)
    }

    @Test func previousNotificationTabRestoresBehindTheHomeBell() throws {
        let url = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        var snapshot = NavigationResume(viewer: viewer, tab: .home, sidebar: .home, pane: .feed,
                                        feedItem: nil, flowItem: nil, path: [.post(uri: uri)], browserPost: nil)
        snapshot.notificationFilter = "mentions"
        var legacy = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(snapshot)) as? [String: Any])
        legacy["tab"] = "notifications"
        try JSONSerialization.data(withJSONObject: legacy).write(to: url)
        let router = Router()
        router.restore(for: viewer, from: url)
        #expect(router.tab == .home && router.homePath == [.notifications, .post(uri: uri)])
        #expect(router.messagesPath.isEmpty && router.notificationFilter == "mentions")
        #expect(NavigationResume.load(viewer: nil, from: url) == nil)
    }

    @Test func filterAndSectionBelongToTheirOwnScreens() {
        let router = Router()
        router.notificationFilter = "subscribed"
        router.profileSection = .init(actor: "did:plc:a", section: "text")
        router.push(.notifications)
        #expect(router.location(wide: false).notificationFilter == "subscribed")
        #expect(router.location(wide: false).profileSection == nil)
        router.tab = .home
        router.homePath = [.profile(actor: "did:plc:b")]
        #expect(router.location(wide: false).notificationFilter == nil)
        #expect(router.location(wide: false).profileSection == nil)
    }

    @Test func trendAndNewPostsRestoreTheirOwnDestinations() {
        for target in [Destination.newPostNotifications, .trend(title: "Topic", feed: "at://did:plc:a/app.bsky.feed.generator/topic")] {
            #expect(SavedScreen(target)?.destination(viewer: viewer) == target)
        }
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

    @Test func forumTopicsRestoreWithoutChangingNormalPosts() throws {
        let item = Destination.forumTopic(uri: uri)
        let saved = try #require(SavedScreen(item))
        let data = try JSONEncoder().encode(saved)
        let restored = try JSONDecoder().decode(SavedScreen.self, from: data)
        #expect(restored.destination(viewer: nil) == item)
        #expect(restored != SavedScreen(.post(uri: uri)))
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

struct HomePaneOrderTests {
    @MainActor @Test func paneTitlesKeepTheCorrectFeedAndSection() throws {
        let name = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let settings = AppSettings(defaults: defaults)
        #expect(HomePane.boards.title(using: settings) == "Pins")
        #expect(HomePane.threads.title(using: settings) == "Forum")
        #expect(HomePane.feed.title(using: settings) == settings.activeFeedTitle(for: .home))
        #expect(HomePane.immersive.title(using: settings) == settings.activeFeedTitle(for: .onePost))
        #expect(HomePane.allCases.compactMap(\.feedChannel) == [.home, .onePost])
    }

    @Test func savedBoardsAreBeyondForum() {
        #expect(HomePane.allCases == [.boards, .threads, .feed, .immersive])
    }

    @Test func homeStartsOnAnEntirePage() {
        for width in [320, 375, 393, 430, 852, 1024] {
            let distance = CGFloat(width * (HomePane.allCases.count - 1))
            #expect(abs(HomePane.feed.initialFraction * distance - CGFloat(width * 2)) < 0.001)
        }
    }

    @Test func oldAndNewPaneIDsSurviveRelaunch() throws {
        for (key, pane) in zip(["boards", "threads", "feed", "immersive"], HomePane.allCases) {
            let bytes = try JSONEncoder().encode(key)
            #expect(try JSONDecoder().decode(HomePane.self, from: bytes) == pane)
            #expect(try JSONEncoder().encode(pane) == bytes)
        }
        #expect(throws: DecodingError.self) { try JSONDecoder().decode(HomePane.self, from: Data("\"bad\"".utf8)) }
    }
}
