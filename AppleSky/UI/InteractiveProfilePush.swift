import SwiftUI
import UIKit

extension View {
    /// Swipe left and the author's profile follows your finger in, the same way a right
    /// swipe already slides the screen underneath back. `actor` nil means the gesture
    /// never begins — there's nowhere to go.
    ///
    /// On a pushed screen, `reservingLeadingEdge` leaves the system's back swipe its strip.
    func interactiveProfilePush(actor: String?, reservingLeadingEdge: Bool = false) -> some View {
        modifier(InteractiveProfilePushModifier(actor: actor, reservingLeadingEdge: reservingLeadingEdge))
    }
}

private struct InteractiveProfilePushModifier: ViewModifier {
    let actor: String?
    let reservingLeadingEdge: Bool

    @Environment(Router.self) private var router

    @State private var progress: CGFloat = 0
    @State private var dragging = false
    @State private var width: CGFloat = 390

    func body(content: Content) -> some View {
        content
            // The screen under the finger slides left; a lightweight stand-in for the
            // profile slides in from the right. A live ProfileScreen here used to crash —
            // nested NavigationStack + network mid-gesture.
            .offset(x: dragging ? -progress * width : 0)
            .overlay(alignment: .leading) {
                if dragging {
                    ProfilePushPreview()
                        .offset(x: (1 - progress) * width)
                        .allowsHitTesting(false)
                }
            }
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
            .background(
                ProfilePushInstaller(enabled: actor != nil,
                                     reservingLeadingEdge: reservingLeadingEdge,
                                     width: width,
                                     onBegan: { dragging = true; progress = 0 },
                                     onChanged: { progress = $0 },
                                     onEnded: { p, velocity in finish(progress: p, velocity: velocity) },
                                     onCancel: cancel)
                    .frame(width: 0, height: 0)
            )
    }

    private func finish(progress p: CGFloat, velocity: CGFloat) {
        guard let actor else { cancel(); return }
        let commit = p > 0.35 || velocity < -480
        if commit {
            // Push first, then drop the preview in the same frame — animating the preview
            // to full and *then* pushing left a double-flash and a stuck hit-test window.
            var t = Transaction()
            t.disablesAnimations = true
            withTransaction(t) {
                router.push(.profile(actor: actor))
                dragging = false
                progress = 0
            }
        } else {
            cancel()
        }
    }

    private func cancel() {
        withAnimation(.easeOut(duration: 0.2)) { progress = 0 }
        // Hit testing must return immediately — holding `dragging` after a cancelled left
        // swipe was what made the post feel stuck when you then tried to swipe back.
        dragging = false
    }
}

/// Cheap stand-in so the drag isn't a blank panel. Never a real ProfileScreen.
private struct ProfilePushPreview: View {
    var body: some View {
        ZStack {
            Color.canvas
            VStack(spacing: 12) {
                Circle()
                    .fill(.quaternary)
                    .frame(width: 72, height: 72)
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(.quaternary)
                    .frame(width: 140, height: 14)
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(.quaternary.opacity(0.7))
                    .frame(width: 100, height: 12)
                Spacer(minLength: 0)
            }
            .padding(.top, 120)
        }
        .ignoresSafeArea()
    }
}

private struct ProfilePushInstaller: UIViewRepresentable {
    let enabled: Bool
    let reservingLeadingEdge: Bool
    let width: CGFloat
    let onBegan: () -> Void
    let onChanged: (CGFloat) -> Void
    let onEnded: (CGFloat, CGFloat) -> Void
    let onCancel: () -> Void

    func makeUIView(context: Context) -> UIView {
        let probe = Probe()
        probe.isUserInteractionEnabled = false
        probe.onAttach = { [coordinator = context.coordinator] view in coordinator.install(from: view) }
        return probe
    }

    func updateUIView(_ view: UIView, context: Context) {
        context.coordinator.enabled = enabled
        context.coordinator.reservingLeadingEdge = reservingLeadingEdge
        context.coordinator.width = width
        context.coordinator.onBegan = onBegan
        context.coordinator.onChanged = onChanged
        context.coordinator.onEnded = onEnded
        context.coordinator.onCancel = onCancel
        context.coordinator.install(from: view)
    }

    func makeCoordinator() -> ProfilePushCoordinator {
        ProfilePushCoordinator(onBegan: onBegan, onChanged: onChanged, onEnded: onEnded, onCancel: onCancel)
    }

    static func dismantleUIView(_ view: UIView, coordinator: ProfilePushCoordinator) {
        coordinator.remove()
    }

    final class Probe: UIView {
        var onAttach: ((UIView) -> Void)?
        override func didMoveToWindow() {
            super.didMoveToWindow()
            if window != nil { onAttach?(self) }
        }
    }
}

@MainActor
final class ProfilePushCoordinator: NSObject, UIGestureRecognizerDelegate {
    var enabled = true
    var reservingLeadingEdge = false
    var width: CGFloat = 390
    var onBegan: () -> Void
    var onChanged: (CGFloat) -> Void
    var onEnded: (CGFloat, CGFloat) -> Void
    var onCancel: () -> Void

    private weak var pan: UIPanGestureRecognizer?
    /// Preview only appears once the finger has clearly gone left — stops a rightward
    /// back-swipe from briefly arming this gesture and glitching the pop.
    private var armed = false
    private let companions = NSHashTable<UIGestureRecognizer>.weakObjects()

    static let dominance: CGFloat = 1.8
    static let backEdge: CGFloat = 24
    /// Sideways travel before the overlay appears.
    static let armDistance: CGFloat = 16

    init(onBegan: @escaping () -> Void,
         onChanged: @escaping (CGFloat) -> Void,
         onEnded: @escaping (CGFloat, CGFloat) -> Void,
         onCancel: @escaping () -> Void) {
        self.onBegan = onBegan
        self.onChanged = onChanged
        self.onEnded = onEnded
        self.onCancel = onCancel
    }

    func install(from probe: UIView) {
        // Prefer the pushed controller — never the window. A window-level pan ate every
        // swipe in the app and fought the navigation stack's own back gesture.
        guard pan == nil, probe.window != nil, let host = probe.pushedController?.view else { return }
        let recognizer = UIPanGestureRecognizer(target: self, action: #selector(handlePan))
        recognizer.delegate = self
        recognizer.maximumNumberOfTouches = 1
        recognizer.allowedScrollTypesMask = .continuous
        recognizer.cancelsTouchesInView = false
        recognizer.delaysTouchesBegan = false
        recognizer.delaysTouchesEnded = false
        // Only yield to the interactive pop when there is somewhere to pop to. Requiring a
        // *disabled* pop to fail first (root of the stack) can leave this gesture stuck and
        // never beginning — which is Home's one-post → author swipe.
        if let nav = probe.pushedController?.navigationController,
           nav.viewControllers.count > 1,
           let pop = nav.interactivePopGestureRecognizer {
            recognizer.require(toFail: pop)
        }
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
        let span = max(width, view.bounds.width)
        let p = min(1, max(0, -translation.x / span))

        switch gesture.state {
        case .began:
            armed = false
        case .changed:
            // Don't arm on a rightward or mostly-vertical drag.
            if !armed {
                guard translation.x < -Self.armDistance,
                      abs(translation.x) > abs(translation.y) * Self.dominance else { return }
                armed = true
                for other in companions.allObjects {
                    other.isEnabled = false
                    other.isEnabled = true
                }
                companions.removeAllObjects()
                onBegan()
            }
            guard armed else { return }
            onChanged(p)
        case .ended:
            if armed {
                armed = false
                companions.removeAllObjects()
                onEnded(p, gesture.velocity(in: view).x)
            }
        case .cancelled, .failed:
            if armed {
                armed = false
                companions.removeAllObjects()
                onCancel()
            }
        default:
            break
        }
    }

    func gestureRecognizerShouldBegin(_ gesture: UIGestureRecognizer) -> Bool {
        companions.removeAllObjects()
        guard enabled, let pan = gesture as? UIPanGestureRecognizer, let view = pan.view else { return false }
        let velocity = pan.velocity(in: view)
        return velocity.x < -40 && abs(velocity.x) > abs(velocity.y) * Self.dominance
    }

    func gestureRecognizer(_ gesture: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        guard enabled, let view = gesture.view else { return false }
        if reservingLeadingEdge, touch.location(in: view).x <= Self.backEdge { return false }
        return !SwipeToPopExemptions.shared.contains(touch.location(in: nil))
    }

    func gestureRecognizer(_ gesture: UIGestureRecognizer,
                           shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
        guard other.view is UIScrollView else { return false }
        companions.add(other)
        return true
    }
}
