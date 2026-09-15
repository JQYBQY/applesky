import SwiftUI

/// Double tap to like, Instagram-style: it only ever *adds* a like (double tapping a post
/// you already liked keeps it liked), and pops a heart where you tapped.
///
/// It runs at high priority so it beats the tap that opens the post underneath; a single
/// tap still falls through to that once the double tap fails to materialise.
private struct DoubleTapLike: ViewModifier {
    let post: PostView?
    let heartSize: CGFloat
    /// Off over a video: a pending double tap holds back the first tap, and playback
    /// controls have to answer the instant you touch them.
    let enabled: Bool

    @Environment(SessionStore.self) private var session
    @Environment(Router.self) private var router
    @State private var interactions = InteractionStore.shared
    @State private var beats = 0
    /// Where the last double tap landed, so the heart pops under the finger.
    @State private var tapLocation: CGPoint = .zero

    func body(content: Content) -> some View {
        content
            .overlay { LikeBurst(trigger: beats, size: heartSize, location: tapLocation) }
            .highPriorityGesture(
                SpatialTapGesture(count: 2).onEnded { tap in
                    guard let post else { return }
                    guard session.isLoggedIn else { router.showingLogin = true; return }
                    tapLocation = tap.location
                    beats += 1
                    guard interactions.likeUri(for: post) == nil else { return }
                    Task { await interactions.toggleLike(post: post, session: session) }
                },
                including: enabled ? .all : .subviews
            )
            .accessibilityAction(named: "Like") {
                guard let post, session.isLoggedIn else {
                    if post != nil { router.showingLogin = true }
                    return
                }
                Task { await interactions.toggleLike(post: post, session: session) }
            }
    }
}

extension View {
    /// Adds double-tap-to-like to a post's card, page, or row. A nil post (a video whose
    /// owning post isn't known) disables the gesture entirely.
    func doubleTapToLike(_ post: PostView?, heartSize: CGFloat = 76,
                         enabled: Bool = true) -> some View {
        modifier(DoubleTapLike(post: post, heartSize: heartSize, enabled: enabled))
    }
}

/// The heart that swells and fades on a double tap, centred on the tap.
private struct LikeBurst: View {
    let trigger: Int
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
            .allowsHitTesting(false)
            .accessibilityHidden(true)
            .onChange(of: trigger) {
                withAnimation(.spring(response: 0.22, dampingFraction: 0.5)) { showing = true }
                Task {
                    try? await Task.sleep(for: .milliseconds(420))
                    withAnimation(.easeOut(duration: 0.25)) { showing = false }
                }
            }
    }
}
