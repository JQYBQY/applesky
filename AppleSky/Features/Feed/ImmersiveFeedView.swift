import UIKit
import SwiftUI

/// The right pane of `HomePager` (swipe left from the feed): Flow — one post at a time, full
/// screen, swipe down for the next (TikTok-style paging).
///
/// It borrows the feed's own `FeedStore`, so the posts, filters and pagination are exactly
/// the ones in the middle pane — swiping back lands on the same feed, and paging here keeps
/// loading the same source.
///
/// The pager runs edge to edge under the notch. Only the back button and the post menu are
/// fixed to the screen corners; the caption, author row and action pills belong to each
/// page, so they travel with the post as you swipe up and down.
struct ImmersiveFeedPane: View {
    let store: FeedStore
    /// The post on screen. The pager re-points this at whatever you were looking at in
    /// the feed each time you swipe over.
    @Binding var currentId: String?
    /// False while this pane is off screen: no video playback out there.
    let isActive: Bool
    /// True while the comments are open, so Home can hold its swiping and hide the tab bar —
    /// and set back to false by Home to close them when it moves away.
    @Binding var commentsOpen: Bool
    /// Swipe back to the feed pane.
    let close: () -> Void
    /// Flow's own feeds changed: the pager decides which store it reads from now.
    var onFeedChange: () -> Void = {}

    @Environment(SessionStore.self) private var session
    @Environment(AppSettings.self) private var settings
    @Environment(Router.self) private var router
    @State private var interactions = InteractionStore.shared
    @State private var commentsFor: PostView?
    @State private var lightbox: PostMedia?
    /// Which image the lightbox opens on — the one you were looking at.
    @State private var lightboxStart = 0
    @State private var showingFeeds = false
    @State private var saveToast: String?

    private var items: [FeedViewPost] { store.shownItems }

    private var current: PostView? {
        items.first { $0.id == currentId }?.post ?? items.first?.post
    }

    var body: some View {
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
            .sheet(item: $commentsFor, onDismiss: {
                // Binding is already nil; keep Home's tab-bar flag in sync if dismiss was a swipe.
                commentsOpen = false
            }) { post in
                PostDetailScreen(uri: post.uri, compactHeader: post, commentsOnly: true)
                    .presentationDetents([.height(commentsHeight), .large])
                    .presentationDragIndicator(.visible)
                    // List scrolls first; at the top, the system sheet takes the pull to dismiss.
                    .presentationContentInteraction(.scrolls)
                    // Tap the shrunken post above to close, Instagram-style.
                    .presentationBackgroundInteraction(.enabled(upThrough: .height(commentsHeight)))
                    .presentationCornerRadius(18)
                    .presentationBackground {
                        UnevenRoundedRectangle(topLeadingRadius: 18, topTrailingRadius: 18)
                            .fill(Color(white: 0.11))
                            .ignoresSafeArea()
                    }
                    .environment(\.colorScheme, .dark)
            }
        }
        .background(.black)
        .overlay(alignment: .topLeading) {
            closeButton
                .opacity(commentsFor == nil ? 1 : 0)
                .allowsHitTesting(commentsFor == nil)
        }
        .overlay(alignment: .topTrailing) {
            topTrailingChrome
                .opacity(commentsFor == nil ? 1 : 0)
                .allowsHitTesting(commentsFor == nil)
        }
        // The same feed button as the grid, between the back button and the post's menu.
        .overlay(alignment: .top) {
            FeedPickerButton(isOpen: $showingFeeds, channel: .onePost)
                .frame(maxWidth: 180)
                .padding(.top, 6)
                .opacity(commentsFor == nil ? 1 : 0)
                .allowsHitTesting(commentsFor == nil)
        }
        .overlay(alignment: .top) { feedPanelLayer }
        .overlay(alignment: .bottom) { saveToastBanner }
        // Dark only inside this pane — `preferredColorScheme` would repaint the whole app.
        .environment(\.colorScheme, .dark)
        .onChange(of: commentsFor == nil) { _, closed in commentsOpen = !closed }
        // Home closes the comments when it moves away from this pane.
        .onChange(of: commentsOpen) { _, open in
            if !open, commentsFor != nil { closeComments() }
        }
        .fullScreenCover(item: $lightbox) { MediaLightbox(media: $0, startIndex: lightboxStart) }
        .onChange(of: currentId) { old, new in
            // Read means read: the post you just paged away from, never the one in front of you.
            if let old, let left = items.first(where: { $0.id == old }) {
                settings.markSeen(left.post.uri)
            }
            guard let new, let idx = items.firstIndex(where: { $0.id == new }) else { return }
            if idx >= items.count - 10 { Task { await store.loadMore() } }
        }
    }

    @MainActor
    private func advanceFlowAfterGestures() async {
        // Video can hit the end while the reader is still holding 2× or scrubbing — wait
        // those out so we don't drop the advance. Cap the wait so a stuck boost/scrub flag
        // can't park autoscroll forever.
        let deadline = ContinuousClock.now + .seconds(2)
        while let playback = ActiveVideo.shared.playback, playback.scrubbing || playback.boosting {
            if Task.isCancelled || !settings.flowAutoscroll || !isActive || commentsFor != nil { return }
            if ContinuousClock.now >= deadline { break }
            try? await Task.sleep(for: .milliseconds(100))
        }
        await advanceFlow()
    }

    @MainActor
    private func advanceFlow() async {
        guard settings.flowAutoscroll, isActive, commentsFor == nil else { return }
        if let playback = ActiveVideo.shared.playback, playback.scrubbing || playback.boosting {
            return
        }
        guard let id = currentId, let idx = items.firstIndex(where: { $0.id == id }) else { return }
        let next = idx + 1
        if next < items.count {
            withAnimation(.easeInOut(duration: 0.35)) { currentId = items[next].id }
            return
        }
        // End of what's loaded — pull more and move if anything arrived.
        await store.loadMore()
        guard settings.flowAutoscroll, isActive, commentsFor == nil else { return }
        if next < store.shownItems.count {
            withAnimation(.easeInOut(duration: 0.35)) { currentId = store.shownItems[next].id }
        }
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
        ScrollView(.vertical) {
            LazyVStack(spacing: 0) {
                ForEach(items) { item in
                    ImmersivePostPage(item: item,
                                      // Only the on-screen post — not every lazy neighbor — owns
                                      // players, friend fetches, and autoscroll. Fall back to the
                                      // first item until scrollPosition has a current id.
                                      isActive: isActive && item.id == (currentId ?? items.first?.id),
                                      bottomInset: bottomInset,
                                      compact: commentsFor?.uri == item.post.uri,
                                      compactMediaHeight: compactMediaHeight,
                                      topInset: topInset,
                                      feedSource: settings.isMixingFeeds(for: .onePost) ? store.source(of: item) : nil,
                                      flowAutoscroll: settings.flowAutoscroll,
                                      openLightbox: { media, index in
                                          lightboxStart = index
                                          lightbox = media
                                      },
                                      openComments: { post in
                                          commentsFor = post
                                      },
                                      onFlowAdvance: {
                                          Task { await advanceFlowAfterGestures() }
                                      },
                                      leave: leave)
                        .containerRelativeFrame([.horizontal, .vertical])
                        .id(item.id)
                }
            }
            .scrollTargetLayout()
        }
        .scrollTargetBehavior(.paging)
        .scrollPosition(id: $currentId)
        // Reading comments, not paging: the post above them stays put.
        .scrollDisabled(commentsFor != nil)
        .scrollIndicators(.hidden)
        .ignoresSafeArea()
        // Pull down on the first post for a fresh feed, same as the masonry pane —
        // and hide anything already read, matching Home.
        .refreshable { await store.refresh(hidingRead: true) }
        .overlay {
            if items.isEmpty {
                ContentUnavailableView("Nothing to show", systemImage: "rectangle.portrait")
                    .allowsHitTesting(false) // Let the underlying pager receive pull-to-refresh.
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
        .accessibilityLabel("Close Flow")
    }

    /// Image counter and the post's menu, the way X keeps "···" opposite the back button.
    @ViewBuilder
    private var topTrailingChrome: some View {
        HStack(spacing: 8) {
            if let media = current.flatMap(PostMedia.from), media.items.count > 1 {
                Text("\(OnePostImages.shared.position(for: current?.uri) + 1)/\(media.items.count)")
                    .font(.caption2.weight(.semibold))
                    .padding(.horizontal, 9)
                    .padding(.vertical, 5)
                    .background(.ultraThinMaterial, in: Capsule())
            }
            if let post = current {
                Menu {
                    PostContextMenu(post: post)
                    if PostMedia.from(post)?.isVideo == true {
                        Divider()
                        VideoSaveMenu(post: post, toast: $saveToast)
                    }
                } label: {
                    Image(systemName: "ellipsis")
                        .font(.system(size: 15, weight: .semibold))
                        .frame(width: 40, height: 40)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .foregroundStyle(.white)
                .glassEffect(.regular.interactive(), in: .circle)
                .accessibilityLabel("More")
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

/// A single full-screen post: media centred on a blurred backdrop, or the text on its own.
private struct ImmersivePostPage: View {
    let item: FeedViewPost
    /// True only for the post currently on screen *and* while Flow is the visible pane —
    /// neighbors in the lazy pager must not spin up players, network, or autoscroll timers.
    let isActive: Bool
    /// The pane's bottom safe area — the pager ignores it, the control bar does not.
    let bottomInset: CGFloat
    /// The comments are open on this post: it shrinks into the top of the screen, whole, and its
    /// caption and buttons step aside.
    var compact = false
    /// The post's height while compact, and the notch it sits below.
    var compactMediaHeight: CGFloat = 0
    var topInset: CGFloat = 0
    /// Which feed in Home's mix this post came from; nil outside a mix.
    var feedSource: FeedSource? = nil
    /// Flow autoscroll is on: videos play once then advance; stills dwell then advance.
    var flowAutoscroll = false
    let openLightbox: (PostMedia, Int) -> Void
    let openComments: (PostView) -> Void
    var onFlowAdvance: () -> Void = {}
    /// Leaves the pane, optionally pushing a destination on the Home stack.
    let leave: (Destination?) -> Void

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
    @State private var keyboard = KeyboardBackdrop()

    /// How long Flow holds on an image or text post before autoscroll moves on.
    private static let stillDwell: Duration = .seconds(4)

    /// Stacked up from the bottom bar (which `bottomInset` already includes): the video's
    /// control bar first, then the author, caption and action pills above it.
    private static let gap: CGFloat = 8
    /// The player paints its black backing down to the top of the bottom bar.
    private var playerInset: CGFloat { bottomInset }
    /// Where the caption block starts from — clear of the video's control bar when there is one.
    private var overlayBottom: CGFloat {
        playerInset + Self.gap + (showingPlayer ? MinimalVideoPlayer.barHeight : 0)
    }

    private var post: PostView { item.post }
    private var media: PostMedia? { PostMedia.from(post) }
    private var blurred: Bool { settings.nsfw == .blurred && ContentLabels.isNsfw(post) && !revealed }
    /// A live player owns this page's taps: the controls have to answer immediately, and a
    /// pending double tap would hold the first one back.
    private var showingPlayer: Bool {
        isActive && !blurred && media?.items.first?.isVideo == true
            && media?.items.first?.playlistURL != nil
    }

    var body: some View {
        GeometryReader { geo in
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
                .frame(height: compact ? compactMediaHeight : geo.size.height)
                .padding(.top, compact ? topInset : 0)
                .frame(maxHeight: .infinity, alignment: .top)

                Group {
                    scrim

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
                        if let feedSource { feedTag(feedSource) }
                        authorRow
                        caption
                        actionBar
                    }
                    .padding(.horizontal, 14)
                    .padding(.bottom, overlayBottom)
                }
                .opacity(compact ? 0 : 1)
                .allowsHitTesting(!compact)
            }
        }
        .clipped()
        .doubleTapToLike(post, heartSize: 96, enabled: !blurred && !showingPlayer)
        .task(id: "\(post.uri)-\(isActive)-\(session.activeDid ?? "")") {
            guard isActive, session.isLoggedIn else {
                friendBubbles = []
                return
            }
            friendBubbles = await FriendEngagements.load(for: post, session: session)
        }
        .task(id: "\(post.uri)-\(isActive)-\(flowAutoscroll)-\(compact)-\(revealed)-\(replyToFriend?.id ?? "")") {
            await runStillsAutoscroll()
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
                FriendBubbleReplyBar(friend: friend, post: post,
                                     onOpenProfile: {
                                         pendingBubbleProfile = friend.profile.did
                                         closeBubbleReply()
                                     },
                                     onClose: closeBubbleReply,
                                     onSent: {})
                    .padding(.bottom, keyboard.height > 0 ? keyboard.height : bottomInset)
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
        guard flowAutoscroll, isActive, !compact, replyToFriend == nil, !blurred else { return }
        let isVideo = media?.items.first?.isVideo == true && media?.items.first?.playlistURL != nil
        if isVideo { return }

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
    private var caption: some View {
        if !post.text.isEmpty, PostMedia.from(post) != nil {
            // Rich text, so mentions, links and tags in a caption are tappable like anywhere else.
            PostTextView(text: post.text, facets: post.record?.facets,
                         lineLimit: expandedCaption ? 12 : 3, font: .footnote, sourcePost: post,
                         translationID: post.uri, translationLangs: post.record?.langs)
                .foregroundStyle(.white)
                .shadow(radius: 4)
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
                .onTapGesture { withAnimation(.snappy) { expandedCaption.toggle() } }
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
            guard session.isLoggedIn else { leave(nil); router.showingLogin = true; return }
            Task { await interactions.toggleFollow(profile: author, session: session) }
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

    /// Comment · repost · quotes · like left-aligned; bookmark · share on the trailing edge.
    /// Comment opens the sheet with the full text and replies — no inline reply field here.
    private var actionBar: some View {
        PostActionCluster(post: post, onReply: { openComments(post) },
                          beforeLogin: { leave(nil) }, pills: true)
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

                if first.isVideo, isActive, !blurred, let playlist = first.playlistURL {
                    // Videos are the thing you came to watch here, so they get the full
                    // player: scrub, speed, mute, full screen. It takes the whole page
                    // and pins its control bar along the bottom of the screen, with the
                    // caption and pills lifted clear of it. No tap-to-lightbox over the
                    // picture — that tap belongs to the controls.
                    MinimalVideoPlayer(url: playlist, aspect: first.aspect,
                                       post: post, posterURL: first.thumbURL,
                                       bottomInset: compact ? 0 : playerInset, fillsHeight: true,
                                       // Safe area + feed-picker pad (6) + height (40) + gap.
                                       boostTopInset: topInset + 56,
                                       showsStageControls: false,
                                       loops: !flowAutoscroll,
                                       onEnded: flowAutoscroll ? onFlowAdvance : nil,
                                       exitFlow: { leave(nil) })
                        .frame(width: geo.size.width, height: geo.size.height)
                } else if media.items.count > 1, !first.isVideo {
                    OnePostCarousel(postUri: post.uri, items: media.items, size: geo.size,
                                    blurred: blurred) { index in
                        if !blurred { openLightbox(media, index) }
                    }
                } else {
                    Group {
                        if first.isVideo {
                            CachedImage(url: first.thumbURL, targetWidth: geo.size.width)
                        } else {
                            ZStack {
                                // The feed already decoded this thumbnail, so the post is on
                                // screen the instant you arrive; the full size fades in over it.
                                CachedImage(url: first.thumbURL, targetWidth: geo.size.width,
                                            contentMode: .fit)
                                CachedImage(url: first.fullURL ?? first.thumbURL,
                                            targetWidth: geo.size.width * 2, contentMode: .fit,
                                            showsPlaceholder: false)
                            }
                        }
                    }
                    .frame(width: min(geo.size.width, height * aspect), height: height)
                    .blur(radius: blurred ? 40 : 0)
                    .onTapGesture { if !blurred { openLightbox(media, 0) } }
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
            if !post.text.isEmpty {
                PostTextView(text: post.text, facets: post.record?.facets,
                             lineLimit: post.embed?.quotedRecord == nil ? 14 : 6,
                             font: .title3, sourcePost: post,
                             translationID: post.uri, translationLangs: post.record?.langs)
                    .foregroundStyle(.white)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            if let quoted = post.embed?.quotedRecord {
                QuotedPostCard(record: quoted)
            } else if let external = post.embed?.external {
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

    private var positions: [String: Int] = [:]

    func position(for uri: String?) -> Int {
        uri.flatMap { positions[$0] } ?? 0
    }

    func set(_ position: Int, for uri: String) {
        positions[uri] = position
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
    let openLightbox: (Int) -> Void

    @State private var position: Int?
    @State private var images = OnePostImages.shared

    var body: some View {
        ScrollView(.horizontal) {
            LazyHStack(spacing: 0) {
                ForEach(Array(items.enumerated()), id: \.offset) { index, item in
                    let aspect = max(0.35, min(item.aspect, 3))
                    let height = min(size.width / aspect, size.height)
                    ZStack {
                        CachedImage(url: item.thumbURL, targetWidth: size.width, contentMode: .fit)
                        CachedImage(url: item.fullURL ?? item.thumbURL, targetWidth: size.width * 2,
                                    contentMode: .fit, showsPlaceholder: false)
                    }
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

/// Lets a swipe heading out past the carousel's first or last image leave the carousel.
///
/// A nested scroll view keeps every swipe it could scroll, even at its own end, so the Home
/// pager behind it never hears about one. The old watcher *began* at the edges and ate the
/// gesture; this instead stops the carousel's own pan from beginning, so UIKit hands the
/// swipe to the pager (back to the feed) or to the profile push.
private struct CarouselEdgeHandoff: UIViewRepresentable {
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
final class CarouselEdgeCoordinator: NSObject {
    var index = 0 {
        didSet { chain?.index = index }
    }
    var count = 1 {
        didSet { chain?.count = count }
    }

    /// Held strongly: a gesture recognizer's delegate is weak.
    private var chain: CarouselPanGate?
    private weak var scroll: UIScrollView?

    func install(from probe: UIView) {
        if let chain {
            chain.index = index
            chain.count = count
            return
        }
        var ancestor = probe.superview
        while let view = ancestor, !(view is UIScrollView) { ancestor = view.superview }
        guard let scroll = ancestor as? UIScrollView else { return }
        scroll.bounces = false
        scroll.alwaysBounceHorizontal = false
        let gate = CarouselPanGate()
        gate.original = scroll.panGestureRecognizer.delegate
        gate.index = index
        gate.count = count
        scroll.panGestureRecognizer.delegate = gate
        chain = gate
        self.scroll = scroll
    }

    func remove() {
        if let scroll, let chain, scroll.panGestureRecognizer.delegate === chain {
            scroll.panGestureRecognizer.delegate = chain.original
        }
        chain = nil
        scroll = nil
    }
}

/// Forwards SwiftUI's pan delegate, except at an outward edge — then the pan never
/// begins, and the swipe belongs to whatever is behind the carousel.
final class CarouselPanGate: NSObject, UIGestureRecognizerDelegate {
    weak var original: UIGestureRecognizerDelegate?
    var index = 0
    var count = 1

    func gestureRecognizerShouldBegin(_ gesture: UIGestureRecognizer) -> Bool {
        if let pan = gesture as? UIPanGestureRecognizer, let view = pan.view {
            let velocity = pan.velocity(in: view)
            if abs(velocity.x) > abs(velocity.y) {
                let scroll = view as? UIScrollView
                let offset = scroll?.contentOffset.x ?? 0
                let width = view.bounds.width
                let content = scroll?.contentSize.width ?? 0
                let atStart = index <= 0 || offset <= 8
                let atEnd = index >= count - 1 || offset >= max(0, content - width - 8)
                if velocity.x > 0 && atStart { return false }
                if velocity.x < 0 && atEnd { return false }
            }
        }
        return original?.gestureRecognizerShouldBegin?(gesture) ?? true
    }

    func gestureRecognizer(_ g: UIGestureRecognizer,
                           shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
        original?.gestureRecognizer?(g, shouldRecognizeSimultaneouslyWith: other) ?? false
    }

    func gestureRecognizer(_ g: UIGestureRecognizer,
                           shouldRequireFailureOf other: UIGestureRecognizer) -> Bool {
        original?.gestureRecognizer?(g, shouldRequireFailureOf: other) ?? false
    }

    func gestureRecognizer(_ g: UIGestureRecognizer,
                           shouldBeRequiredToFailBy other: UIGestureRecognizer) -> Bool {
        original?.gestureRecognizer?(g, shouldBeRequiredToFailBy: other) ?? false
    }

    func gestureRecognizer(_ g: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        original?.gestureRecognizer?(g, shouldReceive: touch) ?? true
    }
}

/// One-post mode's extra save actions: the current frame, the whole video, each with or
/// without the author's @ burned in. Pause first if you want a specific frame.
private struct VideoSaveMenu: View {
    let post: PostView
    @Binding var toast: String?

    var body: some View {
        Button {
            Task { await saveFrame(withHandle: false) }
        } label: {
            Label("Save frame", systemImage: "camera.viewfinder")
        }
        Button {
            Task { await saveFrame(withHandle: true) }
        } label: {
            Label("Save frame with @\(post.author.handle)", systemImage: "person.crop.rectangle")
        }
        Button {
            Task { await saveVideo(withHandle: false) }
        } label: {
            Label("Download video", systemImage: "square.and.arrow.down")
        }
        Button {
            Task { await saveVideo(withHandle: true) }
        } label: {
            Label("Download video with @\(post.author.handle)", systemImage: "square.and.arrow.down.on.square")
        }
    }

    private func saveFrame(withHandle: Bool) async {
        // Pause so the playhead (and pixel buffer) settle on the frame the reader wanted.
        ActiveVideo.shared.playback?.pause()
        try? await Task.sleep(for: .milliseconds(50))
        guard let image = await ActiveVideo.shared.playback?.currentFrame() else {
            show("Couldn't capture that frame.")
            return
        }
        let output = withHandle ? MediaSave.watermark(image, handle: post.author.handle) : image
        do {
            try await MediaSave.save(image: output)
            show("Saved to Photos")
        } catch {
            show("Couldn't save that frame.")
        }
    }

    private func saveVideo(withHandle: Bool) async {
        guard let url = ActiveVideo.shared.url ?? PostMedia.from(post)?.items.first?.playlistURL else {
            show("Couldn't download that video.")
            return
        }
        show("Saving video…")
        do {
            try await MediaSave.saveVideo(url: url, handle: withHandle ? post.author.handle : nil)
            show("Saved to Photos")
        } catch {
            show("Couldn't save this video.")
        }
    }

    private func show(_ message: String) {
        withAnimation(.snappy) { toast = message }
        Task {
            try? await Task.sleep(for: .seconds(1.8))
            withAnimation(.snappy) { if toast == message { toast = nil } }
        }
    }
}
