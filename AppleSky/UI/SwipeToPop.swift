import SwiftUI
import UIKit

extension View {
    /// Marks a region whose own horizontal drag must win — a video's scrub bar. Neither the
    /// left swipe nor the Home pane swipe starts inside it.
    func swipeToPopExempt() -> some View {
        overlay(SwipeToPopExemptRegion().allowsHitTesting(false))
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
