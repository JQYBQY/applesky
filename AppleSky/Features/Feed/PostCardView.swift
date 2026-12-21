import SwiftUI

/// The first image fixes the album viewport. Every slide fits, including panoramas.
enum ArtFeedLayout {
    static func height(width: CGFloat, aspect: Double) -> CGFloat {
        let ratio = aspect.isFinite && aspect > 0 ? aspect : 1
        return min(width * 1.5, width / CGFloat(min(ratio, 2.6)))
    }

    static func page(_ requested: Int, count: Int) -> Int {
        min(max(0, requested), max(0, count - 1))
    }

    static func dots(page: Int, count: Int) -> Range<Int> {
        let length = min(7, max(0, count))
        let start = max(0, min(page - length / 2, count - length))
        return start..<(start + length)
    }
}

/// Keep the handle visible when the time and post actions leave little room.
struct FeedAuthorLabel: View {
    let author: ProfileViewBasic
    let badgeSize: CGFloat

    var body: some View {
        let name = AuthorNameView(author: author, font: .subheadline.weight(.semibold), badgeSize: badgeSize)
        let username = "@\(author.handle)"
        if author.handle.isEmpty || author.name.caseInsensitiveCompare(username) == .orderedSame {
            name
        } else {
            let handle = Text(verbatim: username)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .firstTextBaseline, spacing: 4) {
                    name
                    handle
                }
                VStack(alignment: .leading, spacing: 1) {
                    name
                    handle
                }
            }
        }
    }
}

/// One masonry cell: media first, then (depending on card mode) text and author.
/// One-column mode puts identity and text above the media in a full-width row.
struct PostCardView: View {
    let item: FeedViewPost
    let width: CGFloat
    /// On-screen tracking, so the pager knows which card one-post mode should open on.
    var visible: VisibleCards? = nil
    /// The feed in Home's mix this post came from; nil when there's no mix to tell apart.
    var feedSource: FeedSource? = nil
    /// Home's grid dims posts you've scrolled past. Profiles and other grids don't.
    var tracksRead = false
    /// A profile sliding into view must not take playback from the post under the finger.
    var profilePreview = false
    /// Share Home's palette without enabling Home's read tracking.
    var profileCard = false

    /// Media is stacked with no gap — a multi-image post shouldn't show the card through
    /// the cracks between pictures.
    fileprivate static let mediaSpacing: CGFloat = 0
    /// One-column list: avatar in its own column, content (text, then media) to the right.
    fileprivate static let listAvatar: CGFloat = 44
    fileprivate static let listAvatarGap: CGFloat = 10
    fileprivate static let listHPad: CGFloat = 16
    fileprivate static let listMediaRadius: CGFloat = 12

    static func mediaWidth(column: CGFloat, mode: CardViewMode) -> CGFloat {
        guard mode == .oneColumn, column >= 280 else { return column }
        return max(80, column - listHPad * 2 - listAvatar - listAvatarGap)
    }

    fileprivate static func height(aspect: Double, width: CGFloat) -> CGFloat {
        width / max(0.4, min(aspect, 2.5))
    }

    /// Scale only the text portion of masonry cards. Use the same environment
    /// value that invalidates the packing cache, including per-view overrides.
    static func textScale(for size: DynamicTypeSize) -> CGFloat {
        switch size {
        case .xSmall, .small: 0.9
        case .medium, .large: 1
        case .xLarge: 1.12
        case .xxLarge: 1.24
        case .xxxLarge: 1.38
        case .accessibility1: 1.7
        case .accessibility2: 2.0
        case .accessibility3: 2.4
        case .accessibility4: 2.8
        case .accessibility5: 3.2
        @unknown default: 1
        }
    }

    /// Single-column views bypass balancing altogether.
    static func estimatedHeight(item: FeedViewPost, width: CGFloat, cardView: CardViewMode,
                                textOnly: Bool, textScale: CGFloat) -> CGFloat {
        var h: CGFloat = 0
        let media = textOnly ? nil : PostMedia.source(item.post.embed)
        if let media {
            h += media.sumHeights { height(aspect: $0, width: width) }
            h += CGFloat(max(0, media.count - 1)) * mediaSpacing
        }
        if cardView != .artOnly {
            if item.post.record?.reply != nil || item.reply != nil { h += 20 * textScale }
            let textLen = min(item.post.text.count, 200)
            if textLen > 0 || media == nil {
                h += (CGFloat(textLen) / 2 + 16) * textScale
            }
            if let quote = item.post.embed?.quotedRecord {
                h += 64 * textScale
                if !textOnly, quote.embeds?.contains(where: { PostMedia.source($0) != nil }) == true { h += width * 0.5 }
                if quote.nestedQuote != nil { h += 56 * textScale }
            }
            h += (cardView.isFull ? 76 : 34) * textScale
        }
        return max(h, 60)
    }

    /// Alt text when the poster wrote some; otherwise say so plainly rather than implying
    /// a description exists.
    static func imageLabel(_ alt: String?, index: Int, of count: Int) -> String {
        let position = count > 1 ? "Image \(index + 1) of \(count)" : "Image"
        guard let alt, !alt.trimmingCharacters(in: .whitespaces).isEmpty else {
            return "\(position), no description"
        }
        return count > 1 ? "\(position): \(alt)" : alt
    }

    var body: some View {
        RenderedPostCard(item: InteractionStore.shared.currentRow(item), width: width,
                         visible: visible, feedSource: feedSource, tracksRead: tracksRead,
                         profilePreview: profilePreview, profileCard: profileCard)
    }
}

private struct RenderedPostCard: View {
    let item: FeedViewPost
    let width: CGFloat
    let visible: VisibleCards?
    let feedSource: FeedSource?
    let tracksRead: Bool
    let profilePreview: Bool
    let profileCard: Bool

    @Environment(SessionStore.self) private var session
    @Environment(\.profileVideos) private var profileVideos
    @Environment(AppSettings.self) private var settings
    @Environment(Router.self) private var router
    @State private var interactions = InteractionStore.shared
    @State private var revealed = false
    /// Was on screen at some point; scrolling it off again is reading it.
    @State private var wasOnScreen = false
    /// Freeze the shade while opening a post. History still updates immediately.
    @State private var readBeforeOpen: Bool?
    @State private var lightbox: LightboxSelection?
    @State private var zoomFrame = PostZoomFrame()
    @Environment(\.zoomNamespace) private var cardNamespace
    @Namespace private var videoZoom
    @State private var commentsFor: PostView?
    @State private var artPage: Int? = 0
    private var usesArtLayout: Bool { settings.cardView == .artOnly }

    private var post: PostView { item.post }
    @State private var mediaCache = PostMediaCache()
    private var media: PostMedia? { settings.textOnly ? nil : mediaCache.media(for: post) }
    private var displayedText: String { post.displayText(textOnly: settings.textOnly) }
    private var isNsfw: Bool { ContentLabels.isNsfw(post) }
    private var blurred: Bool { settings.nsfw == .blurred && isNsfw && !revealed }
    private var quoted: EmbedRecordView? { post.embed?.quotedRecord }
    @Environment(\.colorScheme) private var scheme
    /// Never apply opacity to an entire card, including its media and controls.
    private var cardFill: PostSurface {
        guard tracksRead || profileCard else { return .preview }
        return (readBeforeOpen ?? isRead) ? .readCard : .homePreview
    }
    private var isRead: Bool { tracksRead && settings.hasSeen(item.post.uri) }

    private var listContentWidth: CGFloat { PostCardView.mediaWidth(column: width, mode: .oneColumn) }

    /// One-column is a list only when the cell is actually full-width. A half-width
    /// search cell stays a masonry card so the row doesn't get squeezed in two.
    private var usesListLayout: Bool { settings.cardView == .oneColumn && width >= 280 }
    @Environment(\.loadedThreadRoots) private var threadRoots
    private var thread: FeedThreadContext? { item.threadContext(roots: threadRoots) }

    @ViewBuilder
    private var threadLink: some View {
        if let thread {
            Button {
                if let uri = thread.parentURI {
                    if let parent = item.reply?.parent?.asPostView, parent.uri == uri,
                       !settings.hidesAsNsfw(parent), !interactions.isHidden(uri),
                       MediaWindow.eligible(parent, allowSensitive: true) {
                        router.open(parent)
                    } else {
                        router.push(.post(uri: uri))
                    }
                } else { openPost() }
            } label: {
                FeedThreadLabel(context: thread)
            }
            .buttonStyle(.plain)
        }
    }

    @Environment(\.hasReplyBelow) private var hasReplyBelow

    /// What VoiceOver reads for the whole card, in the order a sighted reader takes it in.
    private func accessibilitySummary(_ state: InteractionStore.LikeState, thread: FeedThreadContext?) -> String {
        let post = self.post
        var parts: [String] = []
        if item.reason?.isRepost == true, let by = item.reason?.by { parts.append("Reposted by \(by.name)") }
        parts.append(post.author.name)
        if let thread { parts.append(thread.title) }
        if post.author.verification?.shows == true { parts.append("verified") }
        if !post.text.isEmpty { parts.append(post.text) }
        if let source = PostMedia.source(post.embed) {
            parts.append(source.accessibilityDescription)
        }
        let likes = state.likes
        if likes > 0 { parts.append("\(likes) likes") }
        if let replies = post.replyCount, replies > 0 { parts.append("\(replies) replies") }
        if let feedSource { parts.append("From \(feedSource.label)") }
        if state.liked { parts.append("Liked") }
        if isRead { parts.append("Read") }
        return parts.joined(separator: ". ")
    }

    var body: some View {
        if tracksRead || visible != nil {
            trackedCard
        } else {
            card
        }
    }

    private var trackedCard: some View {
        card
            // Properly on screen: you've looked at it, and one-post mode opens on it.
            .onScrollVisibilityChange(threshold: 0.6) { isVisible in
                if isVisible {
                    wasOnScreen = true
                    visible?.uris.insert(item.post.uri)
                } else {
                    visible?.uris.remove(item.post.uri)
                }
            }
            // Read only once it has left the screen altogether — a card still peeking over an edge
            // keeps its colour. Only Home keeps track.
            .onScrollVisibilityChange(threshold: 0.01) { isVisible in
                guard !isVisible, tracksRead else { return }
                readBeforeOpen = nil
                if wasOnScreen { markRead() }
            }
    }

    private var card: some View {
        VStack(spacing: 0) {
            Group {
                if usesArtLayout {
                    artRow
                } else if usesListLayout {
                    listRow
                } else {
                    // One reaction snapshot for the border, animation and VoiceOver.
                    let state = interactions.likeState(for: post)
                    let thread = self.thread
                    let label = cardLabel(isLiked: state.liked, thread: thread)
                    Group {
                        if let cardNamespace {
                            label.matchedTransitionSource(id: zoomFrame.cardID, in: cardNamespace) { source in
                                source.clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                            }
                        } else { label }
                    }
                        .contentShape(Rectangle())
                        .feedPostTap(post, enabled: !blurred, open: openPost)
                        .accessibilityIdentifier("feed-card")
                        .accessibilityElement(children: .contain)
                        .accessibilityAction(named: "Open post", openPost)
                        .accessibilityLabel(accessibilitySummary(state, thread: thread))
                        .accessibilityHint("Opens the post")
                        .accessibilityAddTraits(.isButton)
                        .contextMenu { GridPostActions(post: post) }
                }
            }
            .onAppear { if !profilePreview { interactions.matches.remember(post) } }
            if settings.cardView != .artOnly && item.reason?.isRepost != true {
                EarlierPostLink(post: post, compact: true)
            }
        }
        .background {
            if usesListLayout { Rectangle().fill(cardFill) }
        }
        .postZoomSource(zoomFrame)
        .sheet(item: $commentsFor) { PostCommentsSheet(post: $0) }
        .fullScreenCover(item: $lightbox) { selection in
            MediaLightbox(selection, post: post)
                .postVideoZoom(selection.media.isVideo, index: selection.index, in: videoZoom)
        }
    }

    private func markRead() {
        // Visibility changes only need the stable ID, never a reconciled post.
        wasOnScreen = false
        let uri = item.post.uri
        settings.markSeen(uri)
        ReadingLog.shared.post(item.post)
        session.viewedSubscription(uri)
    }

    private func openPost() {
        if tracksRead, readBeforeOpen == nil { readBeforeOpen = isRead }
        markRead()
        zoomFrame.capture(post.uri, direct: cardNamespace != nil && !usesListLayout && !usesArtLayout)
        router.open(post, videos: profileVideos)
    }

    private func openLightbox(start: Int = 0) {
        guard let media else { return }
        if blurred { revealed = true; return }
        if tracksRead, readBeforeOpen == nil { readBeforeOpen = isRead }
        markRead()
        lightbox = LightboxSelection(media, start: start)
    }

    private func openComments() {
        commentsFor = post
    }

    /// Masonry card: picture first, rounded chrome, author tucked under the media.
    private func cardLabel(isLiked: Bool, thread: FeedThreadContext?) -> some View {
        let media = self.media
        return VStack(alignment: .leading, spacing: 6) {
            if let media {
                mediaView(media)
            }

            if settings.cardView != .artOnly {
                if let thread {
                    FeedThreadLabel(context: thread)
                        .padding(.horizontal, 8)
                        .padding(.top, media == nil ? 8 : 0)
                }
                // Full always shows some of the words, even when the feed is filtered
                // to media — that's what this mode is for. Art Only is the picture
                // and nothing else.
                let displayedText = self.displayedText
                if !displayedText.isEmpty {
                    PostTextView(text: displayedText, facets: post.record?.facets,
                                 lineLimit: settings.textOnly ? nil : (media == nil ? 12 : 3), font: .footnote,
                                 sourcePost: post,
                                 translationID: profilePreview ? nil : post.uri, translationLangs: post.record?.langs)
                        .padding(.horizontal, 8)
                        .padding(.top, media == nil && thread == nil ? 8 : 0)
                }
                if settings.textOnly, displayedText.isEmpty, quoted == nil, let link = post.embed?.external {
                    ExternalLinkCard(external: link, sourcePost: post)
                        .padding(.horizontal, 8)
                }
                // The post it quotes, and the one that quotes, nested inside.
                if let quoted {
                    QuotedPostCard(record: quoted, compact: true)
                        .padding(.horizontal, 8)
                        .padding(.top, media == nil && thread == nil && post.text.isEmpty ? 8 : 0)
                }
                if post.editedAt != nil {
                    EditedIndicator(post: post).padding(.horizontal, 8)
                }
                // Who reposted it, above the original poster's row. The icon already says
                // "repost", so it's just their name — and tapping it opens their profile.
                if item.reason?.isRepost == true, settings.cardView.isFull, let by = item.reason?.by {
                    Button {
                        router.push(.profile(actor: by.did))
                    } label: {
                        Label(by.name, systemImage: "arrow.2.squarepath")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .padding(.horizontal, 8)
                    .accessibilityLabel("Reposted by \(by.name)")
                }
                footer
            }
        }
        .padding(.bottom, settings.cardView == .artOnly ? 0 : 8)
        .background {
            if settings.cardView != .artOnly { Rectangle().fill(cardFill) }
        }
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        // Liked: a pink outline around the whole card. Double tap to like, as before.
        .overlay {
            if isLiked {
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .strokeBorder(Color.pink, lineWidth: 2.5)
            }
        }
        .animation(.snappy(duration: 0.2), value: isLiked)
    }

    // Art keeps the canvas separate from its controls so swiping an album
    // never triggers the action row and double-taps only apply to the image.
    private var artRow: some View {
        VStack(alignment: .leading, spacing: 0) {
            artIdentity
            let media = self.media
            if let media, !media.items.isEmpty { artMedia(media) }
            artActions
            artCaption(hasMedia: media?.items.isEmpty == false)
            if (tracksRead || profileCard) && scheme == .dark {
                Rectangle().fill(PostSurface.homeBackdrop).frame(height: 4).padding(.top, 12)
            } else {
                Divider().padding(.top, 12)
            }
        }
        .frame(width: width, alignment: .leading)
        .background(tracksRead || profileCard || scheme == .light ? cardFill : PostSurface.card, ignoresSafeAreaEdges: [])
    }

    private var artIdentity: some View {
        HStack(spacing: 10) {
            Button { router.push(.profile(actor: post.author.did)) } label: {
                FollowableAvatar(author: post.author, size: 36)
            }
            .accessibilityLabel(post.author.name)
            VStack(alignment: .leading, spacing: 1) {
                Button { router.push(.profile(actor: post.author.did)) } label: {
                    FeedAuthorLabel(author: post.author, badgeSize: 13)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                }
                if item.reason?.isPin == true || item.reason?.isRepost == true {
                    listContext
                }
                if thread != nil {
                    threadLink
                } else if item.reason?.isPin != true, item.reason?.isRepost != true, let feedSource {
                    HStack(spacing: 4) {
                        FeedBadge(source: feedSource, size: 11)
                        Text(feedSource.label).font(.caption).lineLimit(1).foregroundStyle(.secondary)
                    }
                }
            }
            Spacer(minLength: 0)
            WatchButton(post: post)
        }
        .buttonStyle(.plain)
        .padding(.leading, 12).padding(.trailing, 4).padding(.vertical, 6)
    }

    @ViewBuilder
    private func artMedia(_ media: PostMedia) -> some View {
        let count = media.items.count
        let index = ArtFeedLayout.page(artPage ?? 0, count: count)
        let height = ArtFeedLayout.height(width: width, aspect: media.firstAspect)
        Group {
            if count == 1 {
                artSlide(media.items[0], index: 0, count: count, height: height)
            } else {
                ScrollView(.horizontal) {
                    LazyHStack(spacing: 0) {
                        ForEach(media.items.enumerated(), id: \.offset) { position, image in
                            artSlide(image, index: position, count: count, height: height).id(position)
                        }
                    }
                    .scrollTargetLayout()
                    .background(CarouselEdgeHandoff(index: index, count: count))
                }
                .scrollTargetBehavior(.paging)
                .scrollPosition(id: $artPage, anchor: .center)
                .scrollIndicators(.hidden)
            }
        }
        .frame(width: width, height: height)
        .blur(radius: blurred ? 28 : 0)
        .clipped()
        .allowsHitTesting(!blurred)
        .accessibilityHidden(blurred)
        .overlay(alignment: .topTrailing) {
            if count > 1 && !blurred {
                Text("\(index + 1)/\(count)")
                    .font(.caption.weight(.semibold).monospacedDigit())
                    .foregroundStyle(.white).padding(.horizontal, 9).padding(.vertical, 5)
                    .background(.black.opacity(0.60), in: Capsule()).padding(12)
                    .allowsHitTesting(false).accessibilityHidden(true)
            }
        }
        .overlay {
            if blurred {
                Button { revealed = true } label: {
                    BlurRevealLabel().frame(maxWidth: .infinity, maxHeight: .infinity).contentShape(Rectangle())
                }
                .buttonStyle(.plain).accessibilityLabel("Reveal sensitive media")
            }
        }
        if count > 1 && !blurred {
            HStack(spacing: 4) {
                ForEach(ArtFeedLayout.dots(page: index, count: count), id: \.self) { dot in
                    Circle().fill(dot == index ? Color.accentColor : Color.secondary.opacity(0.35))
                        .frame(width: 6, height: 6)
                }
            }
            .frame(maxWidth: .infinity).padding(.top, 9).accessibilityHidden(true)
        }
    }

    private func artSlide(_ image: PostMedia.Item, index: Int, count: Int, height: CGFloat) -> some View {
        Group {
            if image.isVideo && !profilePreview {
                FeedVideoView(item: image, width: width, blurred: blurred, profileCard: profileCard)
            } else if image.isGIF {
                PostThumbnail(item: image, width: width, blurred: blurred || profilePreview)
            } else {
                let selected = index == ArtFeedLayout.page(artPage ?? 0, count: count)
                ProgressivePhoto(preview: image.thumbURL ?? image.fullURL, width: width,
                                 full: selected && !blurred && image.fullURL != image.thumbURL ? image.fullURL : nil,
                                 fullWidth: width * 2)
            }
        }
        .frame(width: width, height: height)
        .clipped().contentShape(Rectangle())
        .feedPinch(image, blurred: blurred, fit: true)
        .postVideoSource(image.isVideo, index: index, in: videoZoom)
        .feedPreviewTap(post, isVideo: image.isVideo, blurred: blurred) { openPreview(image, at: index) }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(image.isVideo ? (image.alt ?? "Video") : PostCardView.imageLabel(image.alt, index: index, of: count))
        .accessibilityAction { openPreview(image, at: index) }
        .accessibilityIdentifier("art-media")
        .contextMenu { PostContextMenu(post: post, compact: true) }
    }

    private var artActions: some View {
        PostActionCluster(post: post, onReply: openComments, artFeed: true)
            .padding(.leading, 8)
    }

    private func artCaption(hasMedia: Bool) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            let displayedText = self.displayedText
            if !displayedText.isEmpty {
                PostTextView(text: displayedText, facets: post.record?.facets,
                             font: hasMedia ? .subheadline : .body, sourcePost: post,
                             translationID: profilePreview ? nil : post.uri, translationLangs: post.record?.langs)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                    .doubleTapToLike(post, enabled: !blurred)
            }
            if let quoted {
                QuotedPostCard(record: quoted, showFullText: true)
            } else if let external = post.embed?.external, !hasMedia, !PostMedia.isGifExternal(external.uri) {
                ExternalLinkCard(external: external, sourcePost: post)
            }
            EditedIndicator(post: post)
            Button(action: openPost) {
                HStack(spacing: 6) {
                    let replies = post.replyCount ?? 0
                    Text(replies > 0 ? (replies == 1 ? "View 1 reply" : "View all \(replies.formatted()) replies") : "View post")
                    Text("·")
                    Text(relativeTime(post.record?.createdAt ?? post.indexedAt))
                }
                .font(.footnote).foregroundStyle(isRead ? AnyShapeStyle(.tertiary) : AnyShapeStyle(.secondary))
                .frame(maxWidth: .infinity, minHeight: 28, alignment: .leading).contentShape(Rectangle())
            }
            .buttonStyle(.plain).accessibilityIdentifier("feed-card")
            .accessibilityHint("Opens the post")
        }
        .padding(.horizontal, 14)
    }

    /// One-column list: avatar + name, then the words, then the pictures.
    ///
    /// Media sits outside the open-post Button so a double tap on a video can like it
    /// (a nested Button was swallowing the gesture) and a single tap can still open the lightbox.
    private var listRow: some View {
        listLabel
            .accessibilityIdentifier("feed-card")
            .accessibilityAddTraits(.isButton)
            .contextMenu { PostContextMenu(post: post, compact: true) }
    }

    private var listLabel: some View {
        VStack(alignment: .leading, spacing: 4) {
            listContext.padding(.leading, PostCardView.listAvatar + PostCardView.listAvatarGap)
            listContent
            PostActionCluster(post: post, onReply: openComments, timeline: true)
                .padding(.trailing, -10)
                .padding(.top, -4)
        }
        .padding(.horizontal, PostCardView.listHPad)
        .padding(.top, 8)
    }

    private var listContent: some View {
        HStack(alignment: .top, spacing: PostCardView.listAvatarGap) {
            // Stretches beside the media: tap the gutter under the avatar to open the
            // post — not the lightbox (media only owns taps on the picture itself).
            listAvatarColumn
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 2) {
                    listHeader
                    EditedIndicator(post: post)
                    WatchButton(post: post, timeline: true)
                }
                .padding(.trailing, -12)

                threadLink

                let displayedText = self.displayedText
                if !displayedText.isEmpty {
                    PostTextView(text: displayedText, facets: post.record?.facets,
                                 font: .body, sourcePost: post,
                                 translationID: profilePreview ? nil : post.uri, translationLangs: post.record?.langs)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                        .feedPostTap(post, enabled: !blurred, open: openPost)
                }

                let media = self.media
                if let media {
                    listMedia(media)
                }
                if let quoted {
                    QuotedPostCard(record: quoted, showFullText: true)
                } else if let external = post.embed?.external, media == nil, !PostMedia.isGifExternal(external.uri) {
                    ExternalLinkCard(external: external, sourcePost: post)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        // The tappable avatar gutter fills the row. Keep it from stretching the
        // row when a lazy stack remeasures a tall post as nested quotes load.
        .fixedSize(horizontal: false, vertical: true)
    }

    /// Only draw a connector to a visible child. The gutter remains tappable either way.
    private var listAvatarColumn: some View {
        VStack(spacing: 4) {
            FollowableAvatar(author: post.author, size: PostCardView.listAvatar) {
                router.push(.profile(actor: post.author.did))
            }

            // Band beside media — tap opens the post, not the lightbox.
            Button(action: openPost) {
                Group {
                    if hasReplyBelow {
                        Capsule()
                            .fill(.separator)
                            .frame(width: 2)
                            .frame(maxHeight: .infinity)
                            .padding(.bottom, 4)
                    } else {
                        Color.clear
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityHidden(true)
        }
        .frame(width: PostCardView.listAvatar)
        .frame(maxHeight: .infinity, alignment: .top)
    }

    @ViewBuilder
    private var listContext: some View {
        if item.reason?.isPin == true {
            Label("Pinned", systemImage: "pin.fill")
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)
        } else if item.reason?.isRepost == true, let by = item.reason?.by {
            Button {
                router.push(.profile(actor: by.did))
            } label: {
                Label(by.name, systemImage: "arrow.2.squarepath")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Reposted by \(by.name)")
        }
    }

    private var listHeader: some View {
        HStack(spacing: 4) {
            Button {
                router.push(.profile(actor: post.author.did))
            } label: {
                FeedAuthorLabel(author: post.author, badgeSize: 12)
                    .frame(maxWidth: .infinity, minHeight: 24, alignment: .leading)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            if let feedSource {
                FeedBadge(source: feedSource, size: 12)
            }
            Button(action: openPost) {
                Text(relativeTime(post.record?.createdAt ?? post.indexedAt))
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            .buttonStyle(.plain)
            .accessibilityHint("Opens the post")
        }
    }

    /// Every image stacked full-width — same as the masonry card, so one-column and
    /// two-column don't lay the same post out differently.
    @ViewBuilder
    private func listMedia(_ media: PostMedia) -> some View {
        let w = listContentWidth
        VStack(spacing: PostCardView.mediaSpacing) {
            ForEach(media.items.enumerated(), id: \.offset) { i, item in
                listMediaButton(item, index: i, of: media.items.count,
                                width: w,
                                height: PostCardView.height(aspect: item.aspect, width: w))
            }
        }
        .frame(width: w)
        .blur(radius: blurred ? 24 : 0)
        .clipShape(RoundedRectangle(cornerRadius: PostCardView.listMediaRadius, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: PostCardView.listMediaRadius, style: .continuous)
            .strokeBorder(.separator.opacity(0.5), lineWidth: 0.5))
        .overlay {
            if blurred {
                BlurRevealLabel()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .contentShape(Rectangle())
                    .onTapGesture { revealed = true }
            }
        }
    }

    private func openPreview(_ item: PostMedia.Item, at index: Int) {
        if blurred { revealed = true; return }
        // Grid always navigates to the conversation, including taps on later images.
        if settings.cardView == .full || item.isVideo { openPost() }
        else { openLightbox(start: index) }
    }

    private func listMediaButton(_ item: PostMedia.Item, index: Int, of count: Int,
                                 width: CGFloat, height: CGFloat) -> some View {
        // Preview videos lead to the conversation. Images still open the gallery.
        listMediaItem(item, index: index, of: count, width: width, height: height)
            .contentShape(Rectangle())
            .feedPinch(item, blurred: blurred)
            .postVideoSource(item.isVideo, index: index, in: videoZoom)
            .feedPreviewTap(post, isVideo: item.isVideo, blurred: blurred) { openPreview(item, at: index) }
    }

    @ViewBuilder
    private func listMediaItem(_ item: PostMedia.Item, index: Int, of count: Int,
                               width: CGFloat, height: CGFloat) -> some View {
        Group {
            if item.isVideo && !profilePreview {
                FeedVideoView(item: item, width: width, blurred: blurred, profileCard: profileCard)
            } else {
                PostThumbnail(item: item, width: width, blurred: blurred || profilePreview)
                    .accessibilityLabel(PostCardView.imageLabel(item.alt, index: index, of: count))
            }
        }
        .frame(width: width, height: height)
        .clipped()
    }

    /// Every image in the post, stacked — a post with four pictures shows all four on the
    /// feed rather than one plus a badge.
    @ViewBuilder
    private func mediaView(_ media: PostMedia) -> some View {
        VStack(spacing: PostCardView.mediaSpacing) {
            ForEach(media.items.enumerated(), id: \.offset) { i, item in
                Group {
                    if item.isVideo && !profilePreview {
                        FeedVideoView(item: item, width: width, blurred: blurred, profileCard: profileCard)
                    } else {
                        PostThumbnail(item: item, width: width, blurred: blurred || profilePreview)
                            .accessibilityLabel(PostCardView.imageLabel(item.alt, index: i, of: media.items.count))
                            .accessibilityIdentifier("masonry-image")
                    }
                }
                .frame(width: width, height: PostCardView.height(aspect: item.aspect, width: width))
                .clipped()
                .contentShape(Rectangle())
                .feedPinch(item, blurred: blurred)
                // The enclosing grid card owns this tap, including later images.
            }
        }
        .blur(radius: blurred ? 28 : 0)
        .overlay {
            if blurred {
                BlurRevealLabel(compact: true)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .contentShape(Rectangle())
                // No animation: the reveal should land in the same frame as the tap.
                    .onTapGesture { revealed = true }
            }
        }
    }

    private var footer: some View {
        HStack(spacing: 4) {
            if settings.cardView.isFull {
                Button {
                    router.push(.profile(actor: post.author.did))
                } label: {
                    HStack(spacing: 6) {
                        FollowableAvatar(author: post.author, size: 22)
                        AuthorNameView(author: post.author, font: .caption.weight(.medium), badgeSize: 10)
                    }
                    .frame(maxWidth: .infinity, minHeight: 32, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("preview-author")
            }
            // Where the like button used to be: which feed in the mix this post came from.
            if let feedSource {
                FeedBadge(source: feedSource, size: 10)
            }
            SaveToBoardButton(post: post, compact: true)
            if !settings.cardView.isFull { Spacer(minLength: 0) }
            GridMenuButton(post: post)
        }
        .padding(.leading, 8)
    }
}

/// Only the active button publishes an anchor. The menu lives outside the
/// clipped card and scroll view, so it can span both grid columns.
private struct GridMenuAnchor: PreferenceKey {
    struct Source {
        let bounds: Anchor<CGRect>
        let post: PostView
        let close: () -> Void
    }
    static var defaultValue: Source? { nil }
    static func reduce(value: inout Source?, nextValue: () -> Source?) {
        if let next = nextValue() { value = next }
    }
}

private struct GridMenuButton: View {
    let post: PostView
    @State private var expanded = false

    var body: some View {
        Button { expanded.toggle() } label: {
            Image(systemName: "ellipsis")
                .rotationEffect(.degrees(90))
                .frame(width: 40, height: 32)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(Color.accentColor)
        .accessibilityLabel(expanded ? "Close post menu" : "More")
        .accessibilityIdentifier("grid-more")
        .background {
            if expanded {
                Color.clear.anchorPreference(key: GridMenuAnchor.self, value: .bounds) {
                    .init(bounds: $0, post: post, close: { expanded = false })
                }
            }
        }
        .onDisappear { expanded = false }
    }
}

extension View {
    func gridPostMenu() -> some View {
        overlayPreferenceValue(GridMenuAnchor.self) { source in
            if let source {
                GeometryReader { geo in
                    let button = geo[source.bounds]
                    let width = min(232, max(0, geo.size.width - 24))
                    let above = button.midY > geo.size.height / 2
                    let edge = above ? button.minY - 6 : button.maxY + 6
                    let height = max(0, above ? edge : geo.size.height - edge)
                    Color.clear.contentShape(Rectangle()).onTapGesture { source.close() }
                    GridPostActions(post: source.post, close: source.close)
                        .gridActionPanel()
                        .frame(width: width, height: height, alignment: above ? .bottom : .top)
                        .offset(x: min(max(12, button.maxX - width), geo.size.width - width - 12),
                                y: above ? 0 : edge)
                        .accessibilityAction(.escape) { source.close() }
                }
            }
        }
    }

    private func gridActionPanel() -> some View {
        let rows = VStack(alignment: .leading, spacing: 0) { self }
            .labelStyle(GridActionLabel())
            .buttonStyle(.plain)
            .padding(.vertical, 6)
            .fixedSize(horizontal: false, vertical: true)
        return ViewThatFits(in: .vertical) {
            rows
            ScrollView { rows }
        }
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 22))
        .shadow(color: .black.opacity(0.16), radius: 12, y: 4)
    }
}

private struct GridActionLabel: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 12) {
            configuration.icon.frame(width: 24)
            configuration.title
        }
        .padding(.horizontal, 16)
        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
        .contentShape(Rectangle())
    }
}

private struct GridPostActions: View {
    let post: PostView
    var close: () -> Void = {}
    @Environment(SessionStore.self) private var session
    @Environment(Router.self) private var router

    var body: some View {
        if let url = bskyAppUrl(forPost: post.uri, authorHandle: post.author.handle) {
            Button {
                close()
                router.gridShareRequest = GridShareRequest(post: post, url: url,
                    owner: session.activeDid, version: session.generation)
            } label: { Label("Share", image: "SharePlane") }
        }
        let root = post.forumRoot
        let watched = session.forum?.contains(root) == true
        Button(watched ? "Unwatch thread" : "Watch thread", systemImage: WatchButton.symbol(watched: watched)) {
            close()
            guard session.isLoggedIn, let watch = session.forum else {
                router.showingLogin = true; return
            }
            watch.setWatched(!watch.contains(root), for: watch.ticket(root),
                             baseline: ForumActivity(reply: root, at: Date()))
        }
        QuotePostButton(post: post, beforeLogin: {}, onSelect: close)
        Menu("More actions", systemImage: "ellipsis.circle") {
            PostContextMenu(post: post, compact: true)
        }
        .menuOrder(.fixed)
    }
}

/// Context menu shared by feed cards and the detail screen.
struct PostContextMenu: View {
    let post: PostView
    /// Action rows already expose like, repost and sharing.
    var compact = false
    var beforeLogin: () -> Void = {}

    @Environment(SessionStore.self) private var session
    @Environment(Router.self) private var router
    @State private var interactions = InteractionStore.shared
    @State private var bookmarkOverride: Bool?

    private var linkURLs: [URL] { PostLinks.urls(in: post) }
    private var reverseImages: [URL] { PostLinks.reverseImageCandidates(in: post) }

    var body: some View {
        PostEditMenu(post: post)
        if !compact, session.isLoggedIn {
            Button {
                Task { await interactions.toggleLike(post: post, session: session) }
            } label: {
                Label(interactions.likeUri(for: post) != nil ? "Unlike" : "Like",
                      systemImage: interactions.likeUri(for: post) != nil ? "heart.slash" : "heart")
            }
            Button {
                Task { await interactions.toggleRepost(post: post, session: session) }
            } label: {
                Label(interactions.repostUri(for: post) != nil ? "Undo repost" : "Repost",
                      systemImage: "arrow.2.squarepath")
            }
            Divider()
        }
        if !compact {
            QuotePostButton(post: post, beforeLogin: beforeLogin)
        }
        if session.isLoggedIn {
            Menu("Discover", systemImage: "sparkles") {
                Button("Follow topic", systemImage: "plus.circle") { router.followIdea(Interest.seed(post), literal: true) }
                Button("Track project", systemImage: "hammer") {
                    let seed = Interest.seed(post)
                    let link = ProjectLinks.inPost(post).first
                    router.push(.library(.edit(Interest(name: link?.lastPathComponent ?? seed, queries: [seed],
                        project: true, repository: link?.absoluteString, contributors: [post.author.handle], threads: [post.forumRoot]))))
                }
                let projects = DiscoveryLibrary.shared.prefs.interests.filter(\.project)
                if !projects.isEmpty {
                    Menu("Add discussion to project") {
                        ForEach(projects) { project in
                            Button(project.name) {
                                var updated = project
                                if !updated.threads.contains(post.forumRoot) { updated.threads.append(post.forumRoot) }
                                DiscoveryLibrary.shared.save(updated)
                            }.disabled(project.threads.contains(post.forumRoot))
                        }
                    }
                }
                Button("More like this", systemImage: "hand.thumbsup") {
                    let seed = Interest.seed(post)
                    router.push(.library(.edit(Interest(name: seed, queries: [seed], frequency: 3))))
                }
                Menu("Less like this", systemImage: "hand.thumbsdown") {
                    ForEach(Interest.hideOptions(post), id: \.self) { term in
                        Button("Hide “\(term)” from Home") {
                            let library = DiscoveryLibrary.shared
                            if !library.prefs.excluded.contains(term) { library.prefs.excluded.append(term); library.revision += 1 }
                        }
                    }
                }
            }
        }
        if session.isLoggedIn {
            Menu("Save", systemImage: "bookmark") {
                Button(bookmarked ? "Remove from saved posts" : "Save post", systemImage: "bookmark") {
                    Task { await toggleBookmark() }
                }
                Button("Save discussion offline", systemImage: "arrow.down.circle") {
                    router.push(.library(.download(.thread(post.forumRoot))))
                }
                Button("Private note", systemImage: "note.text") { router.push(.library(.note(post.uri, "@" + post.author.handle))) }
                Menu("Remind me", systemImage: "clock") {
                    Button("Tomorrow") { remind(days: 1) }
                    Button("Next week") { remind(days: 7) }
                    Button("When the thread gets a reply") { remind(days: nil) }
                }
            }
        }
        Menu("Explore", systemImage: "magnifyingglass") { exploration }
        Menu("Post tools", systemImage: "wrench") {
            if !post.text.isEmpty {
                Button("Copy text", systemImage: "doc.on.doc") { UIPasteboard.general.string = post.text }
                #if !targetEnvironment(macCatalyst)
                Button("Translate", systemImage: "translate") { router.translationText = post.text }
                #endif
            }
            Button { router.openInfo(post) } label: { Label("Post info", systemImage: "info.circle") }
        }
        external
        if session.isLoggedIn {
            Divider()
            if post.author.did == session.activeDid { management }
            else { Menu("Moderation", systemImage: "shield") { moderation } }
        }
    }

    @ViewBuilder private var exploration: some View {
        Button {
            router.push(.quotes(uri: post.uri))
        } label: {
            Label("View quotes", systemImage: "text.quote")
        }
        FindRelatedButton(post: post)
        if let primary = linkURLs.first {
            Button {
                router.push(.linkPosts(url: PostLinks.canonical(primary).absoluteString))
            } label: {
                Label("Posts with this link", systemImage: "bubble.left.and.bubble.right")
            }
            if linkURLs.count > 1 {
                Menu("Other links on this post") {
                    ForEach(linkURLs.dropFirst(), id: \.absoluteString) { link in
                        Button(link.host ?? link.absoluteString) {
                            router.push(.linkPosts(url: PostLinks.canonical(link).absoluteString))
                        }
                    }
                }
            }
        }
        if !reverseImages.isEmpty {
            Menu {
                ForEach(Array(reverseImages.enumerated()), id: \.offset) { index, imageURL in
                    Menu(reverseImages.count == 1 ? "Search on the web" : "Image \(index + 1)") {
                        ForEach(PostLinks.reverseSearchDestinations(for: imageURL), id: \.title) { dest in
                            Button(dest.title) { router.openBrowser(url: dest.url, post: post) }
                        }
                    }
                }
            } label: {
                Label(PostMedia.source(post.embed)?.isVideo == true
                      ? "Find video on the web"
                      : "Find image on the web",
                      systemImage: "magnifyingglass")
            }
        }
    }

    @ViewBuilder private var external: some View {
        if let url = bskyAppUrl(forPost: post.uri, authorHandle: post.author.handle) {
            if !compact {
                Button {
                    router.gridShareRequest = GridShareRequest(post: post, url: url,
                        owner: session.activeDid, version: session.generation)
                } label: { Label("Share", image: "SharePlane") }
            }
            Button("Open in Bluesky", systemImage: "safari") {
                router.openBrowser(url: url, post: post)
            }
        }
    }

    @ViewBuilder private var management: some View {
        Button {
            Task { await togglePin() }
        } label: {
            Label(post.viewer?.pinned == true ? "Unpin from profile" : "Pin to profile",
                  systemImage: post.viewer?.pinned == true ? "pin.slash" : "pin")
        }
        Button(role: .destructive) {
            Task {
                interactions.hide(post.uri)
                try? await session.withAuthRetry { t in try await BskyAPI.deleteRecord(t, atUri: post.uri) }
            }
        } label: {
            Label("Delete post", systemImage: "trash")
        }
    }

    @ViewBuilder private var moderation: some View {
        Button {
            Task {
                let root = post.record?.reply?.root.uri ?? post.uri
                try? await session.withAuthRetry { t in try await BskyAPI.muteThread(t, root: root) }
            }
        } label: {
            Label("Mute thread", systemImage: "speaker.slash")
        }
        Menu {
            ReportPostActions(post: post)
        } label: {
            Label("Report post", systemImage: "flag")
        }
        Button(role: .destructive) {
            Task {
                interactions.hide(post.uri)
                interactions.matches.exclude(author: post.author.did)
                guard let did = session.activeDid else { return }
                _ = try? await session.withAuthRetry { t in
                    try await BskyAPI.block(t, did: did, subject: post.author.did)
                }
                session.friendActivity.clear()
            }
        } label: {
            Label("Block @\(post.author.handle)", systemImage: "hand.raised")
        }
    }

    private func remind(days: Int?) {
        let due = days.flatMap { Calendar.current.date(byAdding: .day, value: $0, to: Date()) }
        let reminder = PostReminder(item: .entry(post), root: post.forumRoot, due: due)
        let did = session.activeDid
        Task { if did == Notebook.shared.owner { await Notebook.shared.schedule(reminder) } }
    }

    /// Bluesky's private bookmark, which is a server-side flag rather than a record — so
    /// the only local state to keep is whether this session has flipped it.
    private var bookmarked: Bool { bookmarkOverride ?? (post.viewer?.bookmarked == true) }

    private func toggleBookmark() async {
        let next = !bookmarked
        bookmarkOverride = next
        do {
            try await session.withAuthRetry { [post] t in
                if next {
                    try await BskyAPI.createBookmark(t, uri: post.uri, cid: post.cid)
                } else {
                    try await BskyAPI.deleteBookmark(t, uri: post.uri)
                }
            }
        } catch {
            bookmarkOverride = !next
            Notebook.shared.message = "Couldn’t update saved posts. Try again."
        }
    }

    /// Pinning writes a strongRef into the profile record. The AppView takes a moment to
    /// reflect it, so this doesn't try to flip local state — reopening the profile shows it.
    private func togglePin() async {
        guard let did = session.activeDid else { return }
        let pinned = post.viewer?.pinned == true
        try? await session.withAuthRetry { t in
            try await BskyAPI.setPinnedPost(t, did: did,
                                            post: pinned ? nil : StrongRef(uri: post.uri, cid: post.cid))
        }
    }
}

struct ReportPostActions: View {
    let post: PostView
    @Environment(SessionStore.self) private var session

    var body: some View {
        ForEach([("Spam", "com.atproto.moderation.defs#reasonSpam"),
                 ("Harassment", "com.atproto.moderation.defs#reasonRude"),
                 ("Misleading", "com.atproto.moderation.defs#reasonMisleading"),
                 ("Other", "com.atproto.moderation.defs#reasonOther")], id: \.0) { label, reason in
            Button(label) {
                Task { try? await session.withAuthRetry { t in
                    try await BskyAPI.reportPost(t, uri: post.uri, cid: post.cid, reasonType: reason)
                } }
            }
        }
    }
}
