import Foundation
import UIKit
import Testing
@testable import AppleSky

@MainActor
struct NavigationResumeTests {
    @Test func profileSelectsOnFirstReleaseAndDoubleTapKeepsOriginalPage() {
        for tab in [AppTab.home, .search, .notifications, .profile] {
            let router = Router()
            router.tab = tab
            router.homePane = .immersive
            router.searchPath = [.profile(actor: "did:plc:artist")]
            router.profileSection = .init(actor: "did:plc:artist", section: "replies")
            let original = router.location(wide: false)
            var switchedFrom: NavigationResume?
            let gestures = ProfileTabGestureCoordinator(router: router, onDoubleTap: {
                switchedFrom = router.location(wide: false)
            }, onLongPress: {})
            gestures.selectProfile(tapCount: 1)
            #expect(router.tab == .profile)
            #expect(switchedFrom == nil)
            router.profileSection = .init(actor: "did:plc:me", section: "posts")
            gestures.selectProfile(tapCount: 2)
            #expect(switchedFrom == original)
            #expect(router.tab == tab)
        }
    }

    @Test func activeProfileTapReturnsHomeAndDoubleTapRestoresNestedPage() {
        let router = Router()
        let nested: [Destination] = [.following(actor: "me"), .profile(actor: "artist")]
        router.profilePath = nested
        router.searchPath = [.post(uri: "untouched")]
        router.selectProfile()
        #expect(router.tab == .profile && router.profilePath == nested)
        var switchedFrom: [Destination]?
        let gestures = ProfileTabGestureCoordinator(router: router, onDoubleTap: {
            switchedFrom = router.profilePath
        }, onLongPress: {})
        gestures.selectProfile(tapCount: 1)
        #expect(router.profilePath.isEmpty && router.tab == .profile)
        #expect(router.searchPath == [.post(uri: "untouched")])
        gestures.selectProfile(tapCount: 2)
        #expect(switchedFrom == nested)
        router.profilePath = [.following(actor: "me")]
        router.showingAccountSwitcher = true
        router.selectProfile()
        #expect(router.profilePath.count == 1)
        router.showingAccountSwitcher = false
        router.selectProfile()
        #expect(router.profilePath.isEmpty)
    }

    @Test func profileIgnoresTrailingTapWhilePickingAnAccount() {
        let router = Router()
        router.tab = .search
        router.showingAccountSwitcher = true
        let gestures = ProfileTabGestureCoordinator(router: router, onDoubleTap: {
            Issue.record("Unexpected account switch")
        }, onLongPress: {})
        gestures.selectProfile(tapCount: 1)
        #expect(router.tab == .search)
    }

    @Test func homeReturnsToSavedCardBeforeATopRetap() {
        let router = Router()
        router.feedItem = "card"
        router.pendingFeedItem = "card"
        for tab in [AppTab.home, .profile, .search] {
            router.tab = tab
            router.homePath = [.post(uri: "post"), .profile(actor: "actor")]
            router.selectHome()
            #expect(router.homePath.isEmpty && router.tab == .home)
            #expect(router.homeRetapSignal == 0)
            #expect(router.feedItem == "card" && router.pendingFeedItem == "card")
        }
        router.homePane = .threads
        router.selectHome()
        #expect(router.homePane == .feed && router.homeRetapSignal == 0)
        router.selectHome()
        #expect(router.homeRetapSignal == 1)
    }

    @Test func queuedCheckpointsCannotOverwriteLifecycleSavesOrClears() {
        let url = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        func location(_ index: Int) -> NavigationResume {
            NavigationResume(viewer: "a", tab: .home, sidebar: .home, pane: .immersive,
                             feedItem: nil, flowItem: String(index), path: [], browserPost: nil)
        }
        for index in 0..<20 { location(index).checkpoint(to: url) }
        #expect(NavigationResume.load(viewer: "a", from: url) == location(19))
        location(20).checkpoint(to: url)
        location(21).save(to: url)
        #expect(NavigationResume.load(viewer: "a", from: url) == location(21))
        location(22).checkpoint(to: url)
        NavigationResume.clear(at: url)
        #expect(NavigationResume.load(viewer: "a", from: url) == nil)
        #expect(!FileManager.default.fileExists(atPath: url.path))
    }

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

    @Test func accountSwitchKeepsCurrentPublicPageAndDropsOldAccountContext() {
        let router = Router()
        let nextViewer = "did:plc:other"
        router.restore(for: viewer, from: URL.temporaryDirectory.appending(path: UUID().uuidString))
        router.tab = .search
        router.homePane = .immersive
        router.flowItem = uri
        router.homePath = [.messages, .convo(id: "old-chat", title: "Private chat")]
        router.searchPath = [.search(query: "printmaking"), .post(uri: uri),
                             .related(uri: uri, account: viewer)]
        router.preserveLocationOnSwitch(to: nextViewer)
        router.changeViewer(to: nextViewer)
        #expect(router.tab == .search)
        #expect(router.homePane == .immersive)
        #expect(router.pendingFlowItem == uri)
        #expect(router.homePath == [.messages])
        #expect(router.searchPath == [.search(query: "printmaking"), .post(uri: uri),
                                     .related(uri: uri, account: nextViewer)])
    }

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
                               .post(uri: uri)]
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
        router.tab = .home
        router.homePath = [.linkPosts(url: "https://private.example/"), .post(uri: uri)]
        let saved = router.location(wide: false)
        #expect(saved.screens == [.post(uri)])
        let json = String(decoding: try JSONEncoder().encode(saved), as: UTF8.self)
        #expect(!json.contains("private.example") && !json.contains("persist this text"))
        router.homePath = []
        #expect(router.location(wide: false).screens == [.post(uri)])
    }

    @Test func oldMessagesTabRestoresItsConversationAndAlertsKeepTheHomeStack() throws {
        let chat = Destination.convo(id: "abc", title: "Private title")
        let old = NavigationResume(viewer: nil, tab: .messages, sidebar: .home, pane: .feed,
                                   feedItem: nil, flowItem: nil, path: [chat], browserPost: nil)
        let url = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        old.save(to: url)

        let router = Router()
        router.restore(for: nil, from: url)
        #expect(router.tab == .home)
        let messages: [Destination] = [.messages, .convo(id: "abc", title: "Messages")]
        #expect(router.homePath == messages)

        router.notificationFilter = "mentions"
        router.openNotificationAlert(wide: false)
        #expect(router.tab == .notifications && router.notificationsPath.isEmpty)
        #expect(router.notificationFilter == nil && router.homePath == messages)
        router.push(.post(uri: uri))
        #expect(router.location(wide: false).screens == [.post(uri)])
        router.openNotificationAlert(wide: false)
        #expect(router.notificationsPath.isEmpty && router.notificationVisit == 2)
        router.openNotificationAlert(wide: true)
        #expect(router.sidebar == .notifications && router.homePath.isEmpty)
    }

    @Test func homeBellSnapshotRestoresInNotificationsTab() throws {
        let url = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        var snapshot = NavigationResume(viewer: viewer, tab: .home, sidebar: .home, pane: .feed,
                                        feedItem: nil, flowItem: nil, path: [.notifications, .post(uri: uri)], browserPost: nil)
        snapshot.notificationFilter = "mentions"
        snapshot.save(to: url)
        let router = Router()
        router.restore(for: viewer, from: url)
        #expect(router.tab == .notifications && router.notificationsPath == [.post(uri: uri)])
        #expect(router.homePath.isEmpty && router.notificationFilter == "mentions")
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
        for target in [Destination.newPostNotifications, .trend(title: "Topic", feed: nil),
                       .trend(title: "Topic", feed: "at://did:plc:a/app.bsky.feed.generator/topic")] {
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
