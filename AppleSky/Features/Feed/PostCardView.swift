import SwiftUI

/// One masonry cell: media + (depending on card mode) author row, text, and action bar.
struct PostCardView: View {
    let item: FeedViewPost
    let width: CGFloat
    /// On-screen tracking, so the pager knows which card one-post mode should open on.
    var visible: VisibleCards? = nil

    @Environment(SessionStore.self) private var session
    @Environment(AppSettings.self) private var settings
    @Environment(Router.self) private var router
    @State private var interactions = InteractionStore.shared
    @State private var revealed = false

    private var post: PostView { item.post }
    private var media: PostMedia? { PostMedia.from(post) }
    private var isNsfw: Bool { ContentLabels.isNsfw(post) }
    private var blurred: Bool { settings.nsfw == .blurred && isNsfw && !revealed }

    /// Media is stacked, so every image in the post counts toward the card's height.
    private static let mediaSpacing: CGFloat = 2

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
            h += (cardView == .full ? 76 : 34) * textScale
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
        return parts.joined(separator: ". ")
    }

    var body: some View {
        Button {
            settings.markSeen(post.uri)
            router.push(.post(uri: post.uri))
        } label: {
            VStack(alignment: .leading, spacing: 6) {
                if let media {
                    mediaView(media)
                }

                // Under the art, not over it: the picture leads the card.
                if item.reason?.isRepost == true, settings.cardView == .full, let by = item.reason?.by {
                    Label("Reposted by \(by.name)", systemImage: "arrow.2.squarepath")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .padding(.horizontal, 8)
                        .padding(.top, media == nil ? 6 : 0)
                }

                if settings.cardView != .artOnly {
                    if !post.text.isEmpty, !settings.mediaMode.isMediaOnly || media == nil {
                        PostTextView(text: post.text, facets: post.record?.facets,
                                     lineLimit: media == nil ? 12 : 3, font: .footnote,
                                     sourcePost: post,
                                     translationID: post.uri, translationLangs: post.record?.langs)
                            .padding(.horizontal, 8)
                            .padding(.top, media == nil ? 8 : 0)
                    }
                    footer
                }
            }
            .padding(.bottom, settings.cardView == .artOnly ? 0 : 8)
            .background(settings.cardView == .artOnly ? AnyShapeStyle(.clear) : AnyShapeStyle(.background.secondary),
                        in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        }
        .buttonStyle(.plain)
        // While the media is blurred, double-tap-to-like steps aside: its pending
        // double tap would hold the reveal tap back by a beat.
        .doubleTapToLike(post, enabled: !blurred)
        .accessibilityIdentifier("feed-card")
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilitySummary)
        .accessibilityHint("Opens the post")
        .accessibilityAddTraits(.isButton)
        .contextMenu { PostContextMenu(post: post) }
        .onScrollVisibilityChange(threshold: 0.6) { isVisible in
            if isVisible {
                settings.markSeen(post.uri)
                visible?.uris.insert(post.uri)
            } else {
                visible?.uris.remove(post.uri)
            }
        }
    }

    /// Every image in the post, stacked — a post with four pictures shows all four on the
    /// feed rather than one plus a badge.
    @ViewBuilder
    private func mediaView(_ media: PostMedia) -> some View {
        VStack(spacing: Self.mediaSpacing) {
            ForEach(Array(media.items.enumerated()), id: \.offset) { i, item in
                Group {
                    if item.isVideo {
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
                VStack(spacing: 4) {
                    Image(systemName: "eye.slash")
                    Text("Sensitive").font(.caption2)
                }
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .contentShape(Rectangle())
                // No animation: the reveal should land in the same frame as the tap.
                .onTapGesture { revealed = true }
            }
        }
    }

    private var footer: some View {
        HStack(spacing: 10) {
            if settings.cardView == .full {
                Button {
                    router.push(.profile(actor: post.author.did))
                } label: {
                    HStack(spacing: 6) {
                        AvatarView(url: post.author.avatar, size: 22)
                        AuthorNameView(author: post.author, font: .caption.weight(.medium), badgeSize: 10)
                    }
                }
                .buttonStyle(.plain)
            }
            Spacer(minLength: 0)
            Button {
                guard session.isLoggedIn else { router.showingLogin = true; return }
                Task { await interactions.toggleLike(post: post, session: session) }
            } label: {
                HStack(spacing: 3) {
                    Image(systemName: interactions.likeUri(for: post) != nil ? "heart.fill" : "heart")
                        .foregroundStyle(interactions.likeUri(for: post) != nil ? .pink : .secondary)
                    if settings.cardView == .full {
                        Text(compactCount(interactions.likeCount(for: post)))
                            .foregroundStyle(.secondary)
                    }
                }
                .font(.caption)
            }
            .buttonStyle(.plain)
            SaveToBoardButton(post: post, compact: true)
        }
        .padding(.horizontal, 8)
    }
}

/// Context menu shared by feed cards and the detail screen.
struct PostContextMenu: View {
    let post: PostView

    @Environment(SessionStore.self) private var session
    @Environment(Router.self) private var router
    @State private var interactions = InteractionStore.shared
    @State private var bookmarkOverride: Bool?

    var body: some View {
        if session.isLoggedIn {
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
        if let url = bskyAppUrl(forPost: post.uri, authorHandle: post.author.handle) {
            ShareLink(item: url) { Label("Share", systemImage: "square.and.arrow.up") }
            Button {
                UIPasteboard.general.url = url
            } label: {
                Label("Copy link", systemImage: "link")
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
