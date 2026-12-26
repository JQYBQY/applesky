import SwiftUI
import UIKit

/// Home as four side-by-side panes, the way Instagram moves between its feed and Reels.
///
/// It's Apple's own paging: the panes follow your finger as you drag and settle on whichever
/// one the swipe carries you to when you let go. There's no rubber-band at either end — the
/// side panes are the edges, and a fast flick into one used to land and bounce back.
/// The center picker and tab bar stay in place.
///
/// Drag right for Forum, right again for Saved Boards, or left from Home for Flow. Flow keeps its album and
/// author gestures; its close control and Home re-tap always return to the feed.
struct HomePager: View {
    @Environment(SessionStore.self) private var session
    @Environment(AppSettings.self) private var settings
    @Environment(Router.self) private var router
    @Environment(\.scenePhase) private var scenePhase
    @State private var interactions = InteractionStore.shared

    @State private var store: FeedStore?
    /// One-post mode reads Home's feed until you give it feeds of its own; then it gets this,
    /// with its own place in the feed and its own pagination.
    @State private var onePostStore: FeedStore?
    @State private var openedReels = false
    @State private var onePostRefresh: Task<Void, Never>?
    @State private var visible = VisibleCards()
    @State private var pane: HomePane? = .feed
    @State private var restoredPane = false
    @State private var feedPanel: FeedChannel?
    @State private var paging = false
    @State private var approachingReels = false
    @State private var forumFilter: ForumFilter = .all
    @State private var newBoard = false
    /// Which post one-post mode is on; re-synced to the feed each time you head there.
    @State private var immersiveId: String?
    /// One-post mode's comments are open: Home holds its swiping and hides the tab bar.
    @State private var onePostCommentsOpen = false

    private var current: HomePane { pane ?? router.homePane }

    // During an interactive pop the root is already visible. Ignore layout
    // callbacks from that transition, including a cancelled return.
    private var pagePosition: Binding<HomePane?> {
        Binding(get: { pane }, set: { target in
            guard router.homePath.isEmpty, let target else { return }
            pane = target
        })
    }
    private var zoomingMedia: Bool { current == .immersive && OnePostImages.shared.zoomedURI != nil }

    private var hideReelChrome: Bool {
        onePostCommentsOpen || (current == .immersive && OnePostImages.shared.fullscreenVideo)
    }

    /// Whichever feed one-post mode is reading right now.
    private var immersiveStore: FeedStore? {
        settings.onePostHasOwnFeeds ? onePostStore : store
    }

    // Prime the independent feed once, while Home is in the foreground.
    // A shared feed already has its posts and follows the visible Home card.
    private var canPrimeReels: Bool {
        guard !openedReels, current == .feed, router.tab == .home, router.homePath.isEmpty,
              scenePhase == .active, store?.isCurrentViewer == true, settings.onePostHasOwnFeeds,
              !settings.textOnly else { return false }
        return NetworkMonitor.shared.canPreloadImages
    }

    var body: some View {
        ScrollView(.horizontal) {
            // Not lazy: all four panes stay alive so each keeps its own scroll position when
            // you swipe away and back. Their *work* is gated instead — threads waits for a swipe
            // toward it, video only runs on the active pane.
            HStack(spacing: 0) {
                // Panes that aren't showing stay out of the accessibility tree — VoiceOver
                // shouldn't wander into a pane parked off screen.
                boardsPane
                    .containerRelativeFrame(.horizontal)
                    .accessibilityHidden(current != .boards)
                    .id(HomePane.boards)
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
            .background(NoEdgeBounce(inFlow: current == .immersive, covered: !router.homePath.isEmpty))
        }
        .scrollTargetBehavior(.paging)
        .onScrollGeometryChange(for: Bool.self) { geo in
            // Only the final pane is Reels. Start preparing as its edge enters.
            geo.containerSize.width > 0 &&
                geo.visibleRect.maxX > geo.contentSize.width - geo.containerSize.width + 2
        } action: { _, exposed in
            approachingReels = exposed && current == .feed
        }
        .overlay(alignment: .top) {
            if paging {
                HStack(spacing: 5) {
                    ForEach(HomePane.allCases, id: \.self) { page in
                        Capsule().fill(.primary.opacity(page == current ? 1 : 0.3))
                            .frame(width: page == current ? 14 : 5, height: 5)
                    }
                }
                .padding(7).background(.regularMaterial, in: Capsule()).padding(.top, 46)
                .allowsHitTesting(false).accessibilityHidden(true)
            }
        }
        // Four pages have no middle page. Put the first frame on Home, then restore by ID.
        .defaultScrollAnchor(UnitPoint(x: HomePane.feed.initialFraction, y: 0.5), for: .initialOffset)
        .scrollPosition(id: pagePosition, anchor: .center)
        .scrollIndicators(.hidden)
        // A push must freeze only the outer pager. Changing scrollDisabled
        // here propagates through every retained feed, album and comment list.
        .scrollDisabled(onePostCommentsOpen || zoomingMedia)
        // Flow still owns its leftward author gesture after the last image.
        .interactiveProfilePush(
            post: current == .immersive && onePostAtLastImage && !onePostCommentsOpen && !zoomingMedia ? onePost : nil)
        .overlay(alignment: .top) {
            HomePanePicker(pane: current, panel: $feedPanel, forumFilter: $forumFilter, newBoard: $newBoard)
                .opacity(hideReelChrome ? 0 : 1)
                .allowsHitTesting(!hideReelChrome)
                .accessibilityHidden(hideReelChrome)
        }
        .toolbar(.hidden, for: .navigationBar)
        // The comments panel runs to the bottom of the screen, where the tab bar would sit on it.
        .toolbar(hideReelChrome ? .hidden : .visible, for: .tabBar)
        .statusBarHidden(current == .immersive && OnePostImages.shared.fullscreenVideo)
        .ignoresSafeArea(edges: .horizontal)
        .onAppear {
            guard !restoredPane else { return }
            restoredPane = true
            pane = router.homePane
        }
        .onChange(of: canPrimeReels, initial: true) { _, ready in
            if ready, onePostStore == nil { reloadOnePostFeed() }
        }
        .onChange(of: DiscoveryLibrary.shared.changedPreset) { reloadOnePostFeed() }
        .onChange(of: DiscoveryLibrary.shared.revision) {
            if let store { Task { await store.refresh() } }
        }
        .onChange(of: settings.nsfw) { reloadOnePostFeed() }
        .onChange(of: settings.hideSeen) { reloadOnePostFeed() }
        .onChange(of: settings.mediaMode.postFilter) {
            reloadOnePostFeed()
        }
        .onChange(of: immersiveId) { _, id in
            if current == .immersive, let id { router.flowItem = id }
        }
        .onChange(of: pane) { _, new in
            if let new {
                router.homePane = new
                if feedPanel != new.feedChannel { feedPanel = nil }
            }
            if new == .immersive {
                openedReels = true
                approachingReels = false
            }
            if new == .immersive, onePostStore == nil, settings.onePostHasOwnFeeds, store != nil {
                reloadOnePostFeed()
            }
            if router.showingQuickSettings {
                withAnimation(.snappy(duration: 0.18)) {
                    router.showingQuickSettings = false
                }
            }
        }
        .onScrollPhaseChange { _, phase in
            paging = phase != .idle
            guard phase == .interacting else { return }
            feedPanel = nil
            // Everything the side panes need happens as the swipe *begins*, while they're
            // still off screen: Flow re-points at the card you were looking at, so
            // it's already on that post when it comes into view instead of scrolling there.
            syncOnePost()
            if router.showingQuickSettings {
                withAnimation(.snappy(duration: 0.18)) {
                    router.showingQuickSettings = false
                }
            }
        }
        .onChange(of: router.forumRequest, initial: true) {
            guard router.forumRequest != nil else { return }
            forumFilter = router.forumSelection
            move(to: .threads)
            router.forumRequest = nil
        }
        .onChange(of: router.homeReturnSignal) { move(to: .feed) }
        .onChange(of: router.homeRetapSignal) {
            router.pendingFeedItem = nil
            router.feedItem = nil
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
                onePostRefresh?.cancel()
                onePostStore = nil
                openedReels = current == .immersive
                immersiveId = nil
            }
            if current == .immersive, settings.onePostHasOwnFeeds, onePostStore == nil {
                reloadOnePostFeed()
            }
            if s.items.isEmpty && !s.isLoading && s.error == nil { await s.refresh() }
            guard !Task.isCancelled, s.isCurrentViewer else { return }
            if !settings.onePostHasOwnFeeds { restoreFlow(in: s) }
        }
    }

    private func panelBinding(_ channel: FeedChannel) -> Binding<Bool> {
        Binding(get: { feedPanel == channel }, set: { open in
            if open { feedPanel = channel }
            else if feedPanel == channel { feedPanel = nil }
        })
    }

    // MARK: Panes

    @ViewBuilder
    private var feedPane: some View {
        if let store, store.isCurrentViewer {
            FeedScreen(store: store, visible: visible, showingFeeds: panelBinding(.home), openPane: { move(to: $0) })
                .environment(\.feedPlaybackActive, current == .feed && router.tab == .home && router.homePath.isEmpty)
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
                              isPresented: current == .immersive && router.tab == .home && router.homePath.isEmpty,
                              primeFirstFrame: (canPrimeReels || (approachingReels && current == .feed &&
                                  router.tab == .home && router.homePath.isEmpty && scenePhase == .active &&
                                  !settings.textOnly)) && NetworkMonitor.shared.canPreloadVideo,
                              commentsOpen: $onePostCommentsOpen, showingFeeds: panelBinding(.onePost),
                              close: { move(to: .feed) },
                              onFeedChange: reloadOnePostFeed)
        } else {
            Color.black
        }
    }

    private var boardsPane: some View {
        BoardsScreen(actor: nil, embedded: true,
                     isActive: current == .boards && router.homePath.isEmpty && router.tab == .home, newBoard: $newBoard)
    }

    private var threadsPane: some View {
        SavedThreadsScreen(embedded: true, isActive: current == .threads && router.homePath.isEmpty, paneFilter: $forumFilter)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .threadPostSurface()
    }

    // MARK: Moving between panes

    /// Buttons and the Home tab move panes too; they glide there the same way a swipe settles,
    /// with no overshoot.
    private func move(to target: HomePane) {
        guard target != current else { return }
        if target != .immersive { onePostCommentsOpen = false }
        if target == .immersive { syncOnePost() }
        withAnimation(.easeOut(duration: 0.15)) { pane = target }
    }

    /// One-post mode's feeds changed: it gets its own store, or goes back to Home's.
    private func reloadOnePostFeed() {
        onePostRefresh?.cancel()
        guard settings.onePostHasOwnFeeds else {
            onePostStore = nil
            syncOnePost()
            return
        }
        guard current == .immersive || canPrimeReels else {
            onePostStore = nil
            return
        }
        let s = FeedStore(session: session, settings: settings, channel: .onePost)
        immersiveId = nil
        onePostStore = s
        onePostRefresh = Task {
            await s.refresh()
            guard !Task.isCancelled, onePostStore === s, s.isCurrentViewer else { return }
            let first = s.shownItems.first
            if canPrimeReels, let post = first?.post,
               MediaWindow.eligible(post, allowSensitive: settings.nsfw == .nsfw),
               let source = PostMedia.source(post.embed), source.isVideo, let poster = source.previewURL {
                // The lazy pager may not have mounted the video surface yet.
                ImageLoader.shared.prefetch(poster, targetWidth: 600)
            }
            immersiveId = first?.id
            restoreFlow(in: s)
        }
    }

    private func restoreFlow(in store: FeedStore) {
        guard let id = router.pendingFlowItem else { return }
        router.pendingFlowItem = nil
        if current == .immersive, store.positions.byID[id] != nil {
            immersiveId = id
        }
    }

    /// The same post that Flow currently displays.
    private var onePost: PostView? {
        guard let store = immersiveStore else { return nil }
        return (store.shownItem(id: immersiveId) ?? store.shownItems.first)?.post
    }

    /// True when the post one-post mode is showing has no more images to its right. Only then
    /// does a left swipe mean its author; before that it's the next image.
    private var onePostAtLastImage: Bool {
        guard let post = onePost else { return true }
        let count = PostMedia.source(post.embed)?.count ?? 1
        return count <= 1 || OnePostImages.shared.position(for: post.uri) >= count - 1
    }

    /// Puts one-post mode on the topmost card you can actually see in the feed. Only while
    /// you're on the feed — once you're in one-post mode, paging there is what moves it.
    private func syncOnePost() {
        // Only while one-post mode is reading the same feed; with feeds of its own it keeps
        // its own place.
        guard !settings.onePostHasOwnFeeds, current != .immersive, let store else { return }
        guard let id = store.firstVisible(in: visible.uris)?.id ?? store.shownItems.first?.id
        else { return }
        immersiveId = id
    }
}

/// Switches off the rubber-band at the ends of the scroll view it sits inside. SwiftUI has no
/// setting for it — `scrollBounceBehavior` only covers content that already fits — so this finds
/// the backing `UIScrollView` once it's in a window. Dragging past an end simply stops there.
struct NoEdgeBounce: UIViewRepresentable {
    var inFlow = false
    var covered = false
    var reservesBack = false
    func makeUIView(context: Context) -> Probe {
        let probe = Probe()
        probe.isUserInteractionEnabled = false
        return probe
    }

    func updateUIView(_ view: Probe, context: Context) {
        view.gate.enabled = inFlow
        view.gate.covered = covered
        view.gate.reservesBack = reservesBack
    }

    static func dismantleUIView(_ view: Probe, coordinator: ()) { view.gate.remove() }

    final class Probe: UIView {
        let gate = DirectionGate()
        override func didMoveToWindow() {
            super.didMoveToWindow()
            gate.remove()
            guard window != nil else { return }
            var ancestor = superview
            while let view = ancestor, !(view is UIScrollView) { ancestor = view.superview }
            if let scroll = ancestor as? UIScrollView {
                scroll.bounces = false
                scroll.delaysContentTouches = false
                gate.attach(to: scroll)
            }
        }
    }

    /// Only the outer horizontal pager waits for this decision. The vertical feed,
    /// scrubber and album gestures keep their own recognition rules.
    final class DirectionGate: NSObject, UIGestureRecognizerDelegate {
        weak var scroll: UIScrollView?
        weak var pan: UIPanGestureRecognizer?
        var enabled = false
        var covered = false
        var reservesBack = false
        private var reservedTouch = false

        func gestureRecognizer(_ gesture: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
            reservedTouch = reservesBack && SwipeToPopExemptions.shared.contains(touch.location(in: nil))
            return true
        }

        func attach(to scroll: UIScrollView) {
            self.scroll = scroll
            let pan = UIPanGestureRecognizer(target: self, action: #selector(observe))
            pan.delegate = self
            pan.cancelsTouchesInView = false
            pan.delaysTouchesBegan = false
            pan.delaysTouchesEnded = false
            pan.maximumNumberOfTouches = 1
            scroll.addGestureRecognizer(pan)
            self.pan = pan
        }

        func remove() {
            if let pan { pan.view?.removeGestureRecognizer(pan) }
            pan = nil
            scroll = nil
        }

        @objc private func observe() {}

        func gestureRecognizerShouldBegin(_ gesture: UIGestureRecognizer) -> Bool {
            // During a post return, win against the horizontal pager for
            // either direction without competing with the return gesture.
            if covered || reservedTouch { return true }
            guard let pan, let scroll else { return false }
            let v = pan.velocity(in: scroll)
            if reservesBack {
                // The pager owns motion between pages. At the leading edge
                // a drag back belongs to the interactive navigation pop.
                let rtl = scroll.effectiveUserInterfaceLayoutDirection == .rightToLeft
                let distance = rtl ? scroll.contentSize.width + scroll.adjustedContentInset.right - scroll.bounds.maxX
                                   : scroll.bounds.minX + scroll.adjustedContentInset.left
                return distance <= 1 && (rtl ? -v.x : v.x) > abs(v.y)
            }
            return enabled && FlowPaging.reservesVerticalSwipe(x: v.x, y: v.y)
        }

        func gestureRecognizer(_ gesture: UIGestureRecognizer,
                               shouldBeRequiredToFailBy other: UIGestureRecognizer) -> Bool {
            (enabled || covered || reservesBack) && other === scroll?.panGestureRecognizer
        }

        func gestureRecognizer(_ gesture: UIGestureRecognizer,
                               shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
            other !== scroll?.panGestureRecognizer
        }
    }
}

extension View {
    /// Fade the moving edge buttons before they cross behind the stationary picker.
    func homeSideControls(enabled: Bool = true) -> some View {
        visualEffect { content, geometry in
            let frame = geometry.frame(in: .scrollView(axis: .horizontal))
            let travel = abs(frame.minX) / max(1, frame.width)
            return content.opacity(enabled ? max(0, 1 - travel * 5) : 1)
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
