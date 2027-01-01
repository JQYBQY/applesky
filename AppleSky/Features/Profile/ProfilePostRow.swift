import SwiftUI

/// A post as one full-width row, the way X lists a profile's posts and replies: avatar on the
/// left, then the name, the text, any pictures, the post it quotes (and the post *that* one
/// quotes), and the actions underneath.
struct ProfilePostRow: View {
    let item: FeedViewPost
    var notification: NotificationView? = nil

    var body: some View {
        ResolvedProfilePostRow(item: InteractionStore.shared.currentRow(item), notification: notification)
    }
}

private struct ResolvedProfilePostRow: View {
    let item: FeedViewPost
    let notification: NotificationView?

    @Environment(AppSettings.self) private var settings
    @Environment(Router.self) private var router
    @Environment(SessionStore.self) private var session
    @State private var revealed = false
    @State private var lightbox: LightboxSelection?
    @State private var zoomFrame = PostZoomFrame()
    @Namespace private var videoZoom
    @State private var replying = false

    private var post: PostView { item.post }
    @State private var mediaCache = PostMediaCache()
    private var media: PostMedia? { settings.textOnly ? nil : mediaCache.media(for: post) }
    private var displayedText: String { post.displayText(textOnly: settings.textOnly) }
    private var blurred: Bool { settings.nsfw == .blurred && ContentLabels.isNsfw(post) && !revealed }
    @Environment(\.loadedThreadRoots) private var threadRoots
    @Environment(\.hasReplyBelow) private var hasReplyBelow

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            if notification == nil, item.reason?.isPin == true || item.reason?.isRepost == true {
                context.padding(.leading, 54)
            }
            row
            if notification == nil {
                PostActionCluster(post: post, onReply: toggleReply, compact: true)
                    .padding(.trailing, -10)
            }
            if notification == nil, replying {
                QuickReplyBar(post: post) {
                    withAnimation(.snappy(duration: 0.2)) { replying = false }
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.top, 10)
        .padding(.bottom, notification == nil ? 2 : 12)
        .contentShape(Rectangle())
        .onTapGesture { openPost() }
        .postZoomSource(zoomFrame)
        .contextMenu { PostContextMenu(post: post, compact: true) }
        .fullScreenCover(item: $lightbox) { selection in
            MediaLightbox(selection, post: post)
                .postVideoZoom(selection.media.isVideo, index: selection.index, in: videoZoom)
        }
        .accessibilityElement(children: .contain)
        .onAppear { InteractionStore.shared.matches.remember(post) }
        .accessibilityIdentifier("profile-post-row")
    }

    private var row: some View {
        HStack(alignment: .top, spacing: 10) {
            VStack(spacing: 4) {
                FollowableAvatar(author: post.author, size: 44, openProfile: openProfile)
                if let notification {
                    Text(notification.compactTime).lineLimit(1).minimumScaleFactor(0.7)
                        .font(.caption2.monospacedDigit()).foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                } else if hasReplyBelow {
                    Capsule()
                        .fill(.separator)
                        .frame(width: 2)
                        .frame(maxHeight: .infinity)
                        .padding(.bottom, 4)
                        .accessibilityHidden(true)
                }
            }
            .frame(width: 44)

            VStack(alignment: .leading, spacing: notification == nil ? 4 : 1) {
                header
                if notification?.reason == "reply" {
                    Text("Replied to you")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .padding(.bottom, 2)
                } else if let context = item.threadContext(roots: threadRoots) {
                    FeedThreadLabel(context: context)
                }
                let displayedText = self.displayedText
                if !displayedText.isEmpty {
                    PostTextView(text: displayedText, facets: post.record?.facets, font: .body,
                                 sourcePost: post,
                                 translationID: post.uri, translationLangs: post.record?.langs)
                        .feedPostTap(post, enabled: !blurred, open: openPost)
                }
                if let media {
                    mediaGrid(media)
                        .overlay(alignment: .bottomLeading) {
                            if !blurred {
                                MediaCreditPill(post: post, compact: true, overMedia: true).padding(6)
                            }
                        }
                }
                if let quoted = post.embed?.quotedRecord {
                    QuotedPostCard(record: quoted, showFullText: true)
                } else if let external = post.embed?.external, media == nil, !PostMedia.isGifExternal(external.uri) {
                    ExternalLinkCard(external: external, sourcePost: post)
                }
                if post.record?.embed?.media == nil && item.reason?.isRepost != true { EarlierPostLink(post: post, compact: true) }
            }
        }
    }

    private func openPost() {
        zoomFrame.capture(post.uri)
        router.open(post)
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

    private func openProfile() {
        router.push(.profile(actor: post.author.did))
    }

    private var header: some View {
        HStack(spacing: 4) {
            Button(action: openProfile) {
                AuthorNameView(author: post.author, font: .subheadline.weight(.semibold), badgeSize: 12)
            }
            .buttonStyle(.plain)
            .layoutPriority(1)
            Button(action: openProfile) {
                Text(verbatim: "@\(post.author.handle)")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            .buttonStyle(.plain)
            if let notification {
                if notification.reason != "reply" {
                    Text(notification.shortActivity)
                        .font(.caption.weight(.medium)).foregroundStyle(.secondary)
                        .lineLimit(1).layoutPriority(2)
                        .accessibilityLabel(notification.activityLabel)
                }
            } else {
                Text("· \(relativeTime(post.record?.createdAt ?? post.indexedAt))")
                    .layoutPriority(2)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            EditedIndicator(post: post)
            Spacer(minLength: 0)
            if notification == nil { WatchButton(post: post, timeline: true) }
        }
    }

    /// One picture at its own shape (within reason), or up to four in a two-column grid.
    private func mediaGrid(_ media: PostMedia) -> some View {
        let shown = media.items.prefix(4)
        return Group {
            if shown.count == 1, let only = shown.first {
                thumb(only, index: 0, of: 1)
                    .aspectRatio(max(0.75, min(only.aspect, 2)), contentMode: .fit)
            } else {
                LazyVGrid(columns: [GridItem(.flexible(), spacing: 3), GridItem(.flexible(), spacing: 3)],
                          spacing: 3) {
                    ForEach(shown.enumerated(), id: \.offset) { i, m in
                        thumb(m, index: i, of: media.items.count)
                            .aspectRatio(shown.count == 2 ? 0.8 : 1.3, contentMode: .fit)
                    }
                }
            }
        }
        .blur(radius: blurred ? 24 : 0)
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous)
            .strokeBorder(.separator.opacity(0.6), lineWidth: 0.5))
        .sensitiveCover(blurred) { revealed = true }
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
                PostThumbnail(item: m, width: 420, blurred: blurred)
            }
            .clipped()
            .overlay {
                if m.isVideo && !blurred {
                    Image(systemName: "play.circle.fill")
                        .font(.system(size: 40))
                        .foregroundStyle(.white)
                        .shadow(radius: 4)
                }
            }
            .contentShape(Rectangle())
            .postVideoSource(m.isVideo, index: index, in: videoZoom)
            .onTapGesture {
                if blurred { revealed = true; return }
                if m.isVideo { openPost(); return }
                if let media {
                    session.viewedSubscription(post.uri)
                    lightbox = LightboxSelection(media, start: index)
                }
            }
            .accessibilityAddTraits(.isButton)
            .accessibilityElement()
            .accessibilityLabel(blurred ? "Media blurred" : m.isVideo ? "Video" : PostCardView.imageLabel(m.alt, index: index, of: count))
            .accessibilityHint(blurred ? "Double tap to reveal" : "")
    }
}
