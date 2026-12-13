import SwiftUI

/// One masonry cell: media first, then (depending on card mode) text and author.
/// One-column mode is a list row instead: identity and text above the media, flush
/// against a hairline so it's obvious where one post ends and the next starts.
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

    @Environment(SessionStore.self) private var session
    @Environment(\.profileVideos) private var profileVideos
    @Environment(AppSettings.self) private var settings
    @Environment(Router.self) private var router
    @State private var interactions = InteractionStore.shared
    @State private var revealed = false
    /// Was on screen at some point; scrolling it off again is reading it.
    @State private var wasOnScreen = false
    @State private var readHere = false
    @State private var lightbox: PostMedia?
    @State private var lightboxStart = 0
    @State private var replying = false

    private var post: PostView { item.post }
    private var media: PostMedia? { PostMedia.from(post) }
    private var isNsfw: Bool { ContentLabels.isNsfw(post) }
    private var blurred: Bool { settings.nsfw == .blurred && isNsfw && !revealed }
    private var quoted: EmbedRecordView? { post.embed?.quotedRecord }
    /// Liked posts wear a pink outline instead of carrying a heart button.
    private var isLiked: Bool { interactions.likeUri(for: post) != nil }
    /// The card's own fill: read cards sit on a quieter one, so the frame carries the state
    /// rather than the content.
    private var cardFill: AnyShapeStyle {
        guard settings.cardView != .artOnly else { return AnyShapeStyle(.clear) }
        return isRead ? AnyShapeStyle(.background.tertiary) : AnyShapeStyle(.background.secondary)
    }
    /// Scrolled past or opened — dimmed so it's obvious you've been here.
    private var isRead: Bool { tracksRead && (readHere || settings.hasSeen(post.uri)) }

    /// Media is stacked with no gap — a multi-image post shouldn't show the card through
    /// the cracks between pictures.
    private static let mediaSpacing: CGFloat = 0
    /// One-column list: avatar in its own column, content (text, then media) to the right.
    private static let listAvatar: CGFloat = 36
    private static let listAvatarGap: CGFloat = 10
    private static let listHPad: CGFloat = 16
    private static let listMediaRadius: CGFloat = 12

    private var listContentWidth: CGFloat {
        max(80, width - Self.listHPad * 2 - Self.listAvatar - Self.listAvatarGap)
    }

    /// One-column is a list only when the cell is actually full-width. A half-width
    /// search cell stays a masonry card so the row doesn't get squeezed in two.
    private var usesListLayout: Bool { settings.cardView == .oneColumn && width >= 280 }
    private var isReply: Bool { item.reply?.parent != nil || post.record?.reply != nil }

    private static func height(of item: PostMedia.Item, width: CGFloat) -> CGFloat {
        width / max(0.4, min(item.aspect, 2.5))
    }

    /// Estimated height used by MasonryGrid for balancing.
    /// How much taller text runs at the reader's chosen size. Only the text half of a card
    /// grows with Dynamic Type — images keep their aspect ratio whatever the font does.
    @MainActor
    static var textScale: CGFloat {
        switch UIApplication.shared.preferredContentSizeCategory {
        case .extraSmall, .small: 0.9
        case .medium, .large: 1
        case .extraLarge: 1.12
        case .extraExtraLarge: 1.24
        case .extraExtraExtraLarge: 1.38
        case .accessibilityMedium: 1.7
        case .accessibilityLarge: 2.0
        case .accessibilityExtraLarge: 2.4
        case .accessibilityExtraExtraLarge: 2.8
        case .accessibilityExtraExtraExtraLarge: 3.2
        default: 1
        }
    }

    /// Only used to balance the masonry columns, never to size a cell — but a bad estimate
    /// at large Dynamic Type sizes leaves one column visibly longer than the other, so the
    /// text portion scales with the reader's chosen size.
    @MainActor
    static func estimatedHeight(item: FeedViewPost, width: CGFloat, cardView: CardViewMode) -> CGFloat {
        let textScale = Self.textScale
        if cardView == .oneColumn {
            return listEstimatedHeight(item: item, width: width, textScale: textScale)
        }
        var h: CGFloat = 0
        if let media = PostMedia.from(item.post) {
            h += media.items.reduce(0) { $0 + height(of: $1, width: width) }
            h += CGFloat(max(0, media.items.count - 1)) * mediaSpacing
        }
        if cardView != .artOnly {
            let textLen = min(item.post.text.count, 200)
            if textLen > 0 || PostMedia.from(item.post) == nil {
                h += (CGFloat(textLen) / 2 + 16) * textScale
            }
            if let quote = item.post.embed?.quotedRecord {
                h += 64 * textScale
                if quote.media != nil { h += width * 0.5 }
                if quote.nestedQuote != nil { h += 56 * textScale }
            }
            h += (cardView.isFull ? 76 : 34) * textScale
        }
        return max(h, 60)
    }

    /// One-column list estimate: header + text + full-width stacked media + action row.
    /// Unused for balancing — there's only one column — but Search and boards still pass it through.
    @MainActor
    private static func listEstimatedHeight(item: FeedViewPost, width: CGFloat, textScale: CGFloat) -> CGFloat {
        let contentWidth = max(80, width - listHPad * 2 - listAvatar - listAvatarGap)
        var h: CGFloat = (12 + 28 + 8) * textScale
        let textLen = min(item.post.text.count, 280)
        if textLen > 0 {
            h += (CGFloat(textLen) / 2.4 + 18) * textScale
        }
        if let media = PostMedia.from(item.post) {
            h += media.items.reduce(0) { $0 + height(of: $1, width: contentWidth) }
            h += CGFloat(max(0, media.items.count - 1)) * mediaSpacing
            h += 8
        }
        if let quote = item.post.embed?.quotedRecord {
            h += 72 * textScale
            if quote.media != nil { h += contentWidth * 0.4 }
        }
        h += 44 * textScale
        return max(h, 72)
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

    /// What VoiceOver reads for the whole card, in the order a sighted reader takes it in.
    private var accessibilitySummary: String {
        var parts: [String] = []
        if item.reason?.isRepost == true, let by = item.reason?.by { parts.append("Reposted by \(by.name)") }
        parts.append(post.author.name)
        if post.author.verification?.shows == true { parts.append("verified") }
        if !post.text.isEmpty { parts.append(post.text) }
        if let media = PostMedia.from(post) {
            let described = media.items.filter { !($0.alt ?? "").isEmpty }.count
            if media.isVideo {
                parts.append(described > 0 ? "Video: \(media.items.first?.alt ?? "")" : "Video, no description")
            } else if described > 0 {
                parts.append(media.items.compactMap(\.alt).filter { !$0.isEmpty }.joined(separator: ". "))
            } else {
                parts.append(media.items.count == 1 ? "Image, no description"
                                                    : "\(media.items.count) images, no descriptions")
            }
        }
        if let likes = post.likeCount, likes > 0 { parts.append("\(likes) likes") }
        if let replies = post.replyCount, replies > 0 { parts.append("\(replies) replies") }
        if let feedSource { parts.append("From \(feedSource.label)") }
        if isLiked { parts.append("Liked") }
        if isRead { parts.append("Read") }
        return parts.joined(separator: ". ")
    }

    var body: some View {
        VStack(spacing: 0) {
            Group {
                if usesListLayout {
                    listRow
                } else {
                    Button(action: openPost) {
                        cardLabel
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("feed-card")
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(accessibilitySummary)
                    .accessibilityHint("Opens the post")
                    .accessibilityAddTraits(.isButton)
                    .contextMenu { PostContextMenu(post: post) }
                }
            }
            // While the media is blurred, double-tap-to-like steps aside: its pending
            // double tap would hold the reveal tap back by a beat. One-column attaches
            // the gesture on text and media separately so a video tap isn't swallowed.
            .doubleTapToLike(post, enabled: !blurred && !usesListLayout)
            .onAppear { if !profilePreview { interactions.matches.remember(post) } }
            if settings.cardView != .artOnly && item.reason?.isRepost != true {
                EarlierPostLink(post: post, compact: true)
            }
        }
        .postZoomSource(post.uri)
        .fullScreenCover(item: $lightbox) { media in
            MediaLightbox(media: media, startIndex: lightboxStart, post: post)
        }
        // Properly on screen: you've looked at it, and one-post mode opens on it.
        .onScrollVisibilityChange(threshold: 0.6) { isVisible in
            if isVisible {
                wasOnScreen = true
                visible?.uris.insert(post.uri)
            } else {
                visible?.uris.remove(post.uri)
            }
        }
        // Read only once it has left the screen altogether — a card still peeking over an edge
        // keeps its colour. Only Home keeps track.
        .onScrollVisibilityChange(threshold: 0.01) { isVisible in
            guard !isVisible, wasOnScreen, tracksRead else { return }
            settings.markSeen(post.uri)
            readHere = true
        }
    }

    private func openPost() {
        settings.markSeen(post.uri)
        readHere = true
        router.open(post, videos: profileVideos)
    }

    private func openLightbox(start: Int = 0) {
        guard let media else { return }
        if blurred { revealed = true; return }
        settings.markSeen(post.uri)
        readHere = true
        lightboxStart = start
        lightbox = media
    }

    private func toggleReply() {
        guard session.isLoggedIn else { router.showingLogin = true; return }
        withAnimation(.snappy(duration: 0.2)) { replying.toggle() }
    }

    /// Masonry card: picture first, rounded chrome, author tucked under the media.
    private var cardLabel: some View {
        VStack(alignment: .leading, spacing: 6) {
            // Media is part of the outer "open post" button — no lightbox from the grid.
            if let media {
                mediaView(media)
            }

            if settings.cardView != .artOnly {
                // Full always shows some of the words, even when the feed is filtered
                // to media — that's what this mode is for. Art Only is the picture
                // and nothing else.
                if !post.text.isEmpty {
                    PostTextView(text: post.text, facets: post.record?.facets,
                                 lineLimit: media == nil ? 12 : 3, font: .footnote,
                                 sourcePost: post,
                                 translationID: profilePreview ? nil : post.uri, translationLangs: post.record?.langs)
                        .padding(.horizontal, 8)
                        .padding(.top, media == nil ? 8 : 0)
                }
                // The post it quotes, and the one that quotes, nested inside.
                if let quoted {
                    QuotedPostCard(record: quoted, compact: true)
                        .padding(.horizontal, 8)
                        .padding(.top, media == nil && post.text.isEmpty ? 8 : 0)
                }
                footer

                // Who reposted it, under the original poster's row. The icon already says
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
            }
        }
        .padding(.bottom, settings.cardView == .artOnly ? 0 : 8)
        .background(cardFill, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        // Liked: a pink outline around the whole card. Double tap to like, as before.
        // Read is the quieter fill behind the chrome — the picture and the words stay
        // at full brightness, so a post you've already seen is still readable.
        .overlay {
            if isLiked {
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .strokeBorder(Color.pink, lineWidth: 2.5)
            }
        }
        .animation(.snappy(duration: 0.2), value: isLiked)
        .animation(.easeOut(duration: 0.2), value: isRead)
    }

    /// One-column list: avatar + name, then the words, then the pictures. Square edges
    /// and a hairline so neighbouring posts don't melt into one blob.
    ///
    /// Media sits outside the open-post Button so a double tap on a video can like it
    /// (a nested Button was swallowing the gesture) and a single tap can still open the lightbox.
    private var listRow: some View {
        VStack(spacing: 0) {
            listLabel
                .accessibilityIdentifier("feed-card")
                .accessibilityAddTraits(.isButton)
                .contextMenu { PostContextMenu(post: post, compact: true) }
            if replying {
                QuickReplyBar(post: post) {
                    withAnimation(.snappy(duration: 0.2)) { replying = false }
                }
                .padding(.horizontal, Self.listHPad)
                .padding(.vertical, 8)
            }
            Divider()
        }
    }

    private var listLabel: some View {
        HStack(alignment: .top, spacing: Self.listAvatarGap) {
            // Stretches beside the media: tap the gutter under the avatar to open the
            // post — not the lightbox (media only owns taps on the picture itself).
            listAvatarColumn
            VStack(alignment: .leading, spacing: 6) {
                // Identity and text open the post; media sits outside so video double-tap
                // can like without fighting a nested Button.
                Button(action: openPost) {
                    VStack(alignment: .leading, spacing: 6) {
                        listContext
                        listHeader
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .doubleTapToLike(post, enabled: !blurred)
                .accessibilityHint("Opens the post")

                if let handle = item.reply?.parent?.author?.handle {
                    if let uri = item.reply?.parent?.uri {
                        Button {
                            router.push(.post(uri: uri))
                        } label: {
                            Text("Replying to @\(handle)")
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                        .buttonStyle(.plain)
                    } else {
                        Text("Replying to @\(handle)")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }

                if !post.text.isEmpty {
                    Button(action: openPost) {
                        PostTextView(text: post.text, facets: post.record?.facets,
                                     font: .body, sourcePost: post,
                                     collapsedLineLimit: 8,
                                     translationID: profilePreview ? nil : post.uri, translationLangs: post.record?.langs)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .doubleTapToLike(post, enabled: !blurred)
                }

                if let media {
                    listMedia(media)
                }
                if let quoted {
                    QuotedPostCard(record: quoted)
                } else if let external = post.embed?.external, media == nil {
                    ExternalLinkCard(external: external, sourcePost: post)
                }
                PostActionCluster(post: post, onReply: toggleReply, compact: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, Self.listHPad)
        .padding(.top, 12)
        .padding(.bottom, 4)
    }

    /// Avatar with a thread line underneath when this post is a reply. The column runs the
    /// full height of the row so a tap to the left of the media opens the post.
    private var listAvatarColumn: some View {
        VStack(spacing: 4) {
            Button {
                router.push(.profile(actor: post.author.did))
            } label: {
                FollowableAvatar(author: post.author, size: Self.listAvatar)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(post.author.name)

            // Band beside media / actions — tap opens the post, not the lightbox.
            Button(action: openPost) {
                Group {
                    if isReply {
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
        .frame(width: Self.listAvatar)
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
                AuthorNameView(author: post.author, font: .subheadline.weight(.semibold), badgeSize: 12)
            }
            .buttonStyle(.plain)
            .layoutPriority(1)
            Spacer(minLength: 4)
            if let feedSource {
                FeedBadge(source: feedSource, size: 12)
            }
            Text(relativeTime(post.record?.createdAt ?? post.indexedAt))
                .font(.subheadline)
                .foregroundStyle(isRead ? AnyShapeStyle(.tertiary) : AnyShapeStyle(.secondary))
                .lineLimit(1)
            Menu {
                PostContextMenu(post: post, compact: true)
            } label: {
                Image(systemName: "ellipsis")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.secondary)
                    .frame(width: 28, height: 28)
                    .contentShape(Rectangle())
            }
            .menuStyle(.button)
            .buttonStyle(.plain)
            .accessibilityLabel("More")
        }
    }

    /// Every image stacked full-width — same as the masonry card, so one-column and
    /// two-column don't lay the same post out differently.
    @ViewBuilder
    private func listMedia(_ media: PostMedia) -> some View {
        let w = listContentWidth
        VStack(spacing: Self.mediaSpacing) {
            ForEach(Array(media.items.enumerated()), id: \.offset) { i, item in
                listMediaButton(item, index: i, of: media.items.count,
                                width: w,
                                height: Self.height(of: item, width: w))
            }
        }
        .frame(width: w)
        .blur(radius: blurred ? 24 : 0)
        .clipShape(RoundedRectangle(cornerRadius: Self.listMediaRadius, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: Self.listMediaRadius, style: .continuous)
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

    private func listMediaButton(_ item: PostMedia.Item, index: Int, of count: Int,
                                 width: CGFloat, height: CGFloat) -> some View {
        // Single tap opens the lightbox; double-tap-to-like wraps it at high priority so
        // the single tap waits for a double tap to fail — a nested Button was eating likes
        // on videos before they could register.
        listMediaItem(item, index: index, of: count, width: width, height: height)
            .contentShape(Rectangle())
            .onTapGesture { openLightbox(start: index) }
            .doubleTapToLike(post, enabled: !blurred)
    }

    @ViewBuilder
    private func listMediaItem(_ item: PostMedia.Item, index: Int, of count: Int,
                               width: CGFloat, height: CGFloat) -> some View {
        Group {
            if item.isVideo && !profilePreview {
                FeedVideoView(item: item, width: width, blurred: blurred)
            } else {
                CachedImage(url: item.thumbURL ?? item.fullURL, targetWidth: width)
                    .accessibilityLabel(Self.imageLabel(item.alt, index: index, of: count))
            }
        }
        .frame(width: width, height: height)
        .clipped()
    }

    /// Every image in the post, stacked — a post with four pictures shows all four on the
    /// feed rather than one plus a badge.
    @ViewBuilder
    private func mediaView(_ media: PostMedia) -> some View {
        VStack(spacing: Self.mediaSpacing) {
            ForEach(Array(media.items.enumerated()), id: \.offset) { i, item in
                Group {
                    if item.isVideo && !profilePreview {
                        FeedVideoView(item: item, width: width, blurred: blurred)
                    } else {
                        CachedImage(url: item.thumbURL ?? item.fullURL, targetWidth: width)
                            .accessibilityLabel(Self.imageLabel(item.alt, index: i, of: media.items.count))
                    }
                }
                .frame(width: width, height: Self.height(of: item, width: width))
                .clipped()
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
        HStack(spacing: 10) {
            if settings.cardView.isFull {
                Button {
                    router.push(.profile(actor: post.author.did))
                } label: {
                    HStack(spacing: 6) {
                        FollowableAvatar(author: post.author, size: 22)
                        AuthorNameView(author: post.author, font: .caption.weight(.medium), badgeSize: 10)
                    }
                }
                .buttonStyle(.plain)
            }
            Spacer(minLength: 0)
            // Where the like button used to be: which feed in the mix this post came from.
            if let feedSource {
                FeedBadge(source: feedSource, size: 10)
            }
            SaveToBoardButton(post: post, compact: true)
        }
        .padding(.horizontal, 8)
    }
}

/// Context menu shared by feed cards and the detail screen.
struct PostContextMenu: View {
    let post: PostView
    /// One-column "…" — like, repost, quote, share, copy and post info already live
    /// on the row or the opened post, so they stay off this menu.
    var compact = false

    @Environment(SessionStore.self) private var session
    @Environment(Router.self) private var router
    @State private var interactions = InteractionStore.shared
    @State private var bookmarkOverride: Bool?

    private var linkURLs: [URL] { PostLinks.urls(in: post) }
    private var reverseImages: [URL] { PostLinks.reverseImageCandidates(in: post) }

    var body: some View {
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
            Button {
                router.compose(quoting: post)
            } label: {
                Label("Quote post", systemImage: "quote.opening")
            }
            Divider()
        }
        if !compact {
            Button {
                router.openInfo(post)
            } label: {
                Label("Post info", systemImage: "info.circle")
            }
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
                Label(PostMedia.from(post)?.isVideo == true
                      ? "Find video on the web"
                      : "Find image on the web",
                      systemImage: "magnifyingglass")
            }
        }
        if let url = bskyAppUrl(forPost: post.uri, authorHandle: post.author.handle) {
            if !compact {
                ShareLink(item: url) { Label("Share link", systemImage: "square.and.arrow.up") }
                if PostImagePolicy.allows(post) {
                    Button("Share as image", systemImage: "photo") { router.postImageRequest = post }
                }
                Button {
                    UIPasteboard.general.url = url
                } label: {
                    Label("Copy link", systemImage: "link")
                }
            }
            Link(destination: url) { Label("Open in Bluesky", systemImage: "safari") }
        }
        Button {
            router.push(.quotes(uri: post.uri))
        } label: {
            Label("View quotes", systemImage: "text.quote")
        }
        if session.isLoggedIn {
            Divider()
            if post.author.did == session.activeDid {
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
            } else {
                Button {
                    Task {
                        let root = post.record?.reply?.root.uri ?? post.uri
                        try? await session.withAuthRetry { t in try await BskyAPI.muteThread(t, root: root) }
                    }
                } label: {
                    Label("Mute thread", systemImage: "speaker.slash")
                }
                Menu {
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
                    }
                } label: {
                    Label("Block @\(post.author.handle)", systemImage: "hand.raised")
                }
            }
        }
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
