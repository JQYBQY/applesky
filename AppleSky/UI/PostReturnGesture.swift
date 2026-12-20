import SwiftUI
import UIKit

/// Measure in window coordinates so scaling the live post never moves the
/// gesture's reference point. A reversal before lift cancels even a long pull.
enum PostReturnMotion {
    static func follows(_ velocity: CGPoint) -> Bool {
        velocity.x > 0 && velocity.x > abs(velocity.y) * 1.35
    }

    static func transform(_ drag: CGPoint, width: CGFloat) -> CGAffineTransform {
        let x = max(0, drag.x)
        let scale = 1 - min(0.22, 0.29 * x / max(1, width))
        return CGAffineTransform(translationX: x - (1 - scale) * width / 2, y: min(x, max(-x, drag.y)) * 0.35)
            .scaledBy(x: scale, y: scale)
    }

    static func commits(distance: CGFloat, velocity: CGFloat, width: CGFloat) -> Bool {
        guard width > 0, distance >= 18, velocity > -300 else { return false }
        return distance + max(0, velocity) * 0.14 >= width * 0.32
    }
}

/// A single snapshot at tap time gives the outgoing page something to
/// reveal while SwiftUI keeps the previous screen off the navigation stack's
/// visible hierarchy. No duplicate feed, AVPlayers or per-frame rendering.
@MainActor
final class PostReturnSource {
    weak var previous: UIViewController?
    let background: UIView
    let target: CGRect
    let size: CGSize

    init?(card: UIView) {
        guard !UIAccessibility.isReduceMotionEnabled, let previous = card.pushedController,
              let nav = previous.navigationController, nav.topViewController === previous,
              let host = nav.viewIfLoaded, host.window != nil,
              let snapshot = host.snapshotView(afterScreenUpdates: false) else { return nil }
        self.previous = previous
        background = snapshot
        background.isUserInteractionEnabled = false
        background.accessibilityElementsHidden = true
        size = host.bounds.size
        target = card.convert(card.bounds, to: host).intersection(host.bounds)
    }
}

/// Keep native zoom for entry and Back. Only a rightward, one-finger
/// drag on a card-originated post owns an interactive return.
struct PostReturnGesture: UIViewControllerRepresentable {
    let uri: String
    let close: () -> Void

    func makeUIViewController(context: Context) -> Controller {
        let controller = Controller()
        controller.view.isUserInteractionEnabled = false
        return controller
    }

    func updateUIViewController(_ controller: Controller, context: Context) {
        controller.uri = uri
        controller.close = close
    }

    static func dismantleUIViewController(_ controller: Controller, coordinator: ()) {
        controller.uninstall()
    }

    final class Controller: UIViewController, UIGestureRecognizerDelegate {
        var uri = ""
        var close: (() -> Void)?
        private weak var page: UIViewController?
        private weak var pan: UIPanGestureRecognizer?
        private weak var moving: UIView?
        private let shade = UIView()
        private let crop = UIView()
        private var source: PostReturnSource?
        private var settling = false

        override func viewDidAppear(_ animated: Bool) {
            super.viewDidAppear(animated)
            guard pan == nil, let page = view.pushedController,
                  let source = PostZoomAnchors.shared.returns[uri],
                  let previous = source.previous,
                  page.navigationController?.viewControllers.dropLast().last === previous else { return }
            self.page = page
            let pan = UIPanGestureRecognizer(target: self, action: #selector(dragged))
            pan.maximumNumberOfTouches = 1
            pan.delegate = self
            page.view.addGestureRecognizer(pan)
            self.pan = pan
        }

        override func viewDidDisappear(_ animated: Bool) {
            super.viewDidDisappear(animated)
            uninstall()
        }

        func uninstall() {
            if let pan { pan.view?.removeGestureRecognizer(pan) }
            pan = nil
            reset()
        }

        func gestureRecognizer(_ gesture: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
            guard !settling, !UIAccessibility.isReduceMotionEnabled,
                  !SwipeToPopExemptions.shared.contains(touch.location(in: nil)) else { return false }
            var ancestor = touch.view
            while let view = ancestor, view !== gesture.view {
                if view is UITextField || (view as? UITextView)?.isEditable == true { return false }
                if let scroll = view as? UIScrollView, scroll.isScrollEnabled,
                   scroll.contentSize.width > scroll.bounds.width + 1,
                   scroll.contentOffset.x > -scroll.adjustedContentInset.left + 1 { return false }
                ancestor = view.superview
            }
            return true
        }

        func gestureRecognizerShouldBegin(_ gesture: UIGestureRecognizer) -> Bool {
            guard let pan, PostReturnMotion.follows(pan.velocity(in: nil)),
                  let page, let nav = page.navigationController, nav.topViewController === page,
                  nav.transitionCoordinator == nil, nav.presentedViewController == nil,
                  let host = nav.viewIfLoaded, host.superview != nil, host.transform.isIdentity,
                  host.mask == nil, host.layer.mask == nil,
                  let source = PostZoomAnchors.shared.returns[uri],
                  let previous = source.previous, nav.viewControllers.dropLast().last === previous,
                  source.size == host.bounds.size, !source.target.isEmpty else { return false }
            return true
        }

        // Let UIKit take over normally if this touch is not a return swipe.
        func gestureRecognizer(_ gesture: UIGestureRecognizer,
                               shouldBeRequiredToFailBy other: UIGestureRecognizer) -> Bool {
            guard let nav = page?.navigationController else { return false }
            if other === nav.interactivePopGestureRecognizer ||
                other === nav.interactiveContentPopGestureRecognizer { return true }
            guard other is UIPanGestureRecognizer, let host = other.view, let pageView = page?.viewIfLoaded else {
                return false
            }
            // A vertical list can begin its pan even for horizontal movement.
            // Defer it only through the initial direction check. Leave galleries
            // with horizontal travel and unrelated recognizers alone.
            if let scroll = host as? UIScrollView, other === scroll.panGestureRecognizer {
                return scroll.contentSize.width <= scroll.bounds.width + 1
            }
            return host === nav.view || (pageView.isDescendant(of: host) && host.isDescendant(of: nav.view))
        }

        @objc private func dragged(_ pan: UIPanGestureRecognizer) {
            if pan.state == .began {
                guard let host = page?.navigationController?.view, let parent = host.superview,
                      let source = PostZoomAnchors.shared.returns[uri] else { return }
                moving = host
                self.source = source
                source.background.frame = host.frame
                parent.insertSubview(source.background, belowSubview: host)
                shade.backgroundColor = .black
                shade.alpha = 0.36
                shade.frame = source.background.bounds
                source.background.addSubview(shade)
                crop.backgroundColor = .black
                crop.frame = host.bounds
                crop.layer.cornerCurve = .continuous
                host.mask = crop
            }
            guard let host = moving, let source, !settling else { return }
            let drag = pan.translation(in: nil)
            let width = host.bounds.width
            switch pan.state {
            case .began, .changed:
                host.transform = PostReturnMotion.transform(drag, width: width)
                crop.layer.cornerRadius = min(24, max(0, drag.x * 0.45))
            case .ended, .failed, .cancelled:
                let commit = pan.state == .ended && PostReturnMotion.commits(
                    distance: drag.x, velocity: pan.velocity(in: nil).x, width: width)
                settling = true
                let target = source.target
                let scale = target.width / width
                let height = min(host.bounds.height, target.height / scale)
                UIView.animate(withDuration: commit ? 0.24 : 0.2, delay: 0,
                               options: [.curveEaseOut, .beginFromCurrentState]) {
                    self.shade.alpha = 0
                    self.crop.layer.cornerRadius = commit ? 14 / scale : 0
                    if commit {
                        // Crop tall posts to the card without stretching the video.
                        self.crop.frame = host.bounds.insetBy(dx: 0, dy: (host.bounds.height - height) / 2)
                        host.transform = CGAffineTransform(translationX: target.midX - host.bounds.midX,
                                                           y: target.midY - host.bounds.midY)
                            .scaledBy(x: scale, y: scale)
                    } else {
                        host.transform = .identity
                    }
                } completion: { [weak self] finished in
                    guard let self, self.source === source else { return }
                    guard commit, finished, let page = self.page,
                          page.navigationController?.topViewController === page else { self.reset(); return }
                    // The live page already reached its destination. Do not
                    // run a second system zoom, or pop on a cancelled gesture.
                    var transaction = Transaction(animation: nil)
                    transaction.disablesAnimations = true
                    withTransaction(transaction) { self.close?() }
                    // Normally viewDidDisappear restores the host in the same
                    // turn. Never leave it transformed if navigation was denied.
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
                        if self?.source === source { self?.reset() }
                    }
                }
            default: break
            }
        }

        private func reset() {
            guard let moving else { return }
            UIView.performWithoutAnimation {
                if moving.mask === crop { moving.mask = nil }
                moving.transform = .identity
                shade.removeFromSuperview()
                source?.background.removeFromSuperview()
            }
            source = nil
            self.moving = nil
            settling = false
        }
    }
}
