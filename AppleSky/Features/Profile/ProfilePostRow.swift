import SwiftUI

/// A post as one full-width row, the way X lists a profile's posts and replies: avatar on the
/// left, then the name, the text, any pictures, the post it quotes (and the post *that* one
/// quotes), and the actions underneath.
struct ProfilePostRow: View {
    let item: FeedViewPost

    @Environment(\.profileVideos) private var profileVideos
    @Environment(AppSettings.self) private var settings
    @Environment(Router.self) private var router
    @Environment(SessionStore.self) private var session
    @State private var revealed = false
    @State private var lightbox: PostMedia?
    @State private var lightboxStart = 0
    @State private var replying = false

    private var post: PostView { item.post }
    private var media: PostMedia? { PostMedia.from(post) }
    private var blurred: Bool { settings.nsfw == .blurred && ContentLabels.isNsfw(post) && !revealed }
    private var isReply: Bool { item.reply?.parent != nil || post.record?.reply != nil }

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            VStack(spacing: 4) {
                Button {
                    router.push(.profile(actor: post.author.did))
                } label: {
                    FollowableAvatar(author: post.author, size: 40)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(post.author.name)
                if isReply {
                    Capsule()
                        .fill(.separator)
                        .frame(width: 2)
                        .frame(maxHeight: .infinity)
                        .padding(.bottom, 4)
                        .accessibilityHidden(true)
                }
            }
            .frame(width: 40)

            VStack(alignment: .leading, spacing: 6) {
                context
                header
                if let handle = item.reply?.parent?.author?.handle {
                    Text("Replying to @\(handle)")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                if !post.text.isEmpty {
                    PostTextView(text: post.text, facets: post.record?.facets, font: .subheadline,
                                 sourcePost: post,
                                 collapsedLineLimit: 8,
                                 translationID: post.uri, translationLangs: post.record?.langs)
                }
                if let media {
                    mediaGrid(media)
                }
                if let quoted = post.embed?.quotedRecord {
                    QuotedPostCard(record: quoted)
                } else if let external = post.embed?.external, media == nil {
                    ExternalLinkCard(external: external, sourcePost: post)
                }
                if item.reason?.isRepost != true { EarlierPostLink(post: post, compact: true) }
                PostActionCluster(post: post, onReply: toggleReply, compact: true)
                if replying {
                    QuickReplyBar(post: post) {
                        withAnimation(.snappy(duration: 0.2)) { replying = false }
                    }
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.top, 10)
        .padding(.bottom, 2)
        .contentShape(Rectangle())
        .onTapGesture { router.open(post, videos: profileVideos) }
        .postZoomSource(post.uri)
        .contextMenu { PostContextMenu(post: post) }
        .fullScreenCover(item: $lightbox) { media in
            MediaLightbox(media: media, startIndex: lightboxStart, post: post)
        }
        .accessibilityElement(children: .contain)
        .onAppear { InteractionStore.shared.matches.remember(post) }
        .accessibilityIdentifier("profile-post-row")
    }

    private func toggleReply() {
        guard session.isLoggedIn else { router.showingLogin = true; return }
        withAnimation(.snappy(duration: 0.2)) { replying.toggle() }
    }

    /// Pinned, or whose repost put it here.
    @ViewBuilder
    private var context: some View {
        if item.reason?.isPin == true {
            Label("Pinned", systemImage: "pin.fill")
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)
        } else if item.reason?.isRepost == true, let by = item.reason?.by {
            Label(by.name, systemImage: "arrow.2.squarepath")
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
    }

    private var header: some View {
        HStack(spacing: 4) {
            AuthorNameView(author: post.author, font: .subheadline.weight(.semibold), badgeSize: 12)
                .layoutPriority(1)
            Text("@\(post.author.handle)")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .lineLimit(1)
            Text("· \(relativeTime(post.record?.createdAt ?? post.indexedAt))")
                .layoutPriority(2)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .lineLimit(1)
            Spacer(minLength: 0)
            Menu {
                PostContextMenu(post: post)
            } label: {
                Image(systemName: "ellipsis")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .frame(width: 30, height: 22)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel("More")
        }
    }

    /// One picture at its own shape (within reason), or up to four in a two-column grid.
    private func mediaGrid(_ media: PostMedia) -> some View {
        let shown = Array(media.items.prefix(4))
        return Group {
            if shown.count == 1, let only = shown.first {
                thumb(only, index: 0, of: 1)
                    .aspectRatio(max(0.75, min(only.aspect, 2)), contentMode: .fit)
            } else {
                LazyVGrid(columns: [GridItem(.flexible(), spacing: 3), GridItem(.flexible(), spacing: 3)],
                          spacing: 3) {
                    ForEach(Array(shown.enumerated()), id: \.offset) { i, m in
                        thumb(m, index: i, of: media.items.count)
                            .aspectRatio(shown.count == 2 ? 0.8 : 1.3, contentMode: .fit)
                    }
                }
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous)
            .strokeBorder(.separator.opacity(0.6), lineWidth: 0.5))
        .overlay {
            if blurred {
                BlurRevealLabel()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .contentShape(Rectangle())
                    .onTapGesture { revealed = true }
            }
        }
        .overlay(alignment: .bottomTrailing) {
            if media.items.count > shown.count {
                Text("+\(media.items.count - shown.count)")
                    .font(.caption.weight(.semibold))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(.ultraThinMaterial, in: Capsule())
                    .padding(8)
            }
        }
    }

    private func thumb(_ m: PostMedia.Item, index: Int, of count: Int) -> some View {
        // Tap only — a Button here fired on release for swipes the enclosing scroll
        // didn't claim, opening the viewer mid-scroll.
        Color.clear
            .overlay {
                CachedImage(url: m.thumbURL ?? m.fullURL, targetWidth: 420)
                    .blur(radius: blurred ? 24 : 0)
            }
            .clipped()
            .overlay {
                if m.isVideo {
                    Image(systemName: "play.circle.fill")
                        .font(.system(size: 40))
                        .foregroundStyle(.white)
                        .shadow(radius: 4)
                }
            }
            .onTapGesture {
                if blurred { revealed = true; return }
                lightboxStart = index
                lightbox = PostMedia.from(post)
            }
            .accessibilityAddTraits(.isButton)
            .accessibilityElement()
            .accessibilityLabel(m.isVideo ? "Video" : PostCardView.imageLabel(m.alt, index: index, of: count))
    }
}
