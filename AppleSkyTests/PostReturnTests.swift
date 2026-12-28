import UIKit
import Testing
@testable import AppleSky

struct PostReturnTests {
    @MainActor @Test func feedTapCommitsOnlyOneAction() async throws {
        let decision = FeedTapDecision()
        var events = [String]()
        func tap(_ point: CGPoint = .zero) {
            decision.tap(at: point, wait: .milliseconds(10), open: { events.append("open") },
                         like: { events.append("like") }, anticipate: { events.append("start") })
        }
        tap()
        #expect(events == ["start"])
        tap()
        try await Task.sleep(for: .milliseconds(35))
        #expect(events == ["start", "like"])
        tap()
        decision.cancel()
        tap()
        try await Task.sleep(for: .milliseconds(35))
        #expect(events == ["start", "like", "start", "start", "open"])
        events.removeAll()
        tap()
        tap(CGPoint(x: 100, y: 100))
        #expect(events == ["start", "open"])
    }

    @Test func entranceUsesOnlyTheVisibleCard() throws {
        let screen = CGRect(x: 0, y: 0, width: 390, height: 844)
        let card = CGRect(x: 195, y: 100, width: 195, height: 422)
        let motion = try #require(PostEntrance(target: card, viewport: screen))
        #expect(motion.scale == 0.5)
        #expect(motion.center == CGPoint(x: 292.5, y: 311))
        let clipped = CGRect(x: -100, y: -100, width: 200, height: 200)
        #expect(PostEntrance(target: clipped, viewport: screen)?.center == CGPoint(x: 50, y: 50))
        #expect(PostEntrance(target: .zero, viewport: screen) == nil)
        #expect(PostEntrance(target: card, viewport: .zero) == nil)
    }

    @MainActor @Test func openingRequestIsSingleUseAndViewerScoped() async throws {
        let requests = OpeningThread()
        let now = ContinuousClock.now
        let result = ThreadView()
        requests.start(uri: "one", generation: 1, now: now, speculative: true) { result }
        requests.start(uri: "one", generation: 1, now: now) { ThreadView() }
        #expect(requests.take(uri: "other", generation: 1, now: now) == nil)
        let task = try #require(requests.take(uri: "one", generation: 1, now: now))
        #expect(requests.take(uri: "one", generation: 1, now: now) == nil)
        let loaded = try await task.value
        #expect(loaded === result)
        requests.start(uri: "two", generation: 1, now: now) { result }
        #expect(requests.take(uri: "two", generation: 2, now: now) == nil)
        requests.start(uri: "one", generation: 2, now: now) { result }
        #expect(requests.take(uri: "one", generation: 2, now: now + .seconds(5)) == nil)
    }

    @MainActor @Test func returnOutlineIsBehindTheMovingPostAndNeverBakedIntoHome() throws {
        let home = UIView(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        let post = UIView(frame: home.bounds)
        let card = CGRect(x: 12, y: -90, width: 180, height: 380)
        let target = card.intersection(home.bounds)
        #expect(GridLikeOutline(frame: card, gridLiked: nil) == nil)
        let background = GridLikeOutline.backdrop(home, likeFrame: card, traits: home.traitCollection)
        let preview = PostReturnPreview(background: background, post: post, target: target)
        let layers = try #require(background.layer.sublayers)
        let index = try #require(layers.firstIndex { $0.borderWidth == GridLikeOutline.width })
        #expect(layers.first === home.layer)
        #expect(preview.subviews.first === background)
        #expect(preview.subviews.last === post)
        #expect(layers[index].frame == card)
        #expect(layers[index].animationKeys()?.isEmpty != false)
        preview.follow(CGPoint(x: 140, y: 0))
        #expect(layers[index].frame == card)
        preview.settle(commit: false)
        let clean = GridLikeOutline.backdrop(home, likeFrame: nil, traits: home.traitCollection)
        #expect(clean === home)
        let next = PostReturnPreview(background: clean, post: UIView(), target: target)
        #expect(next.layer.sublayers?.contains { $0.borderWidth == GridLikeOutline.width } == false)
        #expect(home.layer.sublayers?.isEmpty != false)
    }

    @MainActor @Test func likedCardCaptureOmitsOnlyItsStrokeAndRestoresItEvenOnFailure() {
        let card = UIView()
        let neighbor = UIView()
        let home = UIView()
        GridLikeOutline.style(neighbor.layer, traits: neighbor.traitCollection)
        let plain = GridLikeOutline.capture(card: card) { afterUpdates in
            #expect(!afterUpdates)
            return home
        }
        #expect(plain === home)
        GridLikeOutline.style(card.layer, traits: card.traitCollection)
        for succeeds in [true, false] {
            let result = GridLikeOutline.capture(card: card) { afterUpdates in
                #expect(afterUpdates)
                #expect(card.layer.borderWidth == 0)
                #expect(neighbor.layer.borderWidth == GridLikeOutline.width)
                return succeeds ? home : nil
            }
            #expect((result === home) == succeeds)
            #expect(card.layer.borderWidth == GridLikeOutline.width)
        }
    }

    @MainActor @Test func onlyThePostPreviewMovesUntilRelease() {
        let stack = UIView(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        let home = UIView(frame: stack.bounds)
        let post = UIView(frame: stack.bounds)
        let target = CGRect(x: 12, y: 140, width: 180, height: 210)
        let preview = PostReturnPreview(background: home, post: post, target: target)
        stack.addSubview(preview)
        for distance: CGFloat in [20, 220, 80] {
            preview.follow(CGPoint(x: distance, y: 0))
            #expect(abs(post.frame.minX - distance) < 0.001)
            #expect(post.alpha == 1)
            #expect(stack.transform.isIdentity && home.transform.isIdentity)
        }
        preview.settle(commit: false)
        #expect(post.frame == stack.bounds)
        preview.settle(commit: true)
        #expect(post.center == CGPoint(x: target.midX, y: target.midY))
        #expect(post.alpha == 0)
    }

    @Test func horizontalDragsTrackTheLeftEdgeAndReverseToIdentity() {
        #expect(PostReturnMotion.follows(.init(x: 240, y: -50)))
        #expect(!PostReturnMotion.follows(.init(x: 180, y: 300)))
        #expect(!PostReturnMotion.follows(.init(x: -240, y: -50)))
        for distance: CGFloat in [16, 120, 170, 45, 0] {
            let transform = PostReturnMotion.transform(.init(x: distance, y: 0), width: 390)
            let left = CGPoint(x: -195, y: 0).applying(transform).x + 195
            #expect(abs(left - distance) < 0.001)
            #expect(transform.a == transform.d)
            if distance == 0 { #expect(transform.isIdentity) }
        }
    }

    @MainActor @Test func postTemporarilyOwnsBothBackGestures() {
        let edge = UIScreenEdgePanGestureRecognizer()
        let content = UIPanGestureRecognizer()
        let disabled = UIPanGestureRecognizer()
        disabled.isEnabled = false
        let controller = PostReturnGesture.Controller()
        controller.suspendNativePops([edge, content, nil, disabled])
        #expect(!edge.isEnabled && !content.isEnabled)
        controller.uninstall()
        #expect(edge.isEnabled && content.isEnabled)
        #expect(!disabled.isEnabled)
    }

    @Test func evenAFastFullWidthSwipeCannotCommitBeforeRelease() {
        for state in [UIGestureRecognizer.State.began, .changed, .cancelled, .failed] {
            #expect(!PostReturnMotion.commits(distance: 390, velocity: 1200, width: 390, state: state))
        }
        #expect(PostReturnMotion.commits(distance: 390, velocity: 1200, width: 390, state: .ended))
    }

    @Test func releaseRequiresTravelOrFlickAndHonorsReversal() {
        #expect(!PostReturnMotion.commits(distance: 10, velocity: 1500, width: 390))
        #expect(!PostReturnMotion.commits(distance: 56, velocity: 0, width: 390))
        #expect(PostReturnMotion.commits(distance: 56, velocity: 850, width: 390))
        #expect(PostReturnMotion.commits(distance: 170, velocity: 0, width: 390))
        #expect(!PostReturnMotion.commits(distance: 170, velocity: -600, width: 390))
    }
}
