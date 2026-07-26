import SwiftUI

/// One masonry cell: media + (depending on card mode) author row, text, and action bar.
struct PostCardView: View {
    let item: FeedViewPost
    let width: CGFloat

    @Environment(SessionStore.self) private var session
    @Environment(AppSettings.self) private var settings
    @Environment(Router.self) private var router
    @State private var interactions = InteractionStore.shared
    @State private var revealed = false

    private var post: PostView { item.post }
    private var media: PostMedia? { PostMedia.from(post) }
    private var isNsfw: Bool { ContentLabels.isNsfw(post) }
    private var blurred: Bool { settings.nsfw == .blurred && isNsfw && !revealed }

    /// Estimated height used by MasonryGrid for balancing.
    static func estimatedHeight(item: FeedViewPost, width: CGFloat, cardView: CardViewMode) -> CGFloat {
        var h: CGFloat = 0
        if let media = PostMedia.from(item.post) {
            h += width / max(0.4, min(media.firstAspect, 2.5))
        }
        if cardView != .artOnly {
            let textLen = min(item.post.text.count, 200)
            if textLen > 0 || PostMedia.from(item.post) == nil { h += CGFloat(textLen) / 2 + 16 }
            h += cardView == .full ? 76 : 34
        }
        return max(h, 60)
    }

    var body: some View {
        Button {
            settings.markSeen(post.uri)
            router.push(.post(uri: post.uri))
        } label: {
            VStack(alignment: .leading, spacing: 6) {
                if item.reason?.isRepost == true, settings.cardView == .full, let by = item.reason?.by {
                    Label("Reposted by \(by.name)", systemImage: "arrow.2.squarepath")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .padding(.horizontal, 8)
                        .padding(.top, 6)
                }

                if let media {
                    mediaView(media)
                }

                if settings.cardView != .artOnly {
                    if !post.text.isEmpty, settings.mediaMode != .media || media == nil {
                        PostTextView(text: post.text, facets: post.record?.facets,
                                     lineLimit: media == nil ? 12 : 3, font: .footnote,
                                     sourcePost: post)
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
        .contextMenu { PostContextMenu(post: post) }
        .onScrollVisibilityChange(threshold: 0.6) { visible in
            if visible { settings.markSeen(post.uri) }
        }
    }

    @ViewBuilder
    private func mediaView(_ media: PostMedia) -> some View {
        let aspect = max(0.4, min(media.firstAspect, 2.5))
        ZStack(alignment: .topTrailing) {
            Group {
                if let first = media.items.first, first.isVideo {
                    FeedVideoView(item: first, width: width, blurred: blurred)
                } else if let first = media.items.first {
                    CachedImage(url: first.thumbURL ?? first.fullURL, targetWidth: width)
                        .accessibilityLabel(first.alt ?? "Image")
                }
            }
            .frame(width: width, height: width / aspect)
            .clipped()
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
                    .onTapGesture { withAnimation(.snappy) { revealed = true } }
                }
            }

            if media.items.count > 1 {
                Image(systemName: "square.on.square")
                    .font(.caption2.bold())
                    .padding(5)
                    .background(.ultraThinMaterial, in: Circle())
                    .padding(6)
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
                        Text(post.author.name)
                            .font(.caption.weight(.medium))
                            .lineLimit(1)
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

    var body: some View {
        if session.isLoggedIn {
            Button {
                Task { await interactions.toggleRepost(post: post, session: session) }
            } label: {
                Label(interactions.repostUri(for: post) != nil ? "Undo repost" : "Repost",
                      systemImage: "arrow.2.squarepath")
            }
            Button {
                router.composeQuoting = post
                router.showingCompose = true
            } label: {
                Label("Quote post", systemImage: "quote.opening")
            }
            Button {
                Task { await interactions.toggleDownvote(post: post, session: session) }
            } label: {
                Label(interactions.isDownvoted(post.uri) ? "Remove downvote" : "Downvote",
                      systemImage: interactions.isDownvoted(post.uri) ? "arrowshape.down.fill" : "arrowshape.down")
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
}
