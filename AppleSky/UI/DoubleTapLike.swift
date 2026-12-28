import SwiftUI

/// Double tap to like, Instagram-style: it only ever *adds* a like (double tapping a post
/// you already liked keeps it liked), and pops a heart where you tapped.
///
/// Feed cards resolve both actions in a single recognizer. Other surfaces
/// keep their existing tap behavior underneath the higher-priority Like.
private struct DoubleTapLike: ViewModifier {
    let post: PostView?
    let heartSize: CGFloat
    /// Off over a video: a pending double tap holds back the first tap, and playback
    /// controls have to answer the instant you touch them.
    let enabled: Bool
    var openingURI: String? = nil
    var open: (() -> Void)? = nil

    @Environment(SessionStore.self) private var session
    @Environment(Router.self) private var router
    @State private var interactions = InteractionStore.shared
    @State private var beats = 0
    /// Where the last double tap landed, so the heart pops under the finger.
    @State private var tapLocation: CGPoint = .zero

    func body(content: Content) -> some View {
        Group {
            if let open, let post {
                content.modifier(FeedPostTap(post: post, enabled: enabled, openingURI: openingURI ?? post.uri, open: open, like: like))
            } else {
                content.highPriorityGesture(
                    SpatialTapGesture(count: 2).onEnded { like($0.location) },
                    including: enabled ? .all : .subviews)
            }
        }
            .overlay {
                if beats > 0 {
                    LikeBurst(trigger: $beats, size: heartSize, location: tapLocation)
                        .onDisappear { beats = 0 }
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }
            .accessibilityAction(named: "Like") { addLike() }
    }

    private func like(_ location: CGPoint) {
        guard let post else { return }
        if let value = UserDefaults.standard.string(forKey: "postDoubleTap"),
           let action = PostGestureAction(rawValue: value), action != .like {
            action.run(post, router: router, session: session)
            return
        }
        guard session.isLoggedIn else { router.showingLogin = true; return }
        tapLocation = location
        beats += 1
        addLike()
    }

    private func addLike() {
        guard let post else { return }
        guard session.isLoggedIn else { router.showingLogin = true; return }
        let generation = session.generation
        Task {
            guard session.generation == generation else { return }
            await interactions.toggleLike(post: post, session: session, addOnly: true)
        }
    }
}

/// Start the request at the first lift. No system double-tap
/// recognizer in front of the open handler, and no navigation on a Like.
@MainActor
final class FeedTapDecision {
    private var pending: Task<Void, Never>?
    private var firstPoint = CGPoint.zero

    func tap(at point: CGPoint, wait: Duration = .milliseconds(185), open: @escaping @MainActor () -> Void,
             like: () -> Void, anticipate: () -> Void) {
        if pending != nil {
            cancel()
            // Two independent taps far apart on a tall card are not a Like.
            if hypot(point.x - firstPoint.x, point.y - firstPoint.y) <= 44 { like() }
            else { open() }
            return
        }
        let deadline = ContinuousClock.now + wait
        firstPoint = point
        anticipate()
        pending = Task { [weak self] in
            do { try await Task.sleep(until: deadline, clock: .continuous) } catch { return }
            guard let self, !Task.isCancelled else { return }
            pending = nil
            open()
        }
    }

    func cancel() {
        pending?.cancel()
        pending = nil
    }
}

private struct FeedPostTap: ViewModifier {
    let post: PostView
    let enabled: Bool
    let openingURI: String
    let open: () -> Void
    let like: (CGPoint) -> Void
    @State private var decision = FeedTapDecision()
    @Environment(SessionStore.self) private var session
    @Environment(\.scenePhase) private var phase

    func body(content: Content) -> some View {
        content
            .onTapGesture { point in
                guard enabled, !UIAccessibility.isVoiceOverRunning else { open(); return }
                decision.tap(at: point, open: { open() }, like: { like(point) }, anticipate: {
                    PostSeed.shared.anticipate(openingURI)
                })
            }
            .onDisappear { decision.cancel() }
            .onChange(of: post.uri) { decision.cancel() }
            .onChange(of: openingURI) { decision.cancel() }
            .onChange(of: session.generation) { decision.cancel() }
            .onChange(of: phase) { if phase != .active { decision.cancel() } }
            .accessibilityAddTraits(.isButton)
            .accessibilityAction { open() }
    }
}

extension View {
    @ViewBuilder
    func feedPreviewTap(_ post: PostView, isVideo: Bool, blurred: Bool, open: @escaping () -> Void) -> some View {
        if isVideo {
            feedPostTap(post, enabled: !blurred, open: open)
        } else {
            onTapGesture(perform: open).doubleTapToLike(post, enabled: !blurred)
        }
    }

    func feedPostTap(_ post: PostView, enabled: Bool, openingURI: String? = nil,
                     open: @escaping () -> Void) -> some View {
        modifier(DoubleTapLike(post: post, heartSize: 76, enabled: enabled, openingURI: openingURI, open: open))
    }

    /// Adds double-tap-to-like to a post's card, page, or row. A nil post (a video whose
    /// owning post isn't known) disables the gesture entirely.
    func doubleTapToLike(_ post: PostView?, heartSize: CGFloat = 76,
                         enabled: Bool = true) -> some View {
        modifier(DoubleTapLike(post: post, heartSize: heartSize, enabled: enabled))
    }
}

/// The heart that swells and fades on a double tap, centred on the tap.
private struct LikeBurst: View {
    @Binding var trigger: Int
    let size: CGFloat
    let location: CGPoint

    @State private var showing = false

    var body: some View {
        Image(systemName: "heart.fill")
            .font(.system(size: size))
            .foregroundStyle(.white)
            .shadow(color: .black.opacity(0.35), radius: 8)
            .scaleEffect(showing ? 1 : 0.5)
            .opacity(showing ? 0.95 : 0)
            .position(location)
            .task(id: trigger) {
                withAnimation(.spring(response: 0.22, dampingFraction: 0.5)) { showing = true }
                do { try await Task.sleep(for: .milliseconds(420)) } catch { return }
                withAnimation(.easeOut(duration: 0.25)) { showing = false }
                do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
                trigger = 0
            }
    }
}
