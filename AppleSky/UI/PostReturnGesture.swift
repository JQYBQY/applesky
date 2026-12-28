import SwiftUI
import UIKit

/// Measure in window coordinates so scaling the post preview never moves the
/// gesture's reference point. A reversal before lift cancels even a long pull.
enum PostReturnMotion {
    static func follows(_ velocity: CGPoint) -> Bool {
        velocity.x > 0 && velocity.x > abs(velocity.y) * 1.35
    }

    /// A video scrubber, text field or gallery with earlier pages owns its horizontal drag.
    @MainActor static func accepts(_ touch: UITouch, in gesture: UIGestureRecognizer) -> Bool {
        guard !SwipeToPopExemptions.shared.contains(touch.location(in: nil)) else { return false }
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

    static func transform(_ drag: CGPoint, width: CGFloat) -> CGAffineTransform {
        let x = max(0, drag.x)
        let scale = 1 - min(0.22, 0.29 * x / max(1, width))
        return CGAffineTransform(translationX: x - (1 - scale) * width / 2, y: min(x, max(-x, drag.y)) * 0.35)
            .scaledBy(x: scale, y: scale)
    }

    static func commits(distance: CGFloat, velocity: CGFloat, width: CGFloat,
                        state: UIGestureRecognizer.State = .ended) -> Bool {
        guard state == .ended, width > 0, distance >= 18, velocity > -300 else { return false }
        return distance + max(0, velocity) * 0.14 >= width * 0.32
    }
}

/// Uniform scale keeps text and media undistorted. An oversized card is
/// bounded by its visible intersection with the navigation viewport.
struct PostEntrance {
    let center: CGPoint
    let scale: CGFloat

    init?(target: CGRect, viewport: CGRect) {
        let visible = target.intersection(viewport)
        guard !visible.isEmpty, viewport.width > 0, viewport.height > 0 else { return nil }
        center = CGPoint(x: visible.midX, y: visible.midY)
        scale = min(0.92, max(0.2, min(visible.width / viewport.width, visible.height / viewport.height)))
    }
}

/// Capture Home without the tapped card's stroke. Both the entrance and each
/// return drag can then draw the current state over the same clean snapshot.
struct GridLikeOutline {
    static let radius: CGFloat = 14
    static let width: CGFloat = 2.5
    let frame: CGRect
    let initiallyLiked: Bool

    init?(frame: CGRect, gridLiked: Bool?) {
        guard let gridLiked else { return nil }
        self.frame = frame
        initiallyLiked = gridLiked
    }

    @MainActor func visibleFrame(for uri: String, in store: InteractionStore) -> CGRect? {
        (store.localLike(for: uri) ?? initiallyLiked) ? frame : nil
    }

    @MainActor static func style(_ layer: CALayer, traits: UITraitCollection) {
        layer.cornerCurve = .continuous
        layer.cornerRadius = radius
        layer.borderWidth = width
        layer.borderColor = UIColor.systemPink.resolvedColor(with: traits).cgColor
    }

    @MainActor static func capture(card: UIView, snapshot: (Bool) -> UIView?) -> UIView? {
        let stroke = card.layer.borderWidth
        guard stroke > 0 else { return snapshot(false) }
        var result: UIView?
        UIView.performWithoutAnimation {
            card.layer.borderWidth = 0
            result = snapshot(true)
            card.layer.borderWidth = stroke
        }
        return result
    }

    @MainActor static func backdrop(_ snapshot: UIView, likeFrame: CGRect?, traits: UITraitCollection) -> UIView {
        guard let likeFrame else { return snapshot }
        let wrapper = UIView(frame: snapshot.bounds)
        wrapper.isUserInteractionEnabled = false
        wrapper.clipsToBounds = true
        snapshot.frame = wrapper.bounds
        wrapper.addSubview(snapshot)
        let stroke = CALayer()
        stroke.frame = likeFrame
        style(stroke, traits: traits)
        wrapper.layer.addSublayer(stroke)
        return wrapper
    }
}

/// A single snapshot at tap time gives the outgoing page something to
/// reveal while SwiftUI keeps the previous screen off the navigation stack's
/// visible hierarchy. No duplicate feed, AVPlayers or per-frame rendering.
@MainActor
final class PostReturnSource {
    weak var previous: UIViewController?
    weak var card: UIView?
    let snapshot: UIView
    let target: CGRect
    let outline: GridLikeOutline?
    let size: CGSize
    private var entered = false
    var canEnter: Bool { !entered && !target.isEmpty && previous != nil && previous?.navigationController?.topViewController === previous }

    /// Animate only the presentation layer. Layout, hit testing and the scroll
    /// view have their final dimensions from the first frame.
    func enter(_ page: UIView, in host: UIView) {
        guard !entered else { return }
        entered = true
        guard let container = page.superview, page !== host, page.isDescendant(of: host),
              let motion = PostEntrance(target: target, viewport: host.bounds) else { return }
        let background = GridLikeOutline.backdrop(snapshot, likeFrame: outline?.initiallyLiked == true ? outline?.frame : nil,
                                                  traits: host.traitCollection)
        background.frame = host.convert(host.bounds, to: container)
        container.insertSubview(background, belowSubview: page)
        let scale = CABasicAnimation(keyPath: "transform.scale")
        scale.fromValue = motion.scale
        scale.toValue = 1
        let position = CABasicAnimation(keyPath: "position")
        position.fromValue = host.convert(motion.center, to: container)
        position.toValue = page.layer.position
        let group = CAAnimationGroup()
        group.animations = [scale, position]
        group.duration = 0.18
        group.timingFunction = CAMediaTimingFunction(name: .easeOut)
        CATransaction.begin()
        CATransaction.setCompletionBlock { [weak background, weak container] in
            MainActor.assumeIsolated {
                if background?.superview === container { background?.removeFromSuperview() }
            }
        }
        page.layer.add(group, forKey: Self.entranceKey)
        CATransaction.commit()
    }

    static let entranceKey = "AppleSky.postEntrance"

    init?(card: UIView, gridLiked: Bool?) {
        guard !UIAccessibility.isReduceMotionEnabled, let previous = card.pushedController,
              let nav = previous.navigationController, nav.topViewController === previous,
              let host = nav.viewIfLoaded, host.window != nil,
              let snapshot = GridLikeOutline.capture(card: card, snapshot: host.snapshotView(afterScreenUpdates:)) else { return nil }
        self.previous = previous
        self.card = card
        self.snapshot = snapshot
        snapshot.frame = host.bounds
        snapshot.isUserInteractionEnabled = false
        snapshot.accessibilityElementsHidden = true
        size = host.bounds.size
        let frame = card.convert(card.bounds, to: host)
        target = frame.intersection(host.bounds)
        outline = GridLikeOutline(frame: frame, gridLiked: gridLiked)
    }
}

/// Keep native zoom for Back. Only a rightward, one-finger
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
        private var preview: PostReturnPreview?
        private var settling = false
        private var savedTransition: UIViewController.Transition?
        private var suspendedPops: [UIGestureRecognizer] = []

        override func viewDidAppear(_ animated: Bool) {
            super.viewDidAppear(animated)
            // A cancelled presentation can reappear without didDisappear.
            if page != nil, pan == nil { uninstall() }
            guard self.page == nil, let page = view.pushedController,
                  let nav = page.navigationController, nav.topViewController === page else { return }
            self.page = page
            savedTransition = page.preferredTransition
            guard let source = PostZoomAnchors.shared.returns[uri],
                  let previous = source.previous, nav.viewControllers.dropLast().last === previous,
                  nav.view.bounds.size == source.size, !source.target.isEmpty,
                  !UIAccessibility.isReduceMotionEnabled else {
                // Evicted or unavailable snapshots use the ordinary interactive
                // stack slide. A zoom with no return card can snap shut.
                page.preferredTransition = nil
                return
            }
            source.enter(page.view, in: nav.view)
            // Zoom installs its own interactive dismissal in addition to the
            // stack's edge and content pans. Only our drag owns this page.
            let options = UIViewController.Transition.ZoomOptions()
            options.interactiveDismissShouldBegin = { _ in false }
            page.preferredTransition = .zoom(options: options) { [weak source] _ in source?.card }
            suspendNativePops([nav.interactivePopGestureRecognizer, nav.interactiveContentPopGestureRecognizer])
            let pan = UIPanGestureRecognizer(target: self, action: #selector(dragged))
            pan.maximumNumberOfTouches = 1
            pan.delegate = self
            page.view.addGestureRecognizer(pan)
            self.pan = pan
        }

        func suspendNativePops(_ gestures: [UIGestureRecognizer?]) {
            for case let pop? in gestures where pop.isEnabled {
                if !suspendedPops.contains(where: { $0 === pop }) { suspendedPops.append(pop) }
                pop.isEnabled = false
            }
        }

        override func viewDidLayoutSubviews() {
            super.viewDidLayoutSubviews()
            // A captured background no longer covers the screen after rotation.
            // Give the stack its gestures back if a preview cannot be used.
            guard pan != nil, let page, let nav = page.navigationController, nav.topViewController === page,
                  nav.transitionCoordinator == nil else { return }
            if PostZoomAnchors.shared.returns[uri]?.size != nav.view.bounds.size || UIAccessibility.isReduceMotionEnabled {
                releasePan()
                page.preferredTransition = nil
            }
        }

        override func viewWillDisappear(_ animated: Bool) {
            super.viewWillDisappear(animated)
            // Return the stack gestures before a child screen installs its own.
            // Keep a landed preview in place until the underlying pop finishes.
            releasePan()
        }

        override func viewDidDisappear(_ animated: Bool) {
            super.viewDidDisappear(animated)
            uninstall()
        }

        private func releasePan() {
            if let pan { pan.view?.removeGestureRecognizer(pan) }
            pan = nil
            for pop in suspendedPops { pop.isEnabled = true }
            suspendedPops.removeAll()
            if !settling { reset() }
        }

        func uninstall() {
            releasePan()
            if let page { page.preferredTransition = savedTransition }
            page = nil
            savedTransition = nil
            reset()
        }

        func gestureRecognizer(_ gesture: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
            !settling && !UIAccessibility.isReduceMotionEnabled && PostReturnMotion.accepts(touch, in: gesture)
        }

        func gestureRecognizerShouldBegin(_ gesture: UIGestureRecognizer) -> Bool {
            guard let pan, PostReturnMotion.follows(pan.velocity(in: nil)),
                  let page, let nav = page.navigationController, nav.topViewController === page,
                  nav.transitionCoordinator == nil, nav.presentedViewController == nil,
                  let host = nav.viewIfLoaded, host.window != nil,
                  let source = PostZoomAnchors.shared.returns[uri],
                  let previous = source.previous, nav.viewControllers.dropLast().last === previous,
                  source.size == host.bounds.size, !source.target.isEmpty else { return false }
            // Even an immediate swipe back must snapshot the full-sized post.
            page.view.layer.removeAnimation(forKey: PostReturnSource.entranceKey)
            // If a snapshot is unavailable, decline before winning the pan.
            guard let post = host.snapshotView(afterScreenUpdates: false) else { return false }
            let outline = source.outline?.visibleFrame(for: uri, in: .shared)
            let background = GridLikeOutline.backdrop(source.snapshot, likeFrame: outline, traits: host.traitCollection)
            preview = PostReturnPreview(background: background, post: post, target: source.target)
            return true
        }

        // Let UIKit take over normally if this touch is not a return swipe.
        func gestureRecognizer(_ gesture: UIGestureRecognizer,
                               shouldBeRequiredToFailBy other: UIGestureRecognizer) -> Bool {
            guard let nav = page?.navigationController else { return false }
            guard other is UIPanGestureRecognizer || other is UISwipeGestureRecognizer,
                  let host = other.view, host === nav.view || host.isDescendant(of: nav.view),
                  let pageView = page?.viewIfLoaded else {
                return false
            }
            // A vertical list can begin its pan even for horizontal movement.
            // Defer it only through the initial direction check. Leave galleries
            // with horizontal travel and unrelated recognizers alone.
            if let scroll = host as? UIScrollView, other === scroll.panGestureRecognizer {
                return scroll.contentSize.width <= scroll.bounds.width + 1
            }
            return host === pageView || pageView.isDescendant(of: host)
        }

        @objc private func dragged(_ pan: UIPanGestureRecognizer) {
            guard let preview, let page, let nav = page.navigationController,
                  nav.topViewController === page, nav.transitionCoordinator == nil,
                  nav.view.bounds.size == preview.bounds.size else { reset(); return }
            let delta = pan.translation(in: nil)
            switch pan.state {
            case .began, .changed:
                if pan.state == .began { nav.view.addSubview(preview) }
                preview.follow(delta)
            case .ended, .cancelled, .failed:
                // No navigation writes until the finger is lifted and the
                // preview has landed. Reversal and system cancellation are free.
                let commit = PostReturnMotion.commits(
                    distance: delta.x, velocity: pan.velocity(in: nil).x, width: preview.bounds.width, state: pan.state)
                settling = true
                UIView.animate(withDuration: commit ? 0.23 : 0.17, delay: 0,
                               options: [.curveEaseOut, .beginFromCurrentState]) {
                    preview.settle(commit: commit)
                } completion: { [weak self, weak page, weak nav] finished in
                    guard let self, self.preview === preview else { return }
                    guard finished, commit, let page, let nav, nav.topViewController === page,
                          nav.transitionCoordinator == nil, nav.presentedViewController == nil,
                          nav.view.bounds.size == preview.bounds.size else { self.reset(); return }
                    var transaction = Transaction(animation: nil)
                    transaction.disablesAnimations = true
                    withTransaction(transaction) { self.close?() }
                    // Dismantling normally removes it with the popped page.
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
                        if self?.preview === preview { self?.reset() }
                    }
                }
            default: break
            }
        }

        private func reset() {
            preview?.removeFromSuperview()
            preview = nil
            settling = false
        }
    }
}

/// A disposable overlay. Neither the navigation stack, the live post, nor
/// Home ever gets a transform or mask, even if a transition is interrupted.
@MainActor
final class PostReturnPreview: UIView {
    private let post: UIView
    private let target: CGRect

    init(background: UIView, post: UIView, target: CGRect) {
        self.post = post
        self.target = target
        super.init(frame: CGRect(origin: .zero, size: background.bounds.size))
        accessibilityElementsHidden = true
        backgroundColor = .systemBackground
        background.frame = bounds
        addSubview(background)
        post.frame = bounds
        post.clipsToBounds = true
        post.layer.cornerCurve = .continuous
        addSubview(post)
    }

    required init?(coder: NSCoder) { nil }

    func follow(_ delta: CGPoint) {
        post.transform = PostReturnMotion.transform(delta, width: bounds.width)
        post.layer.cornerRadius = min(24, max(0, delta.x * 0.45))
    }

    func settle(commit: Bool) {
        guard commit else { follow(.zero); return }
        let scale = min(target.width / max(1, bounds.width), target.height / max(1, bounds.height))
        post.layer.cornerRadius = 14 / max(scale, 0.001)
        post.center = CGPoint(x: target.midX, y: target.midY)
        post.transform = CGAffineTransform(scaleX: scale, y: scale)
        post.alpha = 0
    }
}
