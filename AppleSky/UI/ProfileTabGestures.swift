import SwiftUI
import UIKit

/// Double tap and press-and-hold on the Profile tab.
///
/// The system tab bar has no per-tab gestures, so this finds the real `UITabBar` once the app is
/// on screen and handles only Profile touches. Wait for double tap and hold to
/// fail before selecting the tab, so switching accounts never first opens Profile.
struct ProfileTabGestures: UIViewRepresentable {
    let onTap: () -> Void
    let onDoubleTap: () -> Void
    let onLongPress: () -> Void

    func makeUIView(context: Context) -> Probe {
        let probe = Probe()
        probe.isUserInteractionEnabled = false
        probe.onAttach = { [coordinator = context.coordinator] view in coordinator.install(from: view) }
        return probe
    }

    func updateUIView(_ view: Probe, context: Context) {
        context.coordinator.onTap = onTap
        context.coordinator.onDoubleTap = onDoubleTap
        context.coordinator.onLongPress = onLongPress
        context.coordinator.install(from: view)
    }

    func makeCoordinator() -> ProfileTabGestureCoordinator {
        ProfileTabGestureCoordinator(onTap: onTap, onDoubleTap: onDoubleTap, onLongPress: onLongPress)
    }

    static func dismantleUIView(_ view: Probe, coordinator: ProfileTabGestureCoordinator) {
        coordinator.remove()
    }

    final class Probe: UIView {
        var onAttach: ((UIView) -> Void)?

        override func didMoveToWindow() {
            super.didMoveToWindow()
            guard window != nil else { return }
            onAttach?(self)
            // The tab bar can land in the window a moment after this does; look again then.
            DispatchQueue.main.async { [weak self] in
                guard let self, self.window != nil else { return }
                self.onAttach?(self)
            }
        }
    }
}

@MainActor
final class ProfileTabGestureCoordinator: NSObject, UIGestureRecognizerDelegate {
    var onTap: () -> Void
    var onDoubleTap: () -> Void
    var onLongPress: () -> Void

    private weak var tabBar: UITabBar?
    private var recognizers: [UIGestureRecognizer] = []

    init(onTap: @escaping () -> Void, onDoubleTap: @escaping () -> Void, onLongPress: @escaping () -> Void) {
        self.onTap = onTap
        self.onDoubleTap = onDoubleTap
        self.onLongPress = onLongPress
    }

    func install(from probe: UIView) {
        guard tabBar == nil, let window = probe.window, let bar = Self.tabBar(in: window) else { return }

        let doubleTap = UITapGestureRecognizer(target: self, action: #selector(handleDoubleTap(_:)))
        doubleTap.numberOfTapsRequired = 2
        let hold = UILongPressGestureRecognizer(target: self, action: #selector(handleHold(_:)))
        hold.minimumPressDuration = 0.45

        let singleTap = UITapGestureRecognizer(target: self, action: #selector(handleTap(_:)))
        singleTap.require(toFail: doubleTap)
        doubleTap.require(toFail: hold)
        recognizers = [singleTap, doubleTap, hold]
        for recognizer in recognizers {
            recognizer.delaysTouchesBegan = true
            recognizer.cancelsTouchesInView = true
            recognizer.delegate = self
            bar.addGestureRecognizer(recognizer)
        }
        tabBar = bar
    }

    func remove() {
        for recognizer in recognizers { recognizer.view?.removeGestureRecognizer(recognizer) }
        recognizers = []
        tabBar = nil
    }

    @objc private func handleTap(_ gesture: UITapGestureRecognizer) {
        if gesture.state == .ended { onTap() }
    }

    @objc private func handleDoubleTap(_ gesture: UITapGestureRecognizer) {
        guard gesture.state == .ended else { return }
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        onDoubleTap()
    }

    @objc private func handleHold(_ gesture: UILongPressGestureRecognizer) {
        guard gesture.state == .began else { return }
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        onLongPress()
    }

    // MARK: UIGestureRecognizerDelegate

    /// Profile is the last of the five tabs, so its item sits in the bar's trailing fifth.
    func gestureRecognizer(_ gesture: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        guard let bar = tabBar, bar.bounds.width > 0 else { return false }
        let x = touch.location(in: bar).x
        if bar.effectiveUserInterfaceLayoutDirection == .rightToLeft {
            return x <= bar.bounds.width * 0.2
        }
        return x >= bar.bounds.width * 0.8
    }

    // The system bar can select through a recognizer instead of UIControl events.
    func gestureRecognizer(_ gesture: UIGestureRecognizer,
                           shouldBeRequiredToFailBy other: UIGestureRecognizer) -> Bool {
        guard let tabBar, !recognizers.contains(other) else { return false }
        return other.view?.isDescendant(of: tabBar) == true
    }

    /// The tab bar controller's own bar, found from the window's controllers.
    private static func tabBar(in window: UIWindow) -> UITabBar? {
        func search(_ controller: UIViewController?) -> UITabBarController? {
            guard let controller else { return nil }
            if let tabs = controller as? UITabBarController { return tabs }
            for child in controller.children {
                if let found = search(child) { return found }
            }
            return nil
        }
        return search(window.rootViewController)?.tabBar
    }
}
