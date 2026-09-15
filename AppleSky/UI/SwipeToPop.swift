import SwiftUI
import UIKit

/// Swipe left on a pushed screen for its forward action — on a post, its author.
///
/// Only leftward. Going *back* is the navigation stack's own swipe, which on iOS 26 works from
/// anywhere on the screen and slides the previous screen back in under your finger. A home-made
/// back swipe can't do that: the screen underneath isn't drawn until the pop actually happens,
/// so dragging one away only ever revealed an empty window behind it.
///
/// It's a pan on the pushed controller itself, so it sees the touch over a video, over the
/// thread, over a link card; regions that own their horizontal drags (a video's scrub bar) opt
/// out with `swipeToPopExempt()`.
extension View {
    func swipeLeftAction(_ action: @escaping () -> Void) -> some View {
        modifier(SwipeLeftModifier(action: action))
    }

    /// Marks a region whose own horizontal drag must win — a video's scrub bar. Neither the
    /// left swipe nor the Home pane swipe starts inside it.
    func swipeToPopExempt() -> some View {
        overlay(SwipeToPopExemptRegion().allowsHitTesting(false))
    }
}

// MARK: - Gesture

private struct SwipeLeftModifier: ViewModifier {
    var action: () -> Void

    func body(content: Content) -> some View {
        content.background(
            SwipeLeftInstaller(action: action)
                .frame(width: 0, height: 0)
        )
    }
}

private struct SwipeLeftInstaller: UIViewRepresentable {
    let action: () -> Void

    func makeUIView(context: Context) -> UIView {
        let probe = ProbeView()
        probe.isUserInteractionEnabled = false
        // The pushed controller only exists once the view is in a window.
        probe.onAttach = { [coordinator = context.coordinator] view in coordinator.install(from: view) }
        return probe
    }

    func updateUIView(_ view: UIView, context: Context) {
        context.coordinator.action = action
        context.coordinator.install(from: view)
    }

    func makeCoordinator() -> SwipeLeftCoordinator {
        SwipeLeftCoordinator(action: action)
    }

    static func dismantleUIView(_ view: UIView, coordinator: SwipeLeftCoordinator) {
        coordinator.remove()
    }

    /// Reports the moment it lands in a window, which is when the responder chain reaches
    /// the pushed view controller.
    final class ProbeView: UIView {
        var onAttach: ((UIView) -> Void)?

        override func didMoveToWindow() {
            super.didMoveToWindow()
            if window != nil { onAttach?(self) }
        }
    }
}

@MainActor
final class SwipeLeftCoordinator: NSObject, UIGestureRecognizerDelegate {
    var action: () -> Void

    private weak var pushed: UIViewController?
    private weak var pan: UIPanGestureRecognizer?
    /// One action per drag.
    private var fired = false

    /// How far left before the swipe means it.
    private static let distance: CGFloat = 72

    init(action: @escaping () -> Void) {
        self.action = action
    }

    func install(from probe: UIView) {
        guard pan == nil, probe.window != nil, let controller = probe.pushedController else { return }
        let recognizer = UIPanGestureRecognizer(target: self, action: #selector(handlePan))
        recognizer.delegate = self
        // This one only watches: buttons, the scrub bar and the thread's own scrolling all
        // keep the touches they would have had.
        recognizer.cancelsTouchesInView = false
        recognizer.delaysTouchesBegan = false
        recognizer.delaysTouchesEnded = false
        controller.view.addGestureRecognizer(recognizer)
        pan = recognizer
        pushed = controller
    }

    func remove() {
        if let pan { pan.view?.removeGestureRecognizer(pan) }
        pan = nil
    }

    /// False in a sheet or at the root of a stack.
    private var isPushed: Bool {
        guard let pushed, let nav = pushed.navigationController else { return false }
        return nav.viewControllers.count > 1 && nav.topViewController === pushed
    }

    @objc private func handlePan(_ gesture: UIPanGestureRecognizer) {
        guard let view = gesture.view else { return }
        let translation = gesture.translation(in: view)

        switch gesture.state {
        case .began:
            fired = false
        case .changed:
            guard !fired, translation.x < -Self.distance,
                  abs(translation.x) > abs(translation.y) * 1.2 else { return }
            fired = true
            action()
        case .ended, .cancelled, .failed:
            fired = false
        default:
            break
        }
    }

    // MARK: UIGestureRecognizerDelegate

    func gestureRecognizerShouldBegin(_ gesture: UIGestureRecognizer) -> Bool {
        guard isPushed, let pan = gesture as? UIPanGestureRecognizer, let view = pan.view else { return false }
        let velocity = pan.velocity(in: view)
        // Leftward only, and clearly horizontal: a rightward swipe is the stack's back swipe,
        // and scrolling the thread is never interrupted.
        return velocity.x < 0 && abs(velocity.x) > abs(velocity.y) * 1.4
    }

    func gestureRecognizer(_ gesture: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        !SwipeToPopExemptions.shared.contains(touch.location(in: nil))
    }

    func gestureRecognizer(_ gesture: UIGestureRecognizer,
                           shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
        // Runs alongside scrolling, so a sideways swipe that starts mid-scroll still counts.
        other.view is UIScrollView
    }
}

extension UIView {
    /// The controller the navigation stack is showing this view in — pushed, or its root.
    /// SwiftUI nests hosting controllers, so the nearest one in the responder chain is often
    /// a child of it.
    var pushedController: UIViewController? {
        var responder: UIResponder? = self
        while let current = responder, !(current is UIViewController) { responder = current.next }
        guard var controller = responder as? UIViewController else { return nil }
        while let parent = controller.parent, !(parent is UINavigationController) { controller = parent }
        return controller.parent is UINavigationController ? controller : nil
    }
}

// MARK: - Exempt regions

/// Rectangles horizontal navigation swipes must not start in. Registered by the views themselves, so a
/// scrub bar keeps its horizontal drag wherever it happens to be on screen.
@MainActor
final class SwipeToPopExemptions {
    static let shared = SwipeToPopExemptions()

    private let views = NSHashTable<UIView>.weakObjects()

    func register(_ view: UIView) { views.add(view) }
    func unregister(_ view: UIView) { views.remove(view) }

    /// `point` is in window coordinates.
    func contains(_ point: CGPoint) -> Bool {
        views.allObjects.contains { view in
            guard view.window != nil else { return false }
            // A little slack: a finger aiming for a 3pt line lands near it, not on it.
            return view.convert(view.bounds, to: nil).insetBy(dx: -10, dy: -10).contains(point)
        }
    }
}

private struct SwipeToPopExemptRegion: UIViewRepresentable {
    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        view.isUserInteractionEnabled = false
        SwipeToPopExemptions.shared.register(view)
        return view
    }

    func updateUIView(_ view: UIView, context: Context) {}

    static func dismantleUIView(_ view: UIView, coordinator: ()) {
        SwipeToPopExemptions.shared.unregister(view)
    }
}
