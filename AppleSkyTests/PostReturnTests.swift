import UIKit
import Testing
@testable import AppleSky

struct PostReturnTests {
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

    @Test func releaseRequiresTravelOrFlickAndHonorsReversal() {
        #expect(!PostReturnMotion.commits(distance: 10, velocity: 1500, width: 390))
        #expect(!PostReturnMotion.commits(distance: 56, velocity: 0, width: 390))
        #expect(PostReturnMotion.commits(distance: 56, velocity: 850, width: 390))
        #expect(PostReturnMotion.commits(distance: 170, velocity: 0, width: 390))
        #expect(!PostReturnMotion.commits(distance: 170, velocity: -600, width: 390))
    }
}
