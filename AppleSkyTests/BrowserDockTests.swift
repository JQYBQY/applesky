import SwiftUI
import Testing
@testable import AppleSky

struct BrowserDockTests {
    @Test func menuUsesTheDisplayedPageAndIgnoresPlaceholders() throws {
        let request = BrowserRequest.uiTestSample
        let next = try #require(URL(string: "https://example.org/articles/7?lang=en#notes"))
        #expect(request.pageURL(next) == next)
        #expect(request.pageURL(nil) == request.url)
        #expect(request.pageURL(URL(string: "about:blank")) == request.url)
        #expect(request.pageURL(URL(string: "mailto:someone@example.org")) == request.url)
        #expect(request.pageURL(URL(string: "https:/no-host")) == request.url)
    }

    @Test func pageViewportStopsAtControlsForBothRestingPositions() {
        for available: CGFloat in [320, 748, 980] {
            for minimized in [true, false] {
                let height = BrowserDock.restingHeight(controls: 38, actions: 52, preview: 88, minimized: minimized)
                let pageBottom = available - height
                let buttonsTop = available - 52 - 20 - (minimized ? 0 : 88) - 4 - 38
                #expect(pageBottom == buttonsTop)
            }
        }
        #expect(BrowserDock.restingHeight(controls: 44, actions: 60, preview: 0, minimized: false) == 128)
    }

    @MainActor @Test func rightSwipeTracksAndCanReverseBeforeRelease() async {
        for expanded in [false, true] {
            for end: UIGestureRecognizer.State in [.ended, .cancelled, .failed] {
                let swipe = BrowserBackSwipe()
                var exits: [BrowserBackSwipe.Layer] = []
                func drag(_ x: CGFloat, _ state: UIGestureRecognizer.State, velocity: CGFloat = 0) {
                    swipe.update(distance: x, velocity: velocity, state: state, width: 390,
                                 expanded: expanded, reduceMotion: true) { exits.append($0) }
                }
                drag(12, .began)
                for x: CGFloat in [45, 82, 241, 420, 130, -10, 190] {
                    drag(x, .changed)
                    #expect(swipe.offset == min(390, max(0, x)))
                    #expect(swipe.layer == (expanded ? .thread : .browser))
                    #expect(exits.isEmpty)
                }
                drag(156, end, velocity: end == .ended ? -550 : 900)
                for _ in 0..<100 where swipe.settling { await Task.yield() }
                #expect(exits.isEmpty)
                #expect(swipe.offset == 0)
                #expect(swipe.layer == nil)
            }
        }
    }

    @MainActor @Test func rightSwipeOnlyExitsTheLayerItStartedOn() async {
        let swipe = BrowserBackSwipe()
        var exits: [BrowserBackSwipe.Layer] = []
        func drag(_ x: CGFloat, _ state: UIGestureRecognizer.State, expanded: Bool) {
            swipe.update(distance: x, velocity: 0, state: state, width: 390,
                         expanded: expanded, reduceMotion: true) { exits.append($0) }
        }
        drag(20, .began, expanded: true)
        drag(60, .ended, expanded: true)
        for _ in 0..<100 where swipe.settling { await Task.yield() }
        #expect(exits.isEmpty)
        drag(22, .began, expanded: true)
        drag(170, .ended, expanded: true)
        for _ in 0..<100 where swipe.settling { await Task.yield() }
        #expect(exits == [.thread])
        #expect(swipe.offset == 0)
        drag(14, .began, expanded: false)
        drag(220, .ended, expanded: false)
        for _ in 0..<100 where exits.count < 2 { await Task.yield() }
        #expect(exits == [.thread, .browser])
        #expect(swipe.offset == 390)
    }

    @Test func drawerTracksTheEntirePullAndKeepsItsBottomAnchored() {
        let travel = BrowserDock.Travel(actions: 52, preview: 136, full: 740)
        for distance: CGFloat in [0, 1, 16, 32, 80, 240, 520, 604] {
            #expect(travel.height(pull: -distance, expanded: false, minimized: false) == 136 + distance)
            #expect(travel.height(pull: -distance, expanded: false, minimized: true) == 52 + distance)
            #expect(travel.height(pull: distance, expanded: true, minimized: false) == 740 - distance)
        }
        #expect(travel.height(pull: -900, expanded: false, minimized: false) == 740)
        #expect(travel.height(pull: 900, expanded: true, minimized: false) == 52)
        #expect(travel.height(pull: 60, expanded: false, minimized: false) == 76)
    }

    @MainActor @Test func authorRowMatchesWhenTheDrawerSettles() throws {
        let post = try #require(BrowserRequest.uiTestSample.post)
        let session = SessionStore(), router = Router(), settings = AppSettings()
        // Compare the top of each actual layout, including the avatar, name and watch control.
        func header(_ view: some View, width: CGFloat) throws -> Data {
            let renderer = ImageRenderer(content: view
                .frame(width: width, height: 44, alignment: .top)
                .clipped()
                .fixedSize(horizontal: false, vertical: true)
                .environment(session).environment(router).environment(settings)
                .dynamicTypeSize(.large))
            renderer.scale = 2
            let image = try #require(renderer.cgImage)
            return try #require(image.dataProvider?.data) as Data
        }
        for width: CGFloat in [296, 366, 720] {
            let preview = BrowserPostPreview(post: post, expand: {})
                .fixedSize(horizontal: false, vertical: true)
            let expanded = MainPostView(post: post, inBrowser: true, openLightbox: { _, _ in })
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 12)
            let compactPixels = try header(preview, width: width)
            let expandedPixels = try header(expanded, width: width)
            #expect(compactPixels.contains { $0 != 0 })
            #expect(compactPixels == expandedPixels)
        }
    }

    @Test func threadPullOnlyTakesDownwardGesturesAtTheTop() {
        let down = CGPoint(x: 12, y: 105)
        #expect(BrowserDock.takesThreadPull(offset: 0, velocity: down))
        #expect(BrowserDock.takesThreadPull(offset: -2, velocity: down))
        #expect(!BrowserDock.takesThreadPull(offset: 34, velocity: down))
        #expect(!BrowserDock.takesThreadPull(offset: 0, velocity: CGPoint(x: 63, y: 18)))
        #expect(!BrowserDock.takesThreadPull(offset: 0, velocity: CGPoint(x: 0, y: -35)))
    }

    @Test func deliberatePullsSettleEvenAfterPausingOrSlowingAtRelease() {
        for distance: CGFloat in [28, 40, 92, 460, 520, 700] {
            for speed: CGFloat in [-80, 0, 80] {
                #expect(BrowserDock.landing(pull: -distance, velocity: speed, expanded: false,
                                            minimized: false, hasPost: true) == .thread)
                #expect(BrowserDock.landing(pull: distance, velocity: speed, expanded: true,
                                            minimized: false, hasPost: true) == .preview)
                #expect(BrowserDock.landing(pull: distance, velocity: speed, expanded: true,
                                            minimized: true, hasPost: true) == .minimize)
            }
        }
    }

    @MainActor @Test func explicitBlueskyBrowserKeepsTheSourceAndNavigationStack() throws {
        let post = try #require(BrowserRequest.uiTestSample.post)
        let url = try #require(bskyAppUrl(forPost: post.uri, authorHandle: post.author.handle))
        let router = Router()
        router.push(.post(uri: post.uri))
        let original = router.homePath
        router.openBrowser(url: url, post: post)
        #expect(router.browserRequest?.url == url)
        #expect(router.browserRequest?.post == post)
        #expect(router.pendingLink == nil)
        router.browserRequest = nil
        #expect(router.homePath == original)
    }

    @Test func flicksAndSlowDragsRespectTheStartingPosition() {
        func release(_ y: CGFloat, speed: CGFloat = 0, expanded: Bool = false,
                     minimized: Bool = true, post: Bool = true) -> BrowserDock.Landing {
            BrowserDock.landing(pull: y, velocity: speed, expanded: expanded, minimized: minimized, hasPost: post)
        }
        #expect(release(-10, speed: -900) == .stay)
        #expect(release(-22) == .stay)
        #expect(release(-22, speed: -800) == .thread)
        #expect(release(22, speed: 800, expanded: true) == .minimize)
        #expect(release(22, speed: -800, expanded: true) == .stay)
        #expect(release(-50) == .preview)
        #expect(release(-50, minimized: false) == .thread)
        #expect(release(-110) == .thread)
        #expect(release(-110, post: false) == .preview)
        #expect(release(50, minimized: false) == .minimize)
        #expect(release(50) == .stay)
    }

    @MainActor @Test func actionRowKeepsLargeCountsOnOneLine() {
        for width: CGFloat in [320, 390, 768] {
            let row = HStack(spacing: 0) {
                BrowserActionLabel(system: "bubble.left", count: "27")
                BrowserActionLabel(system: "arrow.2.squarepath", count: "128.5K")
                BrowserActionLabel(system: "heart", count: "999.9M")
                BrowserActionLabel(system: "bookmark", count: "")
                BrowserActionLabel(system: "square.and.arrow.up", count: "")
            }
            .padding(.horizontal, 8)
            .frame(width: width)
            .environment(\.dynamicTypeSize, .xxxLarge)
            let renderer = ImageRenderer(content: row)
            renderer.scale = 1
            let image = renderer.cgImage
            #expect(image?.width == Int(width))
            #expect(image?.height == 48)
        }
    }

    @MainActor @Test func toolbarAndDockShareOneGapAtBothHeights() {
        for width: CGFloat in [320, 390, 768] {
            for height: CGFloat in [72, 156] {
                let bar = BrowserBottomBar {
                    Color.clear.frame(height: 38)
                } content: {
                    Color.clear.frame(height: height)
                }
                .frame(width: width)
                let renderer = ImageRenderer(content: bar)
                renderer.scale = 1
                let image = renderer.cgImage
                #expect(image?.width == Int(width))
                #expect(image?.height == Int(38 + 4 + height))
            }
        }
    }
}
