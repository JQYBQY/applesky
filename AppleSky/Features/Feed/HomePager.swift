import SwiftUI
import UIKit

/// Home as three side-by-side panes, the way Instagram moves between its feed and Reels.
///
/// It's Apple's own paging: the panes follow your finger as you drag and settle on whichever
/// one the swipe carries you to when you let go. There's no rubber-band at either end — the
/// side panes are the edges, and a fast flick into one used to land and bounce back. Only the
/// tab bar stays put.
///
/// Saved threads sit on the left (swipe right to reach them), the masonry feed in the middle,
/// Flow on the right (swipe left) — one post at a time, full screen. Swiping left once more,
/// on a post in Flow, slides that post's author in under your finger — the same shortcut a
/// post screen has. The feed and Flow share one `FeedStore`, so the right pane is the same
/// feed you were just scrolling — same filters, same pagination.
struct HomePager: View {
    @Environment(SessionStore.self) private var session
    @Environment(AppSettings.self) private var settings
    @Environment(Router.self) private var router
    @State private var interactions = InteractionStore.shared

    @State private var store: FeedStore?
    /// One-post mode reads Home's feed until you give it feeds of its own; then it gets this,
    /// with its own place in the feed and its own pagination.
    @State private var onePostStore: FeedStore?
    @State private var visible = VisibleCards()
    @State private var pane: HomePane? = .feed
    @State private var restoredPane = false
    /// Which post one-post mode is on; re-synced to the feed each time you head there.
    @State private var immersiveId: String?
    /// Saved threads only hit the network once you actually move toward them.
    @State private var threadsReached = false
    /// One-post mode's comments are open: Home holds its swiping and hides the tab bar.
    @State private var onePostCommentsOpen = false

    private var current: HomePane { pane ?? .feed }

    /// Whichever feed one-post mode is reading right now.
    private var immersiveStore: FeedStore? {
        settings.onePostHasOwnFeeds ? (onePostStore ?? store) : store
    }

    var body: some View {
        ScrollView(.horizontal) {
            // Not lazy: all three panes stay alive so each keeps its own scroll position when
            // you swipe away and back. Their *work* is gated instead — threads waits for a swipe
            // toward it, video only runs on the active pane.
            HStack(spacing: 0) {
                // Panes that aren't showing stay out of the accessibility tree — VoiceOver
                // shouldn't wander into a pane parked off screen.
                threadsPane
                    .containerRelativeFrame(.horizontal)
                    .accessibilityHidden(current != .threads)
                    .id(HomePane.threads)
                feedPane
                    .containerRelativeFrame(.horizontal)
                    .accessibilityHidden(current != .feed)
                    .id(HomePane.feed)
                immersivePane
                    .containerRelativeFrame(.horizontal)
                    .accessibilityHidden(current != .immersive)
                    .id(HomePane.immersive)
            }
            .scrollTargetLayout()
            .background(NoEdgeBounce())
        }
        .scrollTargetBehavior(.paging)
        // Start in the middle. With all three panes laid out up front, the anchor is what
        // decides the first frame — `scrollPosition` alone lands on the leading pane.
        .defaultScrollAnchor(.center)
        .scrollPosition(id: $pane)
        .scrollIndicators(.hidden)
        .scrollDisabled(onePostCommentsOpen)
        // Past the last pane there's nowhere left for the scroll view to go, so a left swipe
        // on one-post mode is this gesture's alone: it opens the post's author.
        .interactiveProfilePush(
            post: current == .immersive && onePostAtLastImage && !onePostCommentsOpen ? onePost : nil)
        // Every pane brings its own header, so the stack's bar would only be in the way.
        .toolbar(.hidden, for: .navigationBar)
        // The comments panel runs to the bottom of the screen, where the tab bar would sit on it.
        .toolbar(onePostCommentsOpen ? .hidden : .visible, for: .tabBar)
        .ignoresSafeArea(edges: .horizontal)
        .onAppear {
            guard !restoredPane else { return }
            restoredPane = true
            pane = router.homePane
            threadsReached = pane == .threads
        }
        .onChange(of: immersiveId) { _, id in
            if current == .immersive, let id { router.flowItem = id }
        }
        .onChange(of: pane) { _, new in
            if let new { router.homePane = new }
            if new == .threads { threadsReached = true }
            if router.showingQuickSettings {
                withAnimation(.snappy(duration: 0.18)) {
                    router.showingQuickSettings = false
                }
            }
        }
        .onScrollPhaseChange { _, phase in
            guard phase == .interacting else { return }
            // Everything the side panes need happens as the swipe *begins*, while they're
            // still off screen: Flow re-points at the card you were looking at, so
            // it's already on that post when it comes into view instead of scrolling there.
            syncOnePost()
            threadsReached = true
            if router.showingQuickSettings {
                withAnimation(.snappy(duration: 0.18)) {
                    router.showingQuickSettings = false
                }
            }
        }
        // Tapping Home again: out of any pushed screen, back to the feed pane. The feed
        // itself scrolls to the top.
        .onChange(of: router.homeRetapSignal) {
            router.homePath.removeAll()
            router.pendingFeedItem = nil
            router.feedItem = nil
            move(to: .feed)
        }
        // RootView scopes this pager to the active account. Rotating its access
        // token should not cancel a refresh already using the renewed session.
        .task(id: session.active?.did) {
            guard !Task.isCancelled else { return }
            // Bind the saved mix before launching either pane. The app's
            // onChange observer can run after this task during sign-in.
            settings.accountDid = session.active?.did
            let s: FeedStore
            if let store, store.isCurrentViewer {
                s = store
            } else {
                s = FeedStore(session: session, settings: settings)
                store = s
                onePostStore = nil
                immersiveId = nil
            }
            if s.items.isEmpty && !s.isLoading { await s.refresh() }
            guard !Task.isCancelled, s.isCurrentViewer else { return }
            if settings.onePostHasOwnFeeds, onePostStore == nil { reloadOnePostFeed() }
            else if !settings.onePostHasOwnFeeds { restoreFlow(in: s) }
        }
    }

    // MARK: Panes

    @ViewBuilder
    private var feedPane: some View {
        if let store, store.isCurrentViewer {
            FeedScreen(store: store, visible: visible)
        } else {
            ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    @ViewBuilder
    private var immersivePane: some View {
        if let immersiveStore, immersiveStore.isCurrentViewer {
            // Only active while it's the pane showing *and* nothing is pushed over it — a
            // profile opened from a post shouldn't have the video playing underneath.
            ImmersiveFeedPane(store: immersiveStore, currentId: $immersiveId,
                              isActive: current == .immersive && router.homePath.isEmpty,
                              commentsOpen: $onePostCommentsOpen,
                              close: { move(to: .feed) },
                              onFeedChange: reloadOnePostFeed)
        } else {
            Color.black
        }
    }

    private var threadsPane: some View {
        SavedThreadsScreen(embedded: true, isActive: threadsReached)
    }

    // MARK: Moving between panes

    /// Buttons and the Home tab move panes too; they glide there the same way a swipe settles,
    /// with no overshoot.
    private func move(to target: HomePane) {
        guard target != current else { return }
        if target != .immersive { onePostCommentsOpen = false }
        if target == .immersive { syncOnePost() }
        if target == .threads { threadsReached = true }
        withAnimation(.smooth(duration: 0.3)) { pane = target }
    }

    /// One-post mode's feeds changed: it gets its own store, or goes back to Home's.
    private func reloadOnePostFeed() {
        guard settings.onePostHasOwnFeeds else {
            onePostStore = nil
            syncOnePost()
            return
        }
        let s = FeedStore(session: session, settings: settings, channel: .onePost)
        onePostStore = s
        Task {
            await s.refresh()
            guard onePostStore === s, s.isCurrentViewer else { return }
            // The post you were on belongs to the feed you just left.
            immersiveId = s.shownItems.first?.id
            restoreFlow(in: s)
        }
    }

    private func restoreFlow(in store: FeedStore) {
        guard let id = router.pendingFlowItem else { return }
        router.pendingFlowItem = nil
        if current == .immersive, store.shownItems.contains(where: { $0.id == id }) {
            immersiveId = id
        }
    }

    /// The same post that Flow currently displays.
    private var onePost: PostView? {
        guard let store = immersiveStore else { return nil }
        let items = store.shownItems
        return (items.first { $0.id == immersiveId } ?? items.first)?.post
    }

    /// True when the post one-post mode is showing has no more images to its right. Only then
    /// does a left swipe mean its author; before that it's the next image.
    private var onePostAtLastImage: Bool {
        guard let post = onePost else { return true }
        let count = PostMedia.from(post)?.items.count ?? 1
        return count <= 1 || OnePostImages.shared.position(for: post.uri) >= count - 1
    }

    /// Puts one-post mode on the topmost card you can actually see in the feed. Only while
    /// you're on the feed — once you're in one-post mode, paging there is what moves it.
    private func syncOnePost() {
        // Only while one-post mode is reading the same feed; with feeds of its own it keeps
        // its own place.
        guard !settings.onePostHasOwnFeeds, current != .immersive, let store else { return }
        let items = store.shownItems
        guard let id = items.first(where: { visible.uris.contains($0.post.uri) })?.id ?? items.first?.id
        else { return }
        immersiveId = id
    }
}

/// Switches off the rubber-band at the ends of the scroll view it sits inside. SwiftUI has no
/// setting for it — `scrollBounceBehavior` only covers content that already fits — so this finds
/// the backing `UIScrollView` once it's in a window. Dragging past an end simply stops there.
private struct NoEdgeBounce: UIViewRepresentable {
    func makeUIView(context: Context) -> Probe {
        let probe = Probe()
        probe.isUserInteractionEnabled = false
        return probe
    }

    func updateUIView(_ view: Probe, context: Context) {}

    final class Probe: UIView {
        override func didMoveToWindow() {
            super.didMoveToWindow()
            guard window != nil else { return }
            var ancestor = superview
            while let view = ancestor, !(view is UIScrollView) { ancestor = view.superview }
            (ancestor as? UIScrollView)?.bounces = false
        }
    }
}

/// A pane's controls at the top of its content. Deliberately *not* a bar: like the tab bar
/// at the bottom, these are free-floating glass pieces with the content sliding underneath.
struct PaneHeader<Content: View>: View {
    @ViewBuilder let content: Content

    var body: some View {
        content
            .padding(.horizontal, 14)
            .padding(.bottom, 6)
    }
}
