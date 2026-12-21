import SwiftUI

/// Browser controls and the dock share one layout, including on phones with a home indicator.
enum BrowserDock {
    static let gap: CGFloat = 4
    static let minimumActionHeight: CGFloat = 48

    /// Reply links start on the action row. The author and text can still be
    /// revealed by pulling up without opening the entire conversation.
    static func startsMinimized(_ post: PostView?) -> Bool {
        post?.record?.reply != nil
    }

    static let handleHeight: CGFloat = 20

    static func restingHeight(controls: CGFloat, actions: CGFloat, preview: CGFloat, minimized: Bool) -> CGFloat {
        controls + gap + handleHeight + actions + (minimized ? 0 : preview)
    }

    /// Only the visible slice changes size. The thread keeps a full viewport,
    /// and the action row stays anchored to the bottom throughout the pull.
    struct Travel {
        let actions: CGFloat
        let preview: CGFloat
        let full: CGFloat

        func height(pull: CGFloat, expanded: Bool, minimized: Bool) -> CGFloat {
            let start = expanded ? full : (minimized ? actions : preview)
            return min(full, max(actions, start - pull))
        }
    }

    static func takesThreadPull(offset: CGFloat, velocity: CGPoint) -> Bool {
        offset <= 1 && velocity.y > abs(velocity.x)
    }

    enum Landing: Equatable {
        case stay, preview, thread, minimize
    }

    /// Commit a deliberate drag even if the finger stops before release. A
    /// short, quick flick also counts. Never let a little recoil undo a long pull.
    static func landing(pull: CGFloat, velocity: CGFloat, expanded: Bool,
                        minimized: Bool, hasPost: Bool) -> Landing {
        let speed = pull < 0 ? -velocity : velocity
        let flick = abs(pull) >= 12 && speed >= 500
        guard abs(pull) >= 28 || flick else { return .stay }
        if expanded {
            guard pull > 0 else { return .stay }
            return minimized ? .minimize : .preview
        }
        if pull > 0 { return minimized ? .stay : .minimize }
        if hasPost && (!minimized || -pull >= 80 || flick) { return .thread }
        return .preview
    }
}

/// Both layers meet at the grabber when the drag settles. Use the same
/// author row so swapping the thread for the preview cannot resize the avatar.
struct BrowserPostHeader: View {
    let post: PostView
    let selectAuthor: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            FollowableAvatar(author: post.author, size: 32, openProfile: selectAuthor)
            VStack(alignment: .leading, spacing: 1) {
                AuthorNameView(author: post.author, font: .subheadline.weight(.semibold))
                Text("@\(post.author.handle)").font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
            .onTapGesture(perform: selectAuthor)
            .accessibilityAction { selectAuthor() }
            WatchButton(post: post)
        }
    }
}

struct BrowserPostPreview: View {
    let post: PostView
    let expand: () -> Void
    @Environment(\.verticalSizeClass) private var verticalSizeClass

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            BrowserPostHeader(post: post, selectAuthor: expand)
            if !post.text.isEmpty && verticalSizeClass != .compact {
                Text(post.text).font(.subheadline).lineLimit(2)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                    .onTapGesture(perform: expand)
            }
        }
        .padding(.horizontal, 12)
        .padding(.bottom, 4)
        .accessibilityAction(named: "Open comments", expand)
    }
}

/// Only the background extends beneath the home indicator. The grabber and buttons
/// remain in the safe area, leaving the same small gap above the dock at either height.
struct BrowserBottomBar<Controls: View, Content: View>: View {
    @ViewBuilder let controls: () -> Controls
    @ViewBuilder let content: () -> Content

    var body: some View {
        VStack(spacing: BrowserDock.gap) {
            controls()
            content()
                .frame(maxWidth: .infinity)
                .background {
                    UnevenRoundedRectangle(topLeadingRadius: 18, topTrailingRadius: 18)
                        .fill(.background)
                        .ignoresSafeArea(edges: [.horizontal, .bottom])
                        .shadow(color: .black.opacity(0.12), radius: 8, y: -2)
                }
        }
    }
}

/// Drop only the visual count if the button gets too narrow. The button still
/// exposes the full count to VoiceOver.
struct BrowserActionLabel: View {
    let system: String
    let count: String

    var body: some View {
        ViewThatFits(in: .horizontal) {
            if !count.isEmpty {
                HStack(spacing: 5) {
                    Image.actionIcon(system).rotationEffect(.degrees(system == "ellipsis" ? 90 : 0))
                    Text(count).font(.subheadline.weight(.medium).monospacedDigit())
                }
                .fixedSize()
            }
            Image.actionIcon(system).rotationEffect(.degrees(system == "ellipsis" ? 90 : 0))
        }
        .font(.system(size: 21, weight: .medium))
        .padding(.horizontal, 3)
        .frame(minWidth: 44, minHeight: BrowserDock.minimumActionHeight)
        .contentShape(Rectangle())
    }
}

/// Read the offset at gesture start without redrawing the drawer while scrolling.
@MainActor
final class BrowserThreadScroll {
    var offset: CGFloat = 0
}

/// Only one layer moves per gesture. Keep the origin fixed until the slide finishes,
/// even if the finger reverses or UIKit interrupts the gesture.
@MainActor @Observable
final class BrowserBackSwipe {
    enum Layer { case thread, browser }
    private(set) var layer: Layer?
    private(set) var offset: CGFloat = 0
    private(set) var settling = false

    func update(distance: CGFloat, velocity: CGFloat, state: UIGestureRecognizer.State,
                width: CGFloat, expanded: Bool, reduceMotion: Bool,
                finish: @escaping (Layer) -> Void) {
        guard !settling else { return }
        switch state {
        case .began, .changed:
            if layer == nil { layer = expanded ? .thread : .browser }
            offset = max(0, min(distance, width))
        case .ended, .cancelled, .failed:
            guard let origin = layer else { return }
            let commit = PostReturnMotion.commits(distance: distance, velocity: velocity, width: width, state: state)
            settling = true
            withAnimation(reduceMotion ? nil : .easeOut(duration: commit ? 0.2 : 0.16),
                          completionCriteria: .removed) {
                offset = commit ? width : 0
            } completion: {
                // No second (vertical) modal transition after the horizontal slide.
                var transaction = Transaction(animation: nil)
                transaction.disablesAnimations = true
                withTransaction(transaction) {
                    if commit { finish(origin) }
                    if commit && origin == .browser { return }
                    self.offset = 0
                    self.layer = nil
                    self.settling = false
                }
            }
        default: break
        }
    }
}

/// Keep drag updates local to the transform, away from WebKit and the thread's layout.
struct BrowserSlide: ViewModifier {
    let swipe: BrowserBackSwipe
    let layer: BrowserBackSwipe.Layer

    func body(content: Content) -> some View {
        content.offset(x: swipe.layer == layer ? swipe.offset : 0)
    }
}

/// Keep one recognizer on the drawer surface, outside the changing contents.
/// A pan cancels the original button touch even when it began over Save or More.
struct BrowserDrawerPan: UIGestureRecognizerRepresentable {
    enum Event {
        case moved(CGFloat)
        case released(CGFloat, CGFloat)
        case back(distance: CGFloat, velocity: CGFloat, state: UIGestureRecognizer.State)
    }

    let scroll: BrowserThreadScroll
    let expanded: Bool
    let handle: (Event) -> Void

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        let converter: CoordinateSpaceConverter
        let scroll: BrowserThreadScroll
        var expanded: Bool
        var horizontal = false
        var canGoBack = true
        var lastPull: CGFloat = 0

        init(converter: CoordinateSpaceConverter, scroll: BrowserThreadScroll, expanded: Bool) {
            self.converter = converter
            self.scroll = scroll
            self.expanded = expanded
        }

        func gestureRecognizer(_ gesture: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
            canGoBack = !expanded || PostReturnMotion.accepts(touch, in: gesture)
            return true
        }

        func gestureRecognizerShouldBegin(_ recognizer: UIGestureRecognizer) -> Bool {
            guard let pan = recognizer as? UIPanGestureRecognizer else { return false }
            let v = pan.velocity(in: nil)
            horizontal = abs(v.x) > abs(v.y)
            lastPull = 0
            if horizontal { return canGoBack && PostReturnMotion.follows(v) }
            guard expanded else { return true }
            let startY = converter.localLocation.y - pan.translation(in: nil).y
            return startY <= BrowserDock.handleHeight ||
                BrowserDock.takesThreadPull(offset: scroll.offset, velocity: v)
        }

        func gestureRecognizer(_ recognizer: UIGestureRecognizer,
                               shouldBeRequiredToFailBy other: UIGestureRecognizer) -> Bool {
            guard let view = other.view as? UIScrollView else { return false }
            return other === view.panGestureRecognizer
        }
    }

    func makeCoordinator(converter: CoordinateSpaceConverter) -> Coordinator {
        Coordinator(converter: converter, scroll: scroll, expanded: expanded)
    }

    func makeUIGestureRecognizer(context: Context) -> UIPanGestureRecognizer {
        let pan = UIPanGestureRecognizer()
        pan.maximumNumberOfTouches = 1
        pan.cancelsTouchesInView = true
        pan.delegate = context.coordinator
        return pan
    }

    func updateUIGestureRecognizer(_ pan: UIPanGestureRecognizer, context: Context) {
        context.coordinator.expanded = expanded
    }

    func handleUIGestureRecognizerAction(_ pan: UIPanGestureRecognizer, context: Context) {
        let translation = pan.translation(in: nil)
        let state = context.coordinator
        if state.horizontal {
            // Measure in the window so the moving drawer never subtracts its own offset.
            handle(.back(distance: translation.x, velocity: pan.velocity(in: nil).x, state: pan.state))
            return
        }
        switch pan.state {
        case .began, .changed:
            state.lastPull = translation.y
            handle(.moved(translation.y))
        case .ended:
            handle(.released(translation.y, pan.velocity(in: nil).y))
        case .cancelled:
            handle(.released(state.lastPull, 0))
        default: break
        }
    }
}
