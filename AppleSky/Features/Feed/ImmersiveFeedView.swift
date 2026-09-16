import UIKit
import SwiftUI

/// The right pane of `HomePager` (swipe left from the feed): one post at a time, full
/// screen, swipe down for the next (TikTok-style paging).
///
/// It borrows the feed's own `FeedStore`, so the posts, filters and pagination are exactly
/// the ones in the middle pane — swiping back lands on the same feed, and paging here keeps
/// loading the same source.
///
/// The pager runs edge to edge under the notch. Only the back button and the post menu are
/// fixed to the screen corners; the caption, author row and action buttons belong to each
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

    @Environment(SessionStore.self) private var session
    @Environment(AppSettings.self) private var settings
    @Environment(Router.self) private var router
    @State private var interactions = InteractionStore.shared
    @State private var commentsFor: PostView?
    @State private var lightbox: PostMedia?
    /// Which image the lightbox opens on — the one you were looking at.
    @State private var lightboxStart = 0

    private var items: [FeedViewPost] {
        store.items.filter { !interactions.isHidden($0.post.uri) }
    }

    private var current: PostView? {
        items.first { $0.id == currentId }?.post ?? items.first?.post
    }

    var body: some View {
        GeometryReader { geo in
            let screenHeight = geo.size.height + geo.safeAreaInsets.top + geo.safeAreaInsets.bottom
            // With the comments open, the post keeps the top of the screen at this height.
            let compactMediaHeight = screenHeight * 0.36
            ZStack(alignment: .bottom) {
                // The pager ignores the safe area so the picture runs to the screen edge; the
                // page adds the home indicator back itself.
                pager(bottomInset: geo.safeAreaInsets.bottom, topInset: geo.safeAreaInsets.top,
                      compactMediaHeight: compactMediaHeight)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)

                if commentsFor != nil {
                    // Tapping the shrunken post closes the comments, as it does on Instagram.
                    Color.clear
                        .contentShape(Rectangle())
                        .frame(height: geo.safeAreaInsets.top + compactMediaHeight)
                        .frame(maxHeight: .infinity, alignment: .top)
                        .ignoresSafeArea(edges: .top)
                        .onTapGesture { closeComments() }
                        .accessibilityLabel("Close comments")
                        .accessibilityAddTraits(.isButton)
                }

                if let post = commentsFor {
                    OnePostCommentsPanel(post: post, close: closeComments)
                        .frame(height: screenHeight - geo.safeAreaInsets.top - compactMediaHeight - 8)
                        .ignoresSafeArea(edges: .bottom)
                        .transition(.move(edge: .bottom))
                }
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
        // Dark only inside this pane — `preferredColorScheme` would repaint the whole app.
        .environment(\.colorScheme, .dark)
        .onChange(of: commentsFor == nil) { _, closed in commentsOpen = !closed }
        // Home closes the comments when it moves away from this pane.
        .onChange(of: commentsOpen) { _, open in
            if !open, commentsFor != nil { closeComments() }
        }
        .fullScreenCover(item: $lightbox) { MediaLightbox(media: $0, startIndex: lightboxStart) }
        .onChange(of: currentId) { _, new in
            guard let new, let idx = items.firstIndex(where: { $0.id == new }) else { return }
            settings.markSeen(items[idx].post.uri)
            if idx >= items.count - 3 { Task { await store.loadMore() } }
        }
    }

    /// Opening and closing the comments share one curve: the post shrinks as the panel rises and
    /// grows back as it falls, with no overshoot at either end.
    private static let commentsMotion = Animation.smooth(duration: 0.35)

    private func closeComments() {
        withAnimation(Self.commentsMotion) { commentsFor = nil }
    }

    // MARK: Pager

    /// `bottomInset` is the pane's safe area — the pager itself ignores it, so a video's
    /// control bar has to paint its own black down to the bottom of the screen.
    private func pager(bottomInset: CGFloat, topInset: CGFloat, compactMediaHeight: CGFloat) -> some View {
        ScrollView(.vertical) {
            LazyVStack(spacing: 0) {
                ForEach(items) { item in
                    ImmersivePostPage(item: item, isActive: isActive,
                                      bottomInset: bottomInset,
                                      compact: commentsFor?.uri == item.post.uri,
                                      compactMediaHeight: compactMediaHeight,
                                      topInset: topInset,
                                      openLightbox: { media, index in
                                          lightboxStart = index
                                          lightbox = media
                                      },
                                      openComments: { post in
                                          withAnimation(Self.commentsMotion) { commentsFor = post }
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
        // Pull down on the first post for a fresh feed, same as the masonry pane.
        .refreshable { await store.refresh() }
        .overlay {
            if items.isEmpty {
                ContentUnavailableView("Nothing to show", systemImage: "rectangle.portrait")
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
        .accessibilityLabel("Close one post view")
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

    /// Leaves this pane — optionally pushing a destination on the Home stack.
    private func leave(to destination: Destination?) {
        close()
        if let destination { router.push(destination) }
    }
}

/// A single full-screen post: media centred on a blurred backdrop, or the text on its own.
private struct ImmersivePostPage: View {
    let item: FeedViewPost
    /// Video only runs while this pane is the one you're looking at.
    let isActive: Bool
    /// The pane's bottom safe area — the pager ignores it, the control bar does not.
    let bottomInset: CGFloat
    /// The comments are open on this post: it shrinks into the top of the screen, whole, and its
    /// caption and buttons step aside.
    var compact = false
    /// The post's height while compact, and the notch it sits below.
    var compactMediaHeight: CGFloat = 0
    var topInset: CGFloat = 0
    let openLightbox: (PostMedia, Int) -> Void
    let openComments: (PostView) -> Void
    /// Leaves the pane, optionally pushing a destination on the Home stack.
    let leave: (Destination?) -> Void

    @Environment(SessionStore.self) private var session
    @Environment(AppSettings.self) private var settings
    @Environment(Router.self) private var router
    @State private var interactions = InteractionStore.shared
    @State private var revealed = false
    @State private var expandedCaption = false

    /// Stacked up from the bottom bar (which `bottomInset` already includes): the video's
    /// control bar first, then the author and the post's text on the left, with the post's
    /// actions in a column down the right, TikTok-style.
    private static let gap: CGFloat = 8
    /// Room the action column takes from the caption and the author row.
    private static let railWidth: CGFloat = 56
    /// The player paints its black backing down to the top of the bottom bar.
    private var playerInset: CGFloat { bottomInset }
    /// Where the author row and the action column both start from — clear of the video's
    /// control bar when there is one.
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

                    // Who posted first, then what they wrote.
                    VStack(alignment: .leading, spacing: 8) {
                        authorRow
                        caption
                    }
                    .padding(.leading, 14)
                    .padding(.trailing, 14 + Self.railWidth)
                    .padding(.bottom, overlayBottom)

                    actionBar
                        .frame(maxWidth: .infinity, alignment: .trailing)
                        .padding(.trailing, 6)
                        .padding(.bottom, overlayBottom)
                }
                .opacity(compact ? 0 : 1)
                .allowsHitTesting(!compact)
            }
        }
        .clipped()
        .doubleTapToLike(post, heartSize: 96, enabled: !showingPlayer && !blurred)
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

    /// Author on the left, Follow on the right — the row above the actions.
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

            if post.author.did != session.activeDid {
                followButton(post.author)
            }
        }
        .foregroundStyle(.white)
        .shadow(radius: 4)
    }

    private func followButton(_ author: ProfileViewBasic) -> some View {
        let following = interactions.followUri(for: author) != nil
        return Button {
            guard session.isLoggedIn else { leave(nil); router.showingLogin = true; return }
            Task { await interactions.toggleFollow(profile: author, session: session) }
        } label: {
            Text(following ? "Following" : "Follow")
                .font(.footnote.weight(.semibold))
                .padding(.horizontal, 14)
                .frame(height: 32)
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .foregroundStyle(following ? .white : .black)
        .background(following ? AnyShapeStyle(.ultraThinMaterial) : AnyShapeStyle(.white), in: .capsule)
        .accessibilityLabel(following ? "Following \(author.handle)" : "Follow \(author.handle)")
    }

    /// The post's actions, down the right-hand side.
    private var actionBar: some View {
        PostActionCluster(post: post, onReply: { openComments(post) },
                          beforeLogin: { leave(nil) }, vertical: true)
    }

    @ViewBuilder
    private func mediaLayer(_ media: PostMedia) -> some View {
        GeometryReader { geo in
            let first = media.items[0]
            let aspect = max(0.35, min(first.aspect, 3))
            let height = min(geo.size.width / aspect, geo.size.height)
            ZStack {
                // Blurred fill behind the letterbox so art never sits on flat black.
                CachedImage(url: first.thumbURL ?? first.fullURL, targetWidth: 80)
                    .frame(width: geo.size.width, height: geo.size.height)
                    .clipped()
                    .blur(radius: 40)
                    .opacity(0.5)

                if first.isVideo, isActive, !blurred, let playlist = first.playlistURL {
                    // Videos are the thing you came to watch here, so they get the full
                    // player: scrub, speed, mute, PiP, full screen. It takes the whole page
                    // and pins its control bar along the bottom of the screen, with the
                    // caption and rail lifted clear of it. No tap-to-lightbox over the
                    // picture — that tap belongs to the controls.
                    MinimalVideoPlayer(url: playlist, aspect: first.aspect,
                                       post: post, posterURL: first.thumbURL,
                                       bottomInset: compact ? 0 : playerInset, fillsHeight: true)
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
                        VStack(spacing: 6) {
                            Image(systemName: "eye.slash").font(.title2)
                            Text("Sensitive content").font(.footnote)
                            Text("Tap to reveal").font(.caption2).foregroundStyle(.white.opacity(0.7))
                        }
                        .foregroundStyle(.white)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
            .frame(width: geo.size.width, height: geo.size.height)
        }
    }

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
        .scrollIndicators(.hidden)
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
        .blur(radius: blurred ? 40 : 0)
        .onAppear {
            // Coming back to a post lands on the image you left it on.
            if position == nil { position = images.position(for: postUri) }
        }
        .onChange(of: position) { _, new in images.set(new ?? 0, for: postUri) }
    }
}

/// Lets a swipe heading out past the carousel's first or last image leave the carousel.
///
/// A scroll view nested inside another keeps every swipe it could scroll, even at its own end,
/// so the Home pager behind it never hears about one. This adds a watcher to the carousel's own
/// scroll view that only begins for a swipe at an end heading outward, and makes the carousel's
/// pan wait for it: when it begins, the carousel's pan gives up and UIKit passes the swipe on to
/// the scroll view behind — or to the swipe that opens the author.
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

    private weak var watcher: UIPanGestureRecognizer?

    func install(from probe: UIView) {
        guard watcher == nil else { return }
        var ancestor = probe.superview
        while let view = ancestor, !(view is UIScrollView) { ancestor = view.superview }
        guard let scroll = ancestor as? UIScrollView else { return }
        // No rubber-band at the ends: past them, the swipe belongs to something else.
        scroll.bounces = false
        let pan = UIPanGestureRecognizer(target: self, action: #selector(ignore))
        pan.delegate = self
        pan.cancelsTouchesInView = false
        pan.delaysTouchesBegan = false
        pan.delaysTouchesEnded = false
        scroll.addGestureRecognizer(pan)
        scroll.panGestureRecognizer.require(toFail: pan)
        watcher = pan
    }

    func remove() {
        if let watcher { watcher.view?.removeGestureRecognizer(watcher) }
        watcher = nil
    }

    @objc private func ignore() {}

    func gestureRecognizerShouldBegin(_ gesture: UIGestureRecognizer) -> Bool {
        guard let pan = gesture as? UIPanGestureRecognizer, let view = pan.view else { return false }
        let velocity = pan.velocity(in: view)
        guard abs(velocity.x) > abs(velocity.y) else { return false }
        return (velocity.x > 0 && index <= 0) || (velocity.x < 0 && index >= count - 1)
    }

    func gestureRecognizer(_ gesture: UIGestureRecognizer,
                           shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
        // It only watches; whatever takes the swipe next runs alongside it.
        true
    }
}

/// One-post mode's comments, Instagram-style: the post shrinks into the top of the screen and
/// this panel rises under it with the comments, the reply field and — at the very bottom — a
/// row of quick emoji. Drag the grabber down, tap the close button, or tap the post to close.
private struct OnePostCommentsPanel: View {
    let post: PostView
    let close: () -> Void

    /// Downward drag of the grabber; the panel follows the finger.
    @State private var drag: CGFloat = 0

    var body: some View {
        VStack(spacing: 0) {
            header
            PostDetailScreen(uri: post.uri, compactHeader: post, commentsOnly: true)
        }
        .background {
            UnevenRoundedRectangle(topLeadingRadius: 18, topTrailingRadius: 18)
                .fill(Color(white: 0.11))
                .ignoresSafeArea(edges: .bottom)
        }
        .offset(y: drag)
    }

    private var header: some View {
        VStack(spacing: 6) {
            Capsule()
                .fill(.white.opacity(0.35))
                .frame(width: 36, height: 5)
                .padding(.top, 8)
            ZStack {
                Text("Comments")
                    .font(.subheadline.weight(.semibold))
                HStack {
                    Spacer()
                    Button(action: close) {
                        Image(systemName: "xmark")
                            .font(.subheadline.weight(.semibold))
                            .frame(width: 36, height: 32)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Close comments")
                }
            }
            .padding(.horizontal, 10)
        }
        .padding(.bottom, 4)
        .frame(maxWidth: .infinity)
        .contentShape(Rectangle())
        .gesture(dragToClose)
    }

    private var dragToClose: some Gesture {
        DragGesture()
            .onChanged { value in drag = max(value.translation.height, 0) }
            .onEnded { value in
                let fling = value.predictedEndLocation.y - value.location.y
                if drag > 100 || fling > 180 {
                    close()
                    drag = 0
                } else {
                    withAnimation(.smooth(duration: 0.25)) { drag = 0 }
                }
            }
    }
}
