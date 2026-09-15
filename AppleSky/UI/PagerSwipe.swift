import SwiftUI
import UIKit

/// One step between Home panes, in pane order rather than finger direction.
enum PagerStep {
    case previous, next
}

extension View {
    /// A swipe that moves a whole pane or nothing.
    ///
    /// Nothing follows the finger. The moment a drag is clearly sideways and has gone far
    /// enough to mean it, `onStep` fires once and the caller animates the rest — so a pane
    /// can't be held halfway, and letting go slowly never leaves you between two. `canStep`
    /// is asked before the gesture may even begin: a swipe toward an edge with nothing past
    /// it never starts, so nothing moves and nothing rubber-bands at the ends.
    ///
    /// Like the back swipe, it's a pan on the navigation stack's own controller, so it sees
    /// the touch over a video, a card or a list — and regions that own their horizontal drag
    /// (a video's scrub bar, via `swipeToPopExempt()`) keep it. On a pushed screen, pass
    /// `reservingLeadingEdge` so the system's edge swipe back keeps its strip.
    func pagerSwipe(reservingLeadingEdge: Bool = false,
                    canStep: @escaping (PagerStep) -> Bool,
                    onStep: @escaping (PagerStep) -> Void) -> some View {
        background(
            PagerSwipeInstaller(reservesLeadingEdge: reservingLeadingEdge,
                                canStep: canStep, onStep: onStep)
                .frame(width: 0, height: 0)
        )
    }
}

private struct PagerSwipeInstaller: UIViewRepresentable {
    let reservesLeadingEdge: Bool
    let canStep: (PagerStep) -> Bool
    let onStep: (PagerStep) -> Void

    func makeUIView(context: Context) -> UIView {
        let probe = WindowProbe()
        probe.isUserInteractionEnabled = false
        // The stack's controller is only reachable once the view is in a window.
        probe.onAttach = { [coordinator = context.coordinator] view in coordinator.install(from: view) }
        return probe
    }

    func updateUIView(_ view: UIView, context: Context) {
        context.coordinator.reservesLeadingEdge = reservesLeadingEdge
        context.coordinator.canStep = canStep
        context.coordinator.onStep = onStep
        context.coordinator.install(from: view)
    }

    func makeCoordinator() -> PagerSwipeCoordinator {
        PagerSwipeCoordinator(canStep: canStep, onStep: onStep)
    }

    static func dismantleUIView(_ view: UIView, coordinator: PagerSwipeCoordinator) {
        coordinator.remove()
    }

    final class WindowProbe: UIView {
        var onAttach: ((UIView) -> Void)?

        override func didMoveToWindow() {
            super.didMoveToWindow()
            if window != nil { onAttach?(self) }
        }
    }
}

@MainActor
final class PagerSwipeCoordinator: NSObject, UIGestureRecognizerDelegate {
    var canStep: (PagerStep) -> Bool
    var onStep: (PagerStep) -> Void
    var reservesLeadingEdge = false

    private weak var pan: UIPanGestureRecognizer?
    /// One step per drag, however far the finger keeps going.
    private var fired = false
    /// Scroll views dragging alongside this swipe. They're cut off the moment it commits,
    /// so the pane being left doesn't keep scrolling under a finger that's no longer on it.
    private let companions = NSHashTable<UIGestureRecognizer>.weakObjects()

    /// Sideways travel that commits. Small on purpose: the step should happen as soon as the
    /// intent is clear, not after dragging a pane's width of nothing.
    static let commitDistance: CGFloat = 24
    /// A flick that lifts off before `commitDistance` still counts at this speed (pt/s).
    static let commitVelocity: CGFloat = 300
    /// How much more sideways than vertical a drag must be — about 32° off horizontal, which
    /// a thumb's natural arc while scrolling the feed stays inside.
    static let dominance: CGFloat = 1.6
    /// The strip the system's own back swipe owns on a pushed screen.
    static let backEdge: CGFloat = 24

    init(canStep: @escaping (PagerStep) -> Bool, onStep: @escaping (PagerStep) -> Void) {
        self.canStep = canStep
        self.onStep = onStep
    }

    func install(from probe: UIView) {
        guard pan == nil, probe.window != nil, let host = probe.pushedController?.view else { return }
        let recognizer = UIPanGestureRecognizer(target: self, action: #selector(handlePan))
        recognizer.delegate = self
        recognizer.maximumNumberOfTouches = 1
        // Two-finger trackpad swipes on iPad page too, as they did with the old scroll view.
        recognizer.allowedScrollTypesMask = .continuous
        recognizer.delaysTouchesBegan = false
        recognizer.delaysTouchesEnded = false
        // `cancelsTouchesInView` stays on: once this is a swipe, the card under the finger
        // must not also open.
        host.addGestureRecognizer(recognizer)
        pan = recognizer
    }

    func remove() {
        if let pan { pan.view?.removeGestureRecognizer(pan) }
        pan = nil
    }

    @objc private func handlePan(_ gesture: UIPanGestureRecognizer) {
        guard let view = gesture.view else { return }
        let translation = gesture.translation(in: view)

        switch gesture.state {
        case .began:
            fired = false
        case .changed:
            guard !fired, abs(translation.x) >= Self.commitDistance, isSideways(translation) else { return }
            commit(towards: translation.x)
        case .ended:
            let velocity = gesture.velocity(in: view)
            if !fired, translation.x != 0, abs(velocity.x) >= Self.commitVelocity, isSideways(translation) {
                commit(towards: translation.x)
            }
            reset()
        case .cancelled, .failed:
            reset()
        default:
            break
        }
    }

    private func isSideways(_ translation: CGPoint) -> Bool {
        abs(translation.x) > abs(translation.y) * Self.dominance
    }

    /// A finger moving left brings in the pane on the right.
    private func commit(towards dx: CGFloat) {
        let step: PagerStep = dx < 0 ? .next : .previous
        guard canStep(step) else { return }
        fired = true
        // Toggling a recognizer off and on is how UIKit cancels one mid-gesture.
        for other in companions.allObjects {
            other.isEnabled = false
            other.isEnabled = true
        }
        companions.removeAllObjects()
        onStep(step)
    }

    private func reset() {
        fired = false
        companions.removeAllObjects()
    }

    // MARK: UIGestureRecognizerDelegate

    func gestureRecognizerShouldBegin(_ gesture: UIGestureRecognizer) -> Bool {
        // Anything remembered from a drag that never became a swipe is stale by now.
        companions.removeAllObjects()
        guard let pan = gesture as? UIPanGestureRecognizer, let view = pan.view else { return false }
        let velocity = pan.velocity(in: view)
        guard velocity.x != 0, abs(velocity.x) > abs(velocity.y) * Self.dominance else { return false }
        // Nothing past this edge: don't start at all.
        return canStep(velocity.x < 0 ? .next : .previous)
    }

    func gestureRecognizer(_ gesture: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        guard let view = gesture.view else { return false }
        if reservesLeadingEdge, touch.location(in: view).x <= Self.backEdge { return false }
        return !SwipeToPopExemptions.shared.contains(touch.location(in: nil))
    }

    func gestureRecognizer(_ gesture: UIGestureRecognizer,
                           shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
        // Runs alongside a pane's own scrolling, so a sideways swipe that starts mid-scroll
        // still counts. Anything else that claims the drag — the scrub bar, hold-to-speed on
        // a video — wins outright.
        guard other.view is UIScrollView else { return false }
        companions.add(other)
        return true
    }
}
