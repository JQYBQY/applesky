import SwiftUI
import UIKit

/// The transition lives outside the stack. Both the post (including its
/// toolbar and composer) and the entering page move in the same coordinate
/// space. No second navigation stack or navigation delegate is installed.
@MainActor @Observable
final class ProfileSlide {
    private(set) var arrival: ProfileArrival?
    private(set) var progress: CGFloat = 0
    private(set) var departure: UIView?
    private(set) var remaining: CGFloat = 0
    private var finishDuration: Double = 0
    private var cancelling = false
    private var gestureID = 0
    // At most one recent arrival per stack. A completed round trip need not
    // refetch the same author on the very next swipe.
    @ObservationIgnored private var recent: ProfileArrival?

    func reusable(_ key: ProfileArrivalKey?, session: SessionStore, mode: MediaMode, safeOnly: Bool) -> ProfileArrival? {
        guard let recent, recent.reusable(for: key, session: session, mode: mode, safeOnly: safeOnly) else { return nil }
        return recent
    }
    private(set) var landed = false
    private(set) var barHeight: CGFloat = 44
    var width: CGFloat = 390

    func begin(_ post: PostView, session: SessionStore, mode: MediaMode, safeOnly: Bool, barHeight: CGFloat, prepared: ProfileArrival? = nil) {
        guard !landed else { return }
        if cancelling || departure != nil { reset() }
        guard arrival == nil else { return }
        let key = ProfileArrivalKey(postURI: post.uri, author: post.author.did, viewer: session.active?.did)
        let entry: ProfileArrival
        if let warm = reusable(key, session: session, mode: mode, safeOnly: safeOnly), warm.post.cid == post.cid {
            prepared?.cancel()
            entry = warm
        } else if let prepared, canReuseProfileArrival(prepared: prepared.key, current: key) {
            entry = prepared
        } else {
            prepared?.cancel()
            entry = ProfileArrival(post: post, viewer: session.active?.did)
        }
        gestureID &+= 1
        self.barHeight = barHeight > 0 ? barHeight : 44
        arrival = entry
        entry.start(using: session, mode: mode, safeOnly: safeOnly)
    }

    func track(_ fraction: CGFloat) {
        guard arrival != nil, !landed, !cancelling else { return }
        progress = fraction
    }

    func end(_ fraction: CGFloat, velocity: CGFloat, router: Router, reduceMotion: Bool,
             cancelled: Bool = false, snapshot: () -> UIView? = { nil }) {
        guard let entry = arrival, !landed, !cancelling else { return }
        let commit = !cancelled && ProfileSwipeMotion.commits(progress: fraction, velocity: velocity, width: width)
        guard commit else {
            if recent !== entry { entry.cancel() }
            let id = gestureID
            cancelling = true
            let seconds = ProfileSwipeMotion.finishDuration(remaining: fraction * width, velocity: velocity)
            withAnimation(reduceMotion ? nil : .easeOut(duration: seconds)) {
                progress = 0
            } completion: { [weak self] in
                guard let self, self.gestureID == id, self.cancelling, self.arrival === entry else { return }
                self.reset()
            }
            return
        }

        // Push on touch-up. Only the outgoing post is a still image during
        // the short finish, so the incoming screen can already handle input.
        let distance = (1 - fraction) * width
        let outgoing = !reduceMotion && distance > 1 ? snapshot() : nil
        finishDuration = ProfileSwipeMotion.finishDuration(remaining: distance, velocity: velocity)
        var transaction = Transaction(animation: nil)
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            recent = entry
            landed = true
            departure = outgoing
            remaining = outgoing == nil ? 0 : distance
            progress = outgoing == nil ? 1 : fraction
            router.push(.profile(actor: entry.author.did, arrival: entry))
        }
    }

    func isFinishing(_ entry: ProfileArrival) -> Bool { recent === entry && departure != nil }

    func appeared(_ entry: ProfileArrival) {
        guard landed, arrival === entry else { return }
        // A new route or an immediate back swipe may interrupt the finish.
        // Its completion only owns this particular outgoing snapshot.
        arrival = nil
        landed = false
        progress = 0
        guard let image = departure else { return }
        withAnimation(.easeOut(duration: finishDuration)) {
            remaining = 0
        } completion: { [weak self, weak image] in
            guard let self, let image, self.departure === image else { return }
            self.departure = nil
        }
    }

    func abort(clearRecent: Bool = false) {
        if !landed, recent !== arrival { arrival?.cancel() }
        if clearRecent { recent = nil }
        reset()
    }

    private func reset() {
        departure = nil
        remaining = 0
        arrival = nil
        progress = 0
        cancelling = false
        landed = false
    }
}

private struct DepartingPost: UIViewRepresentable {
    let snapshot: UIView
    func makeUIView(context: Context) -> UIView {
        snapshot.isUserInteractionEnabled = false
        snapshot.accessibilityElementsHidden = true
        return snapshot
    }
    func updateUIView(_ view: UIView, context: Context) {}
}

extension EnvironmentValues {
    @Entry var profileSlide: ProfileSlide? = nil
}

/// Only the offset changes as the finger moves. Profile data continues to
/// update through observation without rebuilding the page for each pan sample.
private struct SlidingProfile: View, Equatable {
    let entry: ProfileArrival
    let barHeight: CGFloat

    var body: some View {
        ProfileScreen(actor: entry.author.did, arrival: entry, previewBarHeight: barHeight)
    }
}

struct ProfileSlideLayer: ViewModifier {
    let path: [Destination]
    @State private var slide = ProfileSlide()
    @Environment(SessionStore.self) private var session
    @Environment(Router.self) private var router
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        content
            .environment(\.profileSlide, slide)
            .offset(x: slide.departure != nil ? slide.remaining :
                    (slide.landed || reduceMotion ? 0 : -slide.progress * slide.width))
            .background {
                if let snapshot = slide.departure {
                    DepartingPost(snapshot: snapshot)
                        .id(ObjectIdentifier(snapshot))
                        .ignoresSafeArea()
                        .offset(x: slide.remaining - slide.width)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                        .transition(.identity)
                }
            }
            .overlay {
                if let entry = slide.arrival {
                    SlidingProfile(entry: entry, barHeight: slide.barHeight)
                        .equatable()
                        .background {
                            Color.canvas.ignoresSafeArea()
                                .shadow(color: .black.opacity(0.13), radius: 6, x: -2)
                        }
                        .offset(x: reduceMotion ? 0 : (1 - slide.progress) * slide.width)
                        .opacity(reduceMotion ? slide.progress : 1)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                        .transition(.identity)
                }
            }
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width in
                if width > 0 { slide.width = width }
            }
            .onChange(of: session.generation) { slide.abort(clearRecent: true) }
            .onChange(of: path) { _, newPath in
                if case .profile(_, let pushed) = newPath.last, slide.departure != nil,
                   let pushed, slide.isFinishing(pushed) { return }
                guard let entry = slide.arrival else {
                    if slide.departure != nil { slide.abort() }
                    return
                }
                if slide.landed, case .profile(_, let pushed) = newPath.last, pushed === entry { return }
                slide.abort()
            }
            .onChange(of: router.tab) { slide.abort() }
            .onDisappear { slide.abort() }
    }
}

extension View {
    func interactiveProfilePush(post: PostView?, reservingLeadingEdge: Bool = false) -> some View {
        modifier(InteractiveProfilePushModifier(post: post, reservingLeadingEdge: reservingLeadingEdge))
    }
}

private struct InteractiveProfilePushModifier: ViewModifier {
    let post: PostView?
    let reservingLeadingEdge: Bool
    @Environment(Router.self) private var router
    @Environment(SessionStore.self) private var session
    @Environment(\.profileSlide) private var slide
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(AppSettings.self) private var settings

    @State private var prepared: ProfileArrival?

    private var preparationKey: ProfileArrivalKey? {
        guard let slide, slide.arrival == nil, let post else { return nil }
        return ProfileArrivalKey(postURI: post.uri, author: post.author.did, viewer: session.active?.did)
    }

    func body(content: Content) -> some View {
        content.background {
            if let slide {
                ProfilePushInstaller(enabled: post != nil && !slide.landed,
                                     reservingLeadingEdge: reservingLeadingEdge,
                                     width: slide.width,
                                     onBegan: { height in
                                         guard let post, !slide.landed else { return }
                                         let entry = prepared
                                         prepared = nil // ownership moves to the slide, even mid-request
                                         slide.begin(post, session: session, mode: settings.mediaMode, safeOnly: settings.nsfw == .sfw,
                                                     barHeight: height, prepared: entry)
                                     },
                                     onChanged: slide.track,
                                     onEnded: { p, v, host in
                                         slide.end(p, velocity: v, router: router, reduceMotion: reduceMotion) {
                                             host?.snapshotView(afterScreenUpdates: false)
                                         }
                                     },
                                     onCancel: {
                                         slide.end(slide.progress, velocity: 0, router: router,
                                                   reduceMotion: reduceMotion, cancelled: true)
                                     })
                    .frame(width: 0, height: 0)
            }
        }
        .task(id: preparationKey) {
            prepared?.cancel()
            prepared = nil
            guard let key = preparationKey, let post,
                  slide?.reusable(key, session: session, mode: settings.mediaMode,
                                  safeOnly: settings.nsfw == .sfw) == nil else { return }
            // Skip posts we only see in passing. The feed itself waits for the gesture.
            // Give the opening post, its thread and any video the first network slots.
            // A swipe during this delay starts the profile request immediately.
            do { try await Task.sleep(for: .milliseconds(reservingLeadingEdge ? 450 : 120)) }
            catch { return }
            guard !Task.isCancelled, preparationKey == key else { return }
            let entry = ProfileArrival(post: post, viewer: key.viewer)
            prepared = entry
            entry.prepareHeader(using: session)
            do {
                let details = try await entry.header()
                guard !Task.isCancelled, prepared === entry,
                      let banner = details.banner.flatMap(URL.init(string:)) else { return }
                _ = await ImageLoader.shared.image(for: banner, targetWidth: 500)
            } catch {
                // A failed speculative read must not poison the next swipe.
                if prepared === entry { prepared = nil }
            }
        }
        .onDisappear {
            prepared?.cancel()
            prepared = nil
        }
    }
}

private struct ProfilePushInstaller: UIViewRepresentable {
    let enabled: Bool
    let reservingLeadingEdge: Bool
    let width: CGFloat
    let onBegan: (CGFloat) -> Void
    let onChanged: (CGFloat) -> Void
    let onEnded: (CGFloat, CGFloat, UIView?) -> Void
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
    var onBegan: (CGFloat) -> Void
    var onChanged: (CGFloat) -> Void
    var onEnded: (CGFloat, CGFloat, UIView?) -> Void
    var onCancel: () -> Void

    private weak var pan: UIPanGestureRecognizer?
    /// Preview only appears once the finger has clearly gone left — stops a rightward
    /// back-swipe from briefly arming this gesture and glitching the pop.
    private var armed = false
    private let companions = NSHashTable<UIGestureRecognizer>.weakObjects()

    static let dominance: CGFloat = 1.8
    static let backEdge: CGFloat = 24
    private weak var controller: UIViewController?

    init(onBegan: @escaping (CGFloat) -> Void,
         onChanged: @escaping (CGFloat) -> Void,
         onEnded: @escaping (CGFloat, CGFloat, UIView?) -> Void,
         onCancel: @escaping () -> Void) {
        self.onBegan = onBegan
        self.onChanged = onChanged
        self.onEnded = onEnded
        self.onCancel = onCancel
    }

    func install(from probe: UIView) {
        // Prefer the pushed controller — never the window. A window-level pan ate every
        // swipe in the app and fought the navigation stack's own back gesture.
        guard pan == nil, probe.window != nil, let controller = probe.pushedController,
              let host = controller.view else { return }
        self.controller = controller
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
        if !reservingLeadingEdge, let nav = probe.pushedController?.navigationController,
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
        // The stack itself moves during the drag. Measure in the window so
        // the recognizer never subtracts the movement it just produced.
        let delta = gesture.translation(in: nil)
        let p = ProfileSwipeMotion.progress(translation: delta.x, width: width)
        switch gesture.state {
        case .began:
            // UIKit already crossed its pan threshold and checked direction.
            // Waiting for an additional 16 points used to lose the first flick.
            armed = true
            for other in companions.allObjects where other is UIPanGestureRecognizer {
                other.isEnabled = false
                other.isEnabled = true
            }
            companions.removeAllObjects()
            onBegan(controller?.navigationController?.navigationBar.bounds.height ?? 44)
            onChanged(p)
        case .changed:
            if armed { onChanged(p) }
        case .ended:
            if armed {
                armed = false
                companions.removeAllObjects()
                let velocity = gesture.velocity(in: nil).x
                guard let controller, let nav = controller.navigationController,
                      nav.topViewController === controller else { onCancel(); return }
                // Keep tracking during an earlier UIKit transition, but never
                // issue two navigation mutations in the same transition.
                if let transition = nav.transitionCoordinator,
                   transition.animate(alongsideTransition: nil, completion: { [weak self, weak controller, weak nav] context in
                       guard let self, !self.armed else { return }
                       guard !context.isCancelled, let controller, let nav,
                             nav.topViewController === controller else { self.onCancel(); return }
                       self.onEnded(p, velocity, nav.view)
                   }) { return }
                onEnded(p, velocity, nav.view)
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
        guard let controller, let nav = controller.navigationController,
              nav.topViewController === controller else { return false }
        // A second flick can start while the native pop is finishing. Only
        // the arriving controller can take it. Never compete with a live pop.
        if let transition = nav.transitionCoordinator,
           transition.isInteractive || transition.isCancelled ||
           transition.viewController(forKey: .to) !== controller { return false }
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
