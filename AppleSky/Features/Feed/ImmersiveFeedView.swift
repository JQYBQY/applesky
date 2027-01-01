import UIKit
import SwiftUI

/// Use the scroll view's projected travel, which includes flick velocity. A short
/// intentional swipe should move one post without needing to drag half the screen.
struct FlowPaging: ScrollTargetBehavior {
    static func reservesVerticalSwipe(x: CGFloat, y: CGFloat) -> Bool {
        abs(y) > 0 && abs(x) < abs(y) * 1.5
    }

    func properties(context: PropertiesContext) -> Properties {
        PagingScrollTargetBehavior().properties(context: context)
    }

    func updateTarget(_ target: inout ScrollTarget, context: TargetContext) {
        let start = context.originalTarget.rect.minY
        let proposed = target.rect.minY
        let height = context.containerSize.height
        PagingScrollTargetBehavior().updateTarget(&target, context: context)
        if let y = Self.destination(start: start, proposed: proposed, height: height,
                                    contentHeight: context.contentSize.height) {
            target.rect.origin.y = y
        }
    }

    static func destination(start: CGFloat, proposed: CGFloat, height: CGFloat,
                            contentHeight: CGFloat) -> CGFloat? {
        guard height > 0, contentHeight > height else { return nil }
        let travel = proposed - start
        guard abs(travel) >= min(72, height * 0.12) else { return nil }
        let page = (start / height).rounded()
        let next = page + (travel > 0 ? 1 : -1)
        return min(max(0, next * height), contentHeight - height)
    }

    static func nextID(after source: String, in items: [FeedViewPost], positions: FeedPositions) -> String? {
        guard let index = positions.byID[source], items.indices.contains(index),
              items[index].id == source, items.indices.contains(index + 1) else { return nil }
        return items[index + 1].id
    }
}

/// The center ID can cross the halfway mark several times during a single
/// drag. Switch playback during the snap, but publish navigation only on idle.
// The scroll binding reads the candidate. Views that only care whether a
// swipe is in progress shouldn't update each time it crosses a page boundary.
@Observable final class ReelSwipe {
    private(set) var moving = false
    private(set) var candidate: String?

    private var settling = false
    var playbackID: String? { settling ? candidate : nil }

    func begin() { moving = true }
    func settle() { settling = moving }

    func track(_ id: String?) {
        if moving, let id, candidate != id { candidate = id }
    }

    func finish() -> String? {
        let result = candidate
        candidate = nil
        settling = false
        moving = false
        return result
    }
}

private struct ReelPreparation: Equatable {
    let scope: UUID?
    let moving: Bool
    let url: URL?
}

/// Flow pages vertically through full-screen posts. Swipe left from Home to enter.
/// The pager runs edge to edge under the notch. Only the back button and the post menu are
/// fixed to the screen corners; the caption, author row and action pills belong to each
/// page, so they travel with the post as you swipe up and down.
struct ImmersiveFeedPane: View {
    let store: FeedStore
    /// The post on screen. The pager re-points this at whatever you were looking at in
    /// the feed each time you swipe over.
    @Binding var currentId: String?
    let isPresented: Bool
    private var isActive: Bool { isPresented && scenePhase == .active }
    let primeFirstFrame: Bool
    /// True while the comments are open, so Home can hold its swiping and hide the tab bar —
    /// and set back to false by Home to close them when it moves away.
    @Binding var commentsOpen: Bool
    @Binding var showingFeeds: Bool
    /// Swipe back to the feed pane.
    let close: () -> Void
    /// Flow's own feeds changed: the pager decides which store it reads from now.
    var onFeedChange: () -> Void = {}

    @Environment(SessionStore.self) private var session
    @Environment(AppSettings.self) private var settings
    @Environment(Router.self) private var router
    @State private var interactions = InteractionStore.shared
    @Environment(\.scenePhase) private var scenePhase
    @State private var swipe = ReelSwipe()
    private var pagerMoving: Bool { swipe.moving }
    @State private var backward = false
    var preload = MediaPreloader()
    @State private var pendingAdvance: String?
    @State private var commentsFor: PostView?
    @State private var sheetPosition = ReelSheetPosition()
    @State private var lightbox: LightboxSelection?
    @State private var saveToast: String?
    @State private var scrollNotice: String?

    private var items: [FeedViewPost] { store.shownItems }

    private var current: PostView? {
        store.shownItem(id: currentId)?.post ?? items.first?.post
    }

    @AppStorage("relatedVideo") private var related = false
    private func relatedIndex(_ index: Int) -> Int? {
        guard related && settings.videoAutoscroll && !settings.textOnly else { return nil }
        return ReelPreload.related(after: index, in: items, allowSensitive: settings.nsfw == .nsfw)
    }

    private var upcomingVideo: URL? {
        guard isActive, scenePhase == .active, !settings.textOnly, commentsFor == nil, !showingFeeds,
              NetworkMonitor.shared.canPreloadVideo,
              let id = currentId ?? items.first?.id, let index = store.positions.byID[id] else { return nil }
        if let next = relatedIndex(index) { return PostMedia.source(items[next].post.embed)?.playlistURL }
        return ReelPreload.playlist(after: index, in: items, allowSensitive: settings.nsfw == .nsfw,
                                    backward: backward && !settings.videoAutoscroll)
    }

    var body: some View {
        // No speculative stream can start while the pager is moving.
        let next = pagerMoving ? nil : upcomingVideo
        let reelScope = isActive && !settings.textOnly ? store.packingScope : nil
        GeometryReader { geo in
            let screenHeight = geo.size.height + geo.safeAreaInsets.top + geo.safeAreaInsets.bottom
            // With the comments open, the post keeps the top of the screen at this height.
            let compactMediaHeight = screenHeight * 0.36
            // Native sheet detent: leaves the shrunken post visible above, Apple handles
            // scroll-vs-dismiss so a top pull isn't fighting a custom drag.
            let commentsHeight = max(320, screenHeight - geo.safeAreaInsets.top - compactMediaHeight - 8)
            ZStack(alignment: .bottom) {
                // The pager ignores the safe area so the picture runs to the screen edge; the
                // page adds the home indicator back itself.
                pager(bottomInset: geo.safeAreaInsets.bottom, topInset: geo.safeAreaInsets.top,
                      compactMediaHeight: compactMediaHeight)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .onChange(of: preload.trigger(index: currentId.flatMap { store.positions.byID[$0] } ?? 0,
                                          count: items.count, width: geo.size.width, layout: .reels,
                                          scope: store.packingScope,
                                          enabled: isActive && commentsFor == nil && !showingFeeds), initial: true) { old, trigger in
                let page = items
                guard let trigger, trigger.fits(pageCount: page.count, scope: store.packingScope) else {
                    preload.stop()
                    return
                }
                // A replacement feed can have the same length and scroll index.
                // Drop its predecessor's direction, handoff and outstanding work.
                if let old, old.scope != trigger.scope { preload.stop() }
                preload.update(trigger) { page[$0].post }
            }
            .onDisappear { preload.stop() }
            .sheet(item: $commentsFor, onDismiss: {
                // Binding is already nil; keep Home's tab-bar flag in sync if dismiss was a swipe.
                commentsOpen = false
                sheetPosition.top = nil
            }) { post in
                PostCommentsSheet(post: post, initial: .height(commentsHeight), position: sheetPosition)
            }
        }
        .background(.black)
        .overlay(alignment: .top) {
            HStack(alignment: .top, spacing: 0) {
                closeButton
                Spacer(minLength: 0)
                topTrailingChrome
            }
            .homeSideControls()
            .opacity(commentsFor == nil && !OnePostImages.shared.hideControls ? 1 : 0)
            .allowsHitTesting(commentsFor == nil && !OnePostImages.shared.hideControls)
        }
        .overlay(alignment: .top) { feedPanelLayer }
        .overlay(alignment: .bottom) { saveToastBanner }
        .onChange(of: settings.videoAutoscroll) { _, enabled in
            guard isActive, commentsFor == nil else { return }
            scrollNotice = enabled ? "Auto-scroll on · Next post after video" : "Auto-scroll off"
        }
        .overlay(alignment: .top) {
            if let scrollNotice {
                Text(scrollNotice).font(.footnote.weight(.semibold)).foregroundStyle(.white)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 16).padding(.vertical, 10)
                    .background(.black.opacity(0.85), in: Capsule())
                    .padding(.top, 70).allowsHitTesting(false)
                    .task(id: scrollNotice) {
                        do { try await Task.sleep(for: .seconds(1.8)) } catch { return }
                        self.scrollNotice = nil
                    }
            }
        }
        // Dark only inside this pane — `preferredColorScheme` would repaint the whole app.
        .environment(\.colorScheme, .dark)
        .onChange(of: commentsFor == nil) { _, closed in commentsOpen = !closed }
        // Home closes the comments when it moves away from this pane.
        .onChange(of: commentsOpen) { _, open in
            if !open, commentsFor != nil { closeComments() }
        }
        .fullScreenCover(item: $lightbox) { MediaLightbox($0) }
        .onChange(of: reelScope, initial: true) { _, scope in
            VideoWarmup.shared.setReelScope(scope)
            if scope == nil { swipe = ReelSwipe() }
        }
        .onDisappear {
            OnePostImages.shared.cleanPlayer = nil
            VideoWarmup.shared.setReelScope(nil)
        }
        .onChange(of: isActive) { if !isActive { OnePostImages.shared.cleanPlayer = nil } }
        .task(id: ReelPreparation(scope: reelScope, moving: pagerMoving, url: next)) {
            // Let the incoming view claim its reservation in this update.
            guard !pagerMoving else { return }
            await Task.yield()
            guard !Task.isCancelled, !pagerMoving else { return }
            VideoWarmup.shared.prepareNextReel(next)
        }
        .task(id: pendingAdvance) {
            guard let source = pendingAdvance else { return }
            await advanceFlow(from: source)
            if !Task.isCancelled, pendingAdvance == source { pendingAdvance = nil }
        }
        .onChange(of: currentId) { old, new in
            if pendingAdvance != new { pendingAdvance = nil }
            guard isActive else { return }
            // Read means read: the post you just paged away from, never the one in front of you.
            if let old, let left = store.shownItem(id: old) {
                settings.markSeen(left.post.uri)
                ReadingLog.shared.post(left.post)
                session.viewedSubscription(left.post.uri)
            }
            guard let new, let idx = store.positions.byID[new] else { return }
            backward = old.flatMap { store.positions.byID[$0] }.map { idx < $0 } ?? false
            TranslationStore.shared.prefetch(items.dropFirst(idx + 1).lazy.map(\.post), allowSensitive: settings.nsfw != .sfw)
            if idx >= items.count - 15 { Task { await store.loadMore() } }
        }
    }

    @MainActor
    private func advanceFlow(from source: String) async {
        // A clip can finish during a manual swipe or seek. Never advance the next clip
        // because the previous one ended, including after waiting for another page.
        func stillCurrent() -> Bool {
            let video = !settings.textOnly && PostMedia.source(current?.embed)?.playlistURL != nil
            return !Task.isCancelled && (video ? settings.videoAutoscroll : settings.flowAutoscroll)
                && isActive && commentsFor == nil && !showingFeeds
                && (currentId ?? items.first?.id) == source
        }
        func busy() -> Bool {
            let playback = ActiveVideo.shared.playback
            return pagerMoving || playback?.scrubbing == true || playback?.boosting == true
        }
        let deadline = ContinuousClock.now + .seconds(2)
        while busy() {
            guard stillCurrent(), ContinuousClock.now < deadline else { return }
            try? await Task.sleep(for: .milliseconds(75))
        }
        guard stillCurrent(), let index = store.positions.byID[source] else { return }
        if index == items.count - 1 { await store.loadMore() }
        guard stillCurrent(), !busy(),
              let next = FlowPaging.nextID(after: source, in: items, positions: store.positions) else { return }
        let target = store.positions.byID[source].flatMap(relatedIndex).map { items[$0].id } ?? next
        withAnimation(.easeInOut(duration: 0.35)) { currentId = target }
    }

    /// Opening comments uses the system sheet animation.
    private func closeComments() {
        commentsFor = nil
    }

    private func closeFeeds() {
        withAnimation(.snappy(duration: 0.22)) { showingFeeds = false }
    }

    /// The grid's feed panel, here too. A tap outside closes it — paging underneath while it's
    /// open would move the post out from under it.
    @ViewBuilder
    private var feedPanelLayer: some View {
        if showingFeeds {
            ZStack(alignment: .top) {
                Color.black.opacity(0.001)
                    .ignoresSafeArea()
                    .onTapGesture { closeFeeds() }
                FeedMixPanel(feeds: store.allFeeds,
                             onChange: onFeedChange,
                             close: closeFeeds,
                             onFeedAdded: { Task { await store.loadSavedFeeds() } },
                             onePostMode: true)
                    .padding(.top, 52)
                    .transition(.scale(scale: 0.94, anchor: .top).combined(with: .opacity))
            }
        }
    }

    // MARK: Pager

    /// `bottomInset` is the pane's safe area — the pager itself ignores it, so a video's
    /// control bar has to paint its own black down to the bottom of the screen.
    private func pager(bottomInset: CGFloat, topInset: CGFloat, compactMediaHeight: CGFloat) -> some View {
        let pageItems = items
        let mixing = settings.isMixingFeeds(for: .onePost)
        let incoming = swipe.playbackID.flatMap { store.positions.byID[$0] == nil ? nil : $0 }
        let selectedID = incoming ?? currentId ?? pageItems.first?.id
        let scope = store.packingScope
        return ScrollView(.vertical) {
            LazyVStack(spacing: 0) {
                ForEach(pageItems) { item in
                    ImmersivePostPage(item: interactions.currentRow(item),
                                      // Only the on-screen post — not every lazy neighbor — owns
                                      // players, friend fetches, and autoscroll. Fall back to the
                                      // first item until scrollPosition has a current id.
                                      isActive: isActive && item.id == selectedID,
                                      reelScope: scope,
                                      suspended: isPresented && scenePhase != .active && item.id == selectedID,
                                      primeFirstFrame: primeFirstFrame && item.id == selectedID,
                                      bottomInset: bottomInset,
                                      compact: commentsFor?.uri == item.post.uri,
                                      compactMediaHeight: compactMediaHeight,
                                      sheetPosition: sheetPosition,
                                      topInset: topInset,
                                      feedSource: mixing ? store.source(of: item) : nil,
                                      flowAutoscroll: settings.flowAutoscroll,
                                      openLightbox: { media, index in
                                          session.viewedSubscription(item.post.uri)
                                          lightbox = LightboxSelection(media, start: index, post: item.post)
                                      },
                                      openComments: { post in
                                          sheetPosition.top = nil
                                          commentsFor = post
                                      },
                                      closeComments: closeComments,
                                      onFlowAdvance: { pendingAdvance = item.id },
                                      leave: leave, saveToast: $saveToast)
                        .containerRelativeFrame([.horizontal, .vertical])
                        .id(item.id)
                }
            }
            .environment(\.loadedThreadRoots, store.positions.roots)
            .scrollTargetLayout()
        }
        .scrollTargetBehavior(FlowPaging())
        // Keep tentative positions local. Publishing each one also rebuilds Home,
        // marks rows read and starts translation work during the swipe.
        .scrollPosition(id: Binding<String?>(get: { swipe.candidate ?? currentId }, set: { id in
            if pagerMoving {
                guard let id, swipe.candidate != id else { return }
                swipe.track(id)
                if isActive, let row = store.shownItem(id: id) {
                    VideoWarmup.shared.reelDestination = PostMedia.source(row.post.embed)?.playlistURL
                }
            } else if let id {
                currentId = id
            }
        }), anchor: .center)
        .onScrollPhaseChange { _, phase in
            if phase == .idle {
                if let id = swipe.finish(), store.positions.byID[id] != nil { currentId = id }
            } else if isActive {
                if !pagerMoving { swipe.begin() }
                if phase == .decelerating || phase == .animating { swipe.settle() }
            }
        }
        // Reading comments, not paging: the post above them stays put.
        .scrollDisabled(commentsFor != nil || (isActive && OnePostImages.shared.zoomedURI != nil))
        .scrollIndicators(.hidden)
        .ignoresSafeArea()
        // Respect the same read filter as Home without toggling it for both panes.
        .refreshable { await store.refresh() }
        .overlay {
            if items.isEmpty {
                if store.awaitingFirstPage {
                    ProgressView().accessibilityLabel("Loading Reels").allowsHitTesting(false)
                } else if let error = store.error {
                    ErrorRetryView(message: error) { await store.retry() }
                } else {
                    ContentUnavailableView("Nothing to show", systemImage: "rectangle.portrait")
                        .allowsHitTesting(false) // Keep pull-to-refresh available.
                }
            }
        }
    }

    // MARK: Chrome

    private var closeButton: some View {
        Button {
            close()
        } label: {
            Image(systemName: "arrow.left")
                .font(.system(size: 15, weight: .semibold))
                .frame(width: 40, height: 40)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(.white)
        .glassEffect(.regular.interactive(), in: .circle)
        .padding(.leading, 14)
        .padding(.top, 6)
        .accessibilityLabel("Close Reels")
        .accessibilityValue(currentId.flatMap { id in
            store.positions.byID[id].map { "Post \($0 + 1)" }
        } ?? "Post 1")
    }

    /// Watch thread stays opposite the back button.
    @ViewBuilder
    private var topTrailingChrome: some View {
        VStack(alignment: .trailing, spacing: 6) {
            if let post = current {
                WatchButton(post: interactions.currentVersion(of: post), overMedia: true,
                            floating: true, beforeLogin: close)
                    .glassEffect(.regular.interactive(), in: .circle)
                    .accessibilityIdentifier("flow-watch")
            }
            if !settings.textOnly, let media = PostMedia.source(current?.embed), media.count > 1 {
                Text("\(OnePostImages.shared.position(for: current?.uri) + 1)/\(media.count)")
                    .font(.caption2.weight(.semibold))
                    .padding(.horizontal, 9)
                    .padding(.vertical, 5)
                    .background(.ultraThinMaterial, in: Capsule())
            }
        }
        .padding(.trailing, 14)
        .padding(.top, 6)
    }

    @ViewBuilder
    private var saveToastBanner: some View {
        if let saveToast {
            Text(saveToast)
                .font(.footnote.weight(.semibold))
                .foregroundStyle(.white)
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .background(.black.opacity(0.7), in: Capsule())
                .padding(.bottom, 88)
                .transition(.opacity)
                .allowsHitTesting(false)
        }
    }

    /// Leaves this pane — optionally pushing a destination on the Home stack.
    private func leave(to destination: Destination?) {
        close()
        if let destination { router.push(destination) }
    }
}

/// Shared by Timeline, Photos and Reels. Only Reels needs live sheet tracking
/// and an interactive picture above the first detent.
struct PostCommentsSheet: View {
    let post: PostView
    var initial: PresentationDetent = .fraction(0.6)
    var position: ReelSheetPosition? = nil

    var body: some View {
        let keepVideoVisible = position != nil || PostMedia.source(post.embed)?.playlistURL != nil
        PresentedThread(post: post)
            .presentationDetents(keepVideoVisible ? [initial] : [initial, .large])
            .presentationDragIndicator(.visible)
            .presentationContentInteraction(.scrolls)
            .presentationBackgroundInteraction(position == nil ? .disabled : .enabled(upThrough: initial))
            .presentationCornerRadius(18)
            .presentationBackground {
                UnevenRoundedRectangle(topLeadingRadius: 18, topTrailingRadius: 18)
                    .fill(Color(white: 0.11))
                    .background {
                        if let position { ReelSheetProbe(position: position).allowsHitTesting(false) }
                    }
                    .ignoresSafeArea()
            }
            .environment(\.colorScheme, .dark)
    }
}

@MainActor @Observable
final class ReelSheetPosition {
    var top: CGFloat?
}

/// Keep per-frame measurements local to the one media viewport, outside the pager.
private struct ReelMediaFrame: ViewModifier {
    let compact: Bool
    let position: ReelSheetPosition
    let topInset: CGFloat
    let initial: CGFloat
    let height: CGFloat

    func body(content: Content) -> some View {
        let available = compact ? ReelLayout.mediaHeight(sheetTop: position.top, topInset: topInset,
                                                          initial: initial, height: height) : height
        content.frame(height: available).clipped().padding(.top, compact ? topInset : 0)
    }
}

/// A native sheet changes position without changing its SwiftUI layout size.
/// Read its presentation layer during the drag and until the spring settles.
private struct ReelSheetProbe: UIViewRepresentable {
    let position: ReelSheetPosition

    func makeUIView(context: Context) -> Probe { Probe() }
    func updateUIView(_ view: Probe, context: Context) { view.position = position }
    static func dismantleUIView(_ view: Probe, coordinator: ()) { view.stop() }

    final class Probe: UIView {
        weak var position: ReelSheetPosition?
        private var link: CADisplayLink?
        private var lastMove: CFTimeInterval = 0
        private var followingSpring = false

        override func didMoveToWindow() {
            super.didMoveToWindow()
            stop()
            guard window != nil else { return }
            let link = CADisplayLink(target: self, selector: #selector(measure))
            self.link = link
            // Native grabber drags can run outside the scroll view's tracking mode.
            link.add(to: .main, forMode: .common)
            followSpring(link)
        }

        func stop() {
            link?.invalidate()
            link = nil
            followingSpring = false
        }

        private func followSpring(_ link: CADisplayLink) {
            lastMove = CACurrentMediaTime()
            if !followingSpring {
                link.preferredFrameRateRange = .default
                followingSpring = true
            }
        }

        @objc private func measure() {
            guard let window, let position, let link, bounds.height > 0 else { return }
            let y: CGFloat
            if let layer = layer.presentation(), let root = window.layer.presentation() {
                y = layer.convert(.zero as CGPoint, to: root).y
            } else {
                y = convert(.zero as CGPoint, to: window).y
            }
            guard y.isFinite else { return }
            if position.top.map({ abs($0 - y) >= 0.25 }) ?? true {
                position.top = y
                followSpring(link)
            } else if followingSpring && CACurrentMediaTime() - lastMove > 0.35 {
                link.preferredFrameRateRange = CAFrameRateRange(minimum: 15, maximum: 30, preferred: 24)
                followingSpring = false
            }
        }
    }
}

/// A single full-screen post: media centred on a blurred backdrop, or the text on its own.
private struct ImmersivePostPage: View {
    @Environment(\.loadedThreadRoots) private var threadRoots
    let item: FeedViewPost
    /// True only for the post currently on screen *and* while Flow is the visible pane —
    /// neighbors in the lazy pager must not spin up players, network, or autoscroll timers.
    let isActive: Bool
    let reelScope: UUID
    let suspended: Bool
    let primeFirstFrame: Bool
    /// The pane's bottom safe area — the pager ignores it, the control bar does not.
    let bottomInset: CGFloat
    /// The comments are open on this post: it shrinks into the top of the screen, whole, and its
    /// caption and buttons step aside.
    var compact = false
    /// The post's height while compact, and the notch it sits below.
    var compactMediaHeight: CGFloat = 0
    let sheetPosition: ReelSheetPosition
    var topInset: CGFloat = 0
    /// Which feed in Home's mix this post came from; nil outside a mix.
    var feedSource: FeedSource? = nil
    /// Autoscroll for photos and text is independent of video autoplay.
    var flowAutoscroll = false
    let openLightbox: (PostMedia, Int) -> Void
    let openComments: (PostView) -> Void
    let closeComments: () -> Void
    var onFlowAdvance: () -> Void = {}
    /// Leaves the pane, optionally pushing a destination on the Home stack.
    let leave: (Destination?) -> Void
    @Binding var saveToast: String?

    @Environment(SessionStore.self) private var session
    @Environment(AppSettings.self) private var settings
    @Environment(Router.self) private var router
    @State private var interactions = InteractionStore.shared
    @State private var revealed = false
    @State private var expandedCaption = false
    /// Mutuals who liked/reposted — floating bubbles above the caption.
    @State private var friendBubbles: [FriendEngagement] = []
    /// Swiped away for this visit; cleared when you leave the post so they return next time.
    @State private var friendBubblesHidden = false
    @State private var replyToFriend: FriendEngagement?
    /// Profile to open after the bubble reply bar closes.
    @State private var pendingBubbleProfile: String?

    private struct EngagementRequest: Equatable {
        let uri: String
        let viewer: String?
        let generation: Int
    }

    /// How long Flow holds on an image or text post before autoscroll moves on.
    private static let stillDwell: Duration = .seconds(4)

    /// Keep the action pills just above the tab bar.
    private static let gap = ReelControlLayout.gap
    /// The player paints its black backing down to the top of the bottom bar.
    private var playerInset: CGFloat { bottomInset }

    private var post: PostView { item.post }
    @State private var mediaCache = PostMediaCache()
    private var media: PostMedia? { settings.textOnly ? nil : mediaCache.media(for: post) }
    private var displayedText: String { post.displayText(textOnly: settings.textOnly) }
    private var blurred: Bool { settings.nsfw == .blurred && ContentLabels.isNsfw(post) && !revealed }

    var body: some View {
        // Build the gallery once for the picture, caption and player controls.
        // Selection only controls playback, never layout.
        let media = self.media
        let hasVideoControls = !blurred && media?.items.first?.playlistURL != nil
        let zoomed = isActive && OnePostImages.shared.zoomedURI == post.uri
        let runTimer = isActive && flowAutoscroll && !hasVideoControls && !blurred
            && !compact && !zoomed && replyToFriend == nil
        let scrubbing = isActive && hasVideoControls && ActiveVideo.shared.playback?.scrubbing == true
        let overlayBottom = playerInset + Self.gap
        return GeometryReader { geo in
            ZStack(alignment: .bottom) {
                Color.black
                Group {
                    if let media {
                        mediaLayer(media)
                    } else {
                        textOnlyLayer
                    }
                }
                // With the comments open the post shrinks into the top of the screen — the whole
                // picture, still playing — so you can keep watching while you read.
                .modifier(ReelMediaFrame(compact: compact, position: sheetPosition, topInset: topInset,
                                         initial: compactMediaHeight, height: geo.size.height))
                .frame(maxHeight: .infinity, alignment: .top)

                Group {
                    scrim.opacity(scrubbing ? 0 : 1)

                    // Who posted, what they wrote, then the action pills under that.
                    VStack(alignment: .leading, spacing: 10) {
                        if !friendBubblesHidden, !friendBubbles.isEmpty {
                            FriendBubblesOverlay(friends: friendBubbles,
                                                 animating: isActive && !compact && replyToFriend == nil,
                                                 onTap: { replyToFriend = $0 },
                                                 onDismissAll: {
                                                     withAnimation(.snappy) { friendBubblesHidden = true }
                                                 })
                            .padding(.bottom, 2)
                        }
                        if let feedSource {
                            Button {
                                if session.isLoggedIn { router.tuning = TuneRequest(post: post, source: feedSource) }
                                else { router.showingLogin = true }
                            } label: { feedTag(feedSource) }.buttonStyle(.plain)
                        }
                        if let context = item.threadContext(roots: threadRoots) {
                            Button {
                                leave(.post(uri: context.parentURI ?? post.uri))
                            } label: {
                                FeedThreadLabel(context: context, overMedia: true)
                                    .shadow(color: .black, radius: 2)
                            }
                            .buttonStyle(.plain)
                        }
                        if isActive && !blurred && media != nil {
                            MediaCreditPill(post: post, slot: OnePostImages.shared.position(for: post.uri), overMedia: true) { source in
                                PostSeed.shared.store(source, warmMedia: false)
                                leave(.post(uri: source.uri))
                            }
                        }
                        authorRow
                        caption(hasMedia: media != nil, video: hasVideoControls)
                        actionBar
                            .padding(.top, hasVideoControls ? ReelControlLayout.trackSpace : 0)
                            .padding(.trailing, -8)
                    }
                    .padding(.horizontal, 14)
                    .padding(.bottom, overlayBottom)
                }
                .opacity(compact || zoomed || scrubbing || OnePostImages.shared.cleanPlayer != nil ? 0 : 1)
                .allowsHitTesting(!compact && !zoomed && !scrubbing && OnePostImages.shared.cleanPlayer == nil)
            }
            .modifier(ReelZoomGesture(uri: post.uri, media: media, video: hasVideoControls,
                                      active: isActive && !blurred, compact: compact,
                                      size: geo.size, topInset: topInset, bottomInset: playerInset,
                                      sheet: sheetPosition, initial: compactMediaHeight))
        }
        .clipped()
        .doubleTapToLike(post, heartSize: 96, enabled: !blurred && !hasVideoControls && !zoomed)
        .task(id: isActive ? EngagementRequest(uri: post.uri, viewer: session.activeDid, generation: session.generation) : nil) {
            guard isActive, session.isLoggedIn else {
                friendBubbles = []
                return
            }
            // Let the video start first. Fast swipes cancel this page's task
            // before it fetches up to 200 profiles for the friend bubbles.
            do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
            guard !Task.isCancelled, isActive else { return }
            let friends = await FriendEngagements.load(for: post, session: session)
            guard !Task.isCancelled, isActive else { return }
            friendBubbles = friends
        }
        .task(id: runTimer ? post.uri : nil) {
            if runTimer { await runStillsAutoscroll() }
        }
        .onChange(of: isActive) { _, active in
            // Leaving the post and coming back should bring the bubbles back.
            if !active {
                friendBubblesHidden = false
                replyToFriend = nil
            }
        }
        .overlay {
            if replyToFriend != nil {
                Color.black.opacity(0.45)
                    .ignoresSafeArea()
                    .onTapGesture { closeBubbleReply() }
                    .transition(.opacity)
            }
        }
        .overlay(alignment: .bottom) {
            if let friend = replyToFriend {
                FriendBubbleReplyBar(friend: friend, post: post, bottomInset: bottomInset,
                                     onOpenProfile: {
                                         pendingBubbleProfile = friend.profile.did
                                         closeBubbleReply()
                                     },
                                     onClose: closeBubbleReply,
                                     onSent: {})
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(.snappy(duration: 0.22), value: replyToFriend?.id)
        .onChange(of: replyToFriend == nil) { _, closed in
            guard closed, let did = pendingBubbleProfile else { return }
            pendingBubbleProfile = nil
            router.push(.profile(actor: did))
        }
    }

    private func closeBubbleReply() {
        replyToFriend = nil
    }

    /// Images and text: wait a beat, then ask Flow to move on. Videos use `onEnded` instead.
    private func runStillsAutoscroll() async {
        var waited: Duration = .zero
        while waited < Self.stillDwell {
            if Task.isCancelled || !flowAutoscroll || !isActive || compact || replyToFriend != nil { return }
            if let playback = ActiveVideo.shared.playback, playback.scrubbing || playback.boosting {
                try? await Task.sleep(for: .milliseconds(150))
                continue
            }
            try? await Task.sleep(for: .milliseconds(150))
            waited += .milliseconds(150)
        }
        guard !Task.isCancelled, flowAutoscroll, isActive, !compact, replyToFriend == nil else { return }
        onFlowAdvance()
    }

    /// Keeps the caption legible over bright art.
    private var scrim: some View {
        LinearGradient(colors: [.clear, .black.opacity(0.75)], startPoint: .center, endPoint: .bottom)
            .frame(height: 320)
            .frame(maxHeight: .infinity, alignment: .bottom)
            .allowsHitTesting(false)
    }


    @ViewBuilder
    private func caption(hasMedia: Bool, video: Bool) -> some View {
        if hasMedia, !post.text.isEmpty {
            // Rich text, so mentions, links and tags in a caption are tappable like anywhere else.
            let label = PostTextView(text: post.text, facets: post.record?.facets,
                         lineLimit: expandedCaption ? 12 : 3, font: .footnote, sourcePost: post,
                         translationID: post.uri, translationLangs: post.record?.langs)
                .foregroundStyle(.white)
                .shadow(radius: 4)
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
                .onTapGesture { withAnimation(.snappy) { expandedCaption.toggle() } }
            // Non-video pages already handle double taps across the entire page.
            if video { label.doubleTapToLike(post) } else { label }
        }
    }

    /// Author on the left, Follow on the right — the row above the caption.
    private var authorRow: some View {
        HStack(spacing: 10) {
            Button {
                leave(.profile(actor: post.author.did))
            } label: {
                HStack(spacing: 8) {
                    AvatarView(url: post.author.avatar, size: 32)
                    VStack(alignment: .leading, spacing: 0) {
                        AuthorNameView(author: post.author, font: .subheadline.weight(.semibold))
                        if post.editedAt != nil { Text("Edited").font(.caption) }
                        Text("@\(post.author.handle) · \(relativeTime(post.record?.createdAt ?? post.indexedAt))")
                            .font(.caption2)
                            .foregroundStyle(.white.opacity(0.7))
                            .lineLimit(1)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            Spacer(minLength: 0)

            // Only offer Follow when we don't already follow them — no "Following" toggle here.
            if post.author.did != session.activeDid,
               interactions.followUri(for: post.author) == nil {
                followButton(post.author)
            }
        }
        .foregroundStyle(.white)
        .shadow(radius: 4)
    }

    /// Instagram-style outline Follow — white text, thin white ring, no fill.
    private func followButton(_ author: ProfileViewBasic) -> some View {
        Button {
            guard let viewer = session.activeDid else { leave(nil); router.showingLogin = true; return }
            Task { await interactions.follow(profile: author, viewer: viewer, session: session) }
        } label: {
            Text("Follow")
                .font(.footnote.weight(.semibold))
                .foregroundStyle(.white)
                .padding(.horizontal, 12)
                .padding(.vertical, 5)
                .overlay(Capsule().strokeBorder(.white, lineWidth: 1))
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Follow \(author.handle)")
    }

    /// Comment opens the sheet with the full text and replies — no inline reply field here.
    private var actionBar: some View {
        HStack(spacing: 5) {
            PostActionCluster(post: post, onReply: { openComments(post) },
                              beforeLogin: { leave(nil) }, pills: true, showsMore: false)
            ReelMoreMenu(post: post, canCapture: isActive && !blurred && !settings.textOnly,
                         toast: $saveToast, openPost: { leave(.post(uri: post.uri)) })
        }
    }

    @ViewBuilder
    private func mediaLayer(_ media: PostMedia) -> some View {
        GeometryReader { geo in
            let first = media.items[0]
            let aspect = max(0.35, min(first.aspect, 3))
            let height = min(geo.size.width / aspect, geo.size.height)
            ZStack {
                // Images keep a soft blurred letterbox; videos sit on black so a short or
                // wide clip never picks up a grey wash behind the picture.
                if !first.isVideo {
                    CachedImage(url: first.thumbURL ?? first.fullURL, targetWidth: 80)
                        .frame(width: geo.size.width, height: geo.size.height)
                        .clipped()
                        .blur(radius: 40)
                        .opacity(0.5)
                }

                if first.isVideo, !blurred, let playlist = first.playlistURL {
                    // Pinching hides the page chrome without replacing the playing layer.
                    MinimalVideoPlayer(url: playlist, aspect: first.aspect, playbackEnabled: isActive, suspended: suspended,
                                       primeFirstFrame: primeFirstFrame && ReelPreload.playlist(
                                           for: post, allowSensitive: settings.nsfw == .nsfw) == playlist,
                                       reelScope: reelScope, post: post, posterURL: first.thumbURL,
                                       bottomInset: compact || OnePostImages.shared.zoomedURI == post.uri ? 0 : playerInset,
                                       fillsHeight: true,
                                       // Safe area + feed-picker pad (6) + height (40) + gap.
                                       boostTopInset: topInset + 56,
                                       onEnded: onFlowAdvance, collapseCaption: (compact || expandedCaption) ? {
                                           if compact { closeComments() }
                                           withAnimation(.snappy) { expandedCaption = false }
                                       } : nil, reelActionsVisible: !compact && OnePostImages.shared.zoomedURI != post.uri)
                        .frame(width: geo.size.width, height: geo.size.height)
                } else if media.items.count > 1, !first.isVideo {
                    OnePostCarousel(postUri: post.uri, items: media.items, size: geo.size,
                                    blurred: blurred, active: isActive) { index in
                        if !blurred && OnePostImages.shared.zoomedURI == nil { openLightbox(media, index) }
                    }
                    .modifier(ReelPictureTransform())
                } else {
                    Group {
                        if first.isVideo {
                            CachedImage(url: first.thumbURL, targetWidth: geo.size.width)
                        } else {
                            ReelPhoto(item: first, width: geo.size.width, active: isActive && !blurred)
                        }
                    }
                    .frame(width: min(geo.size.width, height * aspect), height: height)
                    .blur(radius: blurred ? 40 : 0)
                    .onTapGesture {
                        if !blurred && OnePostImages.shared.zoomedURI == nil { openLightbox(media, 0) }
                    }
                    .modifier(ReelPictureTransform())
                }

                if blurred {
                    Button {
                        // No animation — the reveal should land in the same frame as the tap.
                        revealed = true
                    } label: {
                        BlurRevealLabel(prominent: true)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
            .frame(width: geo.size.width, height: geo.size.height)
        }
    }

    /// A post without pictures: its words, big, over black — and the post it quotes, or its link.
    ///
    /// No scroll view of its own. A nested vertical scroller caught every swipe meant for the next
    /// post, so one-post mode got stuck on the first text post — and mixed feeds, with far more
    /// text posts than an art feed, hit one almost straight away. Long text is cut off here; the
    /// post screen has all of it.
    private var textOnlyLayer: some View {
        VStack(alignment: .leading, spacing: 16) {
            if !displayedText.isEmpty {
                PostTextView(text: displayedText, facets: post.record?.facets,
                             lineLimit: post.embed?.quotedRecord == nil ? 14 : 6,
                             font: .title3, sourcePost: post,
                             translationID: post.uri, translationLangs: post.record?.langs)
                    .foregroundStyle(.white)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            if let quoted = post.embed?.quotedRecord {
                QuotedPostCard(record: quoted)
            } else if let external = post.embed?.external, !PostMedia.isGifExternal(external.uri) {
                ExternalLinkCard(external: external, sourcePost: post)
            }
        }
        .padding(.horizontal, 24)
        .padding(.top, 110)
        .padding(.bottom, 220)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    /// Which feed in the mix this post came from — the badge the grid shows, with the feed's name.
    private func feedTag(_ source: FeedSource) -> some View {
        HStack(spacing: 6) {
            FeedBadge(source: source, size: 9)
            Text(source.label)
                .font(.caption.weight(.semibold))
                .lineLimit(1)
        }
        .padding(.leading, 3)
        .padding(.trailing, 10)
        .padding(.vertical, 3)
        .background(.ultraThinMaterial, in: Capsule())
        .foregroundStyle(.white)
    }
}


/// Which image each multi-image post in one-post mode is on, so the counter, the Home pager's
/// swipe to the author and the lightbox all agree.
@MainActor
@Observable
final class OnePostImages {
    static let shared = OnePostImages()

    var zoomedURI: String?
    var fullscreenVideo = false
    var cleanPlayer: ObjectIdentifier?
    var hideControls: Bool { fullscreenVideo || cleanPlayer != nil }
    private let positions = PostLookup<String, Int>()

    func position(for uri: String?) -> Int {
        uri.flatMap { positions[$0] } ?? 0
    }

    func set(_ position: Int, for uri: String) {
        guard (positions.storage[uri] ?? 0) != position else { return }
        positions[uri] = position == 0 ? nil : position
    }
}

extension EnvironmentValues {
    @Entry var reelTransform = MediaZoom()
}

/// The image or video scales independently of the overlays.
struct ReelPictureTransform: ViewModifier {
    @Environment(\.reelTransform) private var transform

    func body(content: Content) -> some View {
        content.scaleEffect(transform.scale).offset(transform.offset)
    }
}

private struct ReelZoomGesture: ViewModifier {
    let uri: String
    let media: PostMedia?
    let video: Bool
    let active: Bool
    let compact: Bool
    let size: CGSize
    let topInset: CGFloat
    let bottomInset: CGFloat
    let sheet: ReelSheetPosition
    let initial: CGFloat
    @State private var zoom = MediaZoom()
    @State private var pinching = false

    func body(content: Content) -> some View {
        let h = compact ? ReelLayout.mediaHeight(sheetTop: sheet.top, topInset: topInset,
                                                  initial: initial, height: size.height) : size.height
        let controls = video && !compact && !pinching && zoom.scale <= 1 ? bottomInset : 0
        let viewport = CGSize(width: size.width, height: max(0, h - controls))
        let index = (media?.items.count ?? 0) > 1 ? OnePostImages.shared.position(for: uri) : 0
        let aspect = media.flatMap { $0.items.indices.contains(index) ? $0.items[index].aspect : nil } ?? 1
        let visible = zoom.panned(by: .zero, in: viewport, aspect: aspect)
        let enabled = active && media != nil && viewport.height > 0
        let engaged = enabled && (zoom.ownsDrag(pinching: pinching))
        content
            .environment(\.reelTransform, visible)
            .modifier(MediaZoomGestures(zoom: $zoom, pinching: $pinching, size: viewport, aspect: aspect,
                                        topInset: compact ? topInset : 0, enabled: enabled))
            .overlay(alignment: .top) {
                if engaged && !pinching {
                    Button {
                        withAnimation(.snappy(duration: 0.2)) { zoom = MediaZoom() }
                    } label: {
                        Text(String(format: "%.1f×", Double(zoom.scale)))
                            .font(.caption.bold().monospacedDigit()).foregroundStyle(.white)
                            .padding(.horizontal, 12).padding(.vertical, 7)
                            .background(.black.opacity(0.65), in: Capsule())
                            .frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(video ? "Reset video zoom" : "Reset image zoom")
                    .padding(.top, topInset + (compact ? 4 : 56))
                }
            }
            .onChange(of: engaged) { _, on in setZoomed(on) }
            // Entering fullscreen changes safe-area height during the pinch.
            .onChange(of: viewport.width) { reset() }
            .onChange(of: compact) { reset() }
            .onChange(of: enabled) { if !enabled { reset() } }
            .onChange(of: index) { reset() }
            .onDisappear { reset() }
    }

    private func setZoomed(_ value: Bool) {
        let images = OnePostImages.shared
        guard value || images.zoomedURI == uri else { return }
        images.zoomedURI = value ? uri : nil
        images.fullscreenVideo = value && video && !compact
        if video, ActiveVideo.shared.post?.uri == uri { ActiveVideo.shared.playback?.zoomed = value }
    }

    private func reset() {
        zoom = MediaZoom()
        pinching = false
        setZoomed(false)
    }
}

/// Home keeps Reels mounted. Parked pages and neighboring slides need
/// just a poster, even when several galleries are in the lazy stack.
private struct ReelPhoto: View {
    let item: PostMedia.Item
    let width: CGFloat
    let active: Bool

    var body: some View {
        if item.isGIF, let url = item.fullURL ?? item.thumbURL {
            AnimatedGIF(url: url, width: width, enabled: active, inScroll: false)
        } else {
            ProgressivePhoto(preview: item.thumbURL ?? item.fullURL, width: width,
                             full: active ? (item.fullURL ?? item.thumbURL) : nil, fullWidth: width * 2)
        }
    }
}

/// Every image in a multi-image post, a screen each, paged natively. Past the first image a
/// right swipe goes back to the feed, and past the last a left swipe opens the author — the
/// carousel hands those swipes on rather than keeping them and going nowhere.
private struct OnePostCarousel: View {
    let postUri: String
    let items: [PostMedia.Item]
    let size: CGSize
    let blurred: Bool
    let active: Bool
    let openLightbox: (Int) -> Void

    @State private var position: Int?
    @State private var images = OnePostImages.shared

    var body: some View {
        ScrollView(.horizontal) {
            LazyHStack(spacing: 0) {
                ForEach(items.enumerated(), id: \.offset) { index, item in
                    let aspect = max(0.35, min(item.aspect, 3))
                    let height = min(size.width / aspect, size.height)
                    ReelPhoto(item: item, width: size.width,
                              active: active && !blurred && index == (position ?? images.position(for: postUri)))
                    .frame(width: min(size.width, height * aspect), height: height)
                    .frame(width: size.width, height: size.height)
                    .contentShape(Rectangle())
                    .onTapGesture { openLightbox(index) }
                    .accessibilityLabel(item.alt.flatMap { $0.isEmpty ? nil : $0 }
                                        ?? "Image \(index + 1) of \(items.count)")
                    .id(index)
                }
            }
            .scrollTargetLayout()
            .background(CarouselEdgeHandoff(index: position ?? 0, count: items.count))
        }
        .scrollTargetBehavior(.paging)
        .scrollPosition(id: $position)
        .scrollIndicators(.hidden)
        .frame(width: size.width, height: size.height)
        .overlay(alignment: .bottom) { dots }
        .blur(radius: blurred ? 40 : 0)
        .onAppear {
            // Coming back to a post lands on the image you left it on.
            if position == nil { position = images.position(for: postUri) }
        }
        .onChange(of: position) { _, new in images.set(new ?? 0, for: postUri) }
    }

    /// The 1/N chip is easy to miss; these sit on the picture so a multi-image post is
    /// obviously a set before you swipe.
    @ViewBuilder
    private var dots: some View {
        if items.count > 1 {
            HStack(spacing: 5) {
                ForEach(0..<items.count, id: \.self) { i in
                    Circle()
                        .fill(i == (position ?? 0) ? Color.white : Color.white.opacity(0.4))
                        .frame(width: 6, height: 6)
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .background(.black.opacity(0.35), in: Capsule())
            .padding(.bottom, 18)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
    }
}

/// Never replace UIKit's scroll pan delegate. Our own recognizer wins only
/// outward drags and can run alongside the containing pager or profile swipe.
enum AlbumBoundary {
    static func outward(index: Int, count: Int, x: CGFloat, y: CGFloat) -> Bool {
        guard count > 0, abs(x) > abs(y) else { return false }
        return x > 0 ? index <= 0 : index >= count - 1
    }
}

struct CarouselEdgeHandoff: UIViewRepresentable {
    let index: Int
    let count: Int

    func makeUIView(context: Context) -> Probe {
        let probe = Probe()
        probe.isUserInteractionEnabled = false
        probe.onAttach = { [coordinator = context.coordinator] view in coordinator.install(from: view) }
        return probe
    }

    func updateUIView(_ view: Probe, context: Context) {
        context.coordinator.index = index
        context.coordinator.count = count
        context.coordinator.install(from: view)
    }

    func makeCoordinator() -> CarouselEdgeCoordinator {
        CarouselEdgeCoordinator()
    }

    static func dismantleUIView(_ view: Probe, coordinator: CarouselEdgeCoordinator) {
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
final class CarouselEdgeCoordinator: NSObject, UIGestureRecognizerDelegate {
    var index = 0
    var count = 1
    private weak var scroll: UIScrollView?
    private weak var boundary: UIPanGestureRecognizer?

    func install(from probe: UIView) {
        var ancestor = probe.superview
        while let view = ancestor, !(view is UIScrollView) { ancestor = view.superview }
        guard let scroll = ancestor as? UIScrollView, scroll !== self.scroll else { return }
        remove()
        let pan = UIPanGestureRecognizer(target: self, action: #selector(observe(_:)))
        pan.delegate = self
        pan.maximumNumberOfTouches = 1
        pan.cancelsTouchesInView = false
        self.scroll = scroll
        scroll.addGestureRecognizer(pan)
        boundary = pan
    }

    func remove() {
        if let boundary { boundary.view?.removeGestureRecognizer(boundary) }
        boundary = nil
        scroll = nil
    }

    @objc private func observe(_ pan: UIPanGestureRecognizer) {
        // The outer pager drives the motion; never change its offset here.
    }

    func gestureRecognizerShouldBegin(_ gesture: UIGestureRecognizer) -> Bool {
        guard let pan = gesture as? UIPanGestureRecognizer, let scroll,
              !scroll.isDecelerating, scroll.bounds.width > 0 else { return false }
        let v = pan.velocity(in: scroll)
        guard AlbumBoundary.outward(index: index, count: count, x: v.x, y: v.y) else { return false }
        let minX = -scroll.adjustedContentInset.left
        let maxX = max(minX, scroll.contentSize.width - scroll.bounds.width + scroll.adjustedContentInset.right)
        return v.x > 0 ? scroll.contentOffset.x <= minX + 2 : scroll.contentOffset.x >= maxX - 2
    }

    func gestureRecognizer(_ gesture: UIGestureRecognizer,
                           shouldBeRequiredToFailBy other: UIGestureRecognizer) -> Bool {
        other === scroll?.panGestureRecognizer
    }

    func gestureRecognizer(_ gesture: UIGestureRecognizer,
                           shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
        other !== scroll?.panGestureRecognizer && other.view !== scroll
    }
}

/// Editing and discovery live on the full post. Share handles downloads and boards.
private struct ReelMoreMenu: View {
    let post: PostView
    let canCapture: Bool
    @Binding var toast: String?
    let openPost: () -> Void
    @Environment(AppSettings.self) private var settings
    @Environment(Router.self) private var router
    @Environment(SessionStore.self) private var session
    @State private var saving = false
    @State private var reporting = false

    var body: some View {
        ScrollingMenu {
            if PostMedia.source(post.embed)?.playlistURL != nil {
                Toggle(isOn: Binding(get: { settings.videoAutoscroll },
                                     set: { settings.videoAutoscroll = $0 })) {
                    Label("Auto-scroll", systemImage: "arrow.down.circle")
                }
                if canCapture {
                    Button(saving ? "Saving frame…" : "Save Frame with Username",
                           systemImage: "camera.viewfinder") {
                        Task { await saveFrame() }
                    }
                    .disabled(saving)
                }
            }
            Button("Open post", systemImage: "text.bubble", action: openPost)
            if let url = bskyAppUrl(forPost: post.uri, authorHandle: post.author.handle) {
                Button("Open in Bluesky", systemImage: "safari") {
                    router.openBrowser(url: url, post: post)
                }
            }
            if session.isLoggedIn && post.author.did != session.activeDid {
                Button("Report post", systemImage: "flag", role: .destructive) { reporting = true }
            }
        } label: {
            Image(systemName: "ellipsis")
                .font(.system(size: 15, weight: .semibold))
                .rotationEffect(.degrees(90))
                .foregroundStyle(.white)
                .frame(width: 48)
                .reelActionPill()
        }
        .accessibilityLabel("More")
        .accessibilityIdentifier("flow-more")
        .confirmationDialog("Report post", isPresented: $reporting, titleVisibility: .visible) {
            ReportPostActions(post: post)
        }
    }

    private func saveFrame() async {
        guard !saving, canCapture else { return }
        saving = true
        defer { saving = false }
        do {
            try await ActiveVideo.shared.saveCreditedFrame(for: post)
            show("Saved to Photos with @\(post.author.handle)")
        } catch MediaSave.SaveError.photos {
            show("Allow photo access in Settings to save frames.")
        } catch MediaSave.SaveError.noImage {
            show("Couldn’t capture this frame. Try again once the video is playing.")
        } catch {
            show("Couldn’t save to Photos.")
        }
    }

    private func show(_ message: String) {
        withAnimation(.snappy) { toast = message }
        Task {
            try? await Task.sleep(for: .seconds(2.4))
            withAnimation(.snappy) { if toast == message { toast = nil } }
        }
    }
}
