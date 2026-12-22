import SwiftUI

extension EmbedView {
    /// The post this embed quotes: `embed.record` itself, or the record half of a quote that also
    /// carries media. Nil when the embed isn't a quote, or quotes a feed, list or starter pack.
    var quotedRecord: EmbedRecordView? {
        guard let record else { return nil }
        let inner = record.record?.view ?? record
        return inner.isQuotedPost ? inner : nil
    }
}

extension EmbedRecordView {
    /// A quoted post — or what's left of one — rather than a quoted feed, list or labeler.
    var isQuotedPost: Bool {
        guard let type else { return uri != nil }
        return type.hasSuffix("#viewRecord") || isNotFound || isBlocked || isDetached
    }

    /// Its author took it out of the quote.
    var isDetached: Bool { type?.hasSuffix("viewDetached") == true }

    /// The post this quoted post quotes in turn, when the AppView included it.
    var nestedQuote: EmbedRecordView? { embeds?.lazy.compactMap(\.quotedRecord).first }

    /// Show the embedded content immediately while fetching the complete thread.
    var openingPost: PostView? {
        guard isQuotedPost, !isNotFound, !isDetached, !isBlocked,
              let uri, let cid, let author, let value else { return nil }
        return PostView(uri: uri, cid: cid, author: author, record: value, embed: embeds?.first,
                        indexedAt: indexedAt, labels: labels)
    }

    var previewMedia: PostMedia.Source? { embeds?.lazy.compactMap { PostMedia.source($0) }.first }
}

/// Posts fetched to fill in quotes the AppView sent without their pictures — kept so a card
/// scrolling back into view doesn't ask again.
@MainActor
final class QuotedPostCache {
    static let shared = QuotedPostCache()
    var posts: [String: PostView] = [:]
}

/// A quoted post as a bordered card inside the post that quotes it, the way X draws quotes. A quote
/// of a quote nests one more card inside, so all three layers show; the chain stops there.
struct QuotedPostCard: View {
    let record: EmbedRecordView
    /// 1 for the post a post quotes, 2 for the post *that* one quotes.
    var depth = 1
    /// Smaller type and pictures, for cards in the masonry grid.
    var compact = false
    var showFullText = false
    /// In the grid, a double tap likes the post containing this quote.
    var likeTarget: PostView? = nil

    @Environment(Router.self) private var router
    @Environment(SessionStore.self) private var session
    @Environment(AppSettings.self) private var settings
    @State private var zoomFrame = PostZoomFrame()
    @State private var hydrated: PostView?
    /// Local unblur for this quote's media — nested cards keep their own.
    @State private var revealed = false

    private static let maxDepth = 2

    /// DMs and quotes-with-media can hand over the wrapper; the post is inside it.
    private var shown: EmbedRecordView { record.record?.view ?? record }

    private struct Content {
        var uri: String
        var author: ProfileViewBasic
        var text: String
        var time: String?
        var media: PostMedia.Source?
        var nested: EmbedRecordView?
        var sensitive: Bool
    }

    private var content: Content? {
        if let post = hydrated {
            return Content(uri: post.uri, author: post.author, text: post.record?.text ?? "",
                           time: post.record?.createdAt ?? post.indexedAt, media: PostMedia.source(post.embed),
                           nested: post.embed?.quotedRecord, sensitive: ContentLabels.isNsfw(post))
        }
        let r = shown
        guard let uri = r.uri, let author = r.author else { return nil }
        return Content(uri: uri, author: author, text: r.value?.text ?? "",
                       time: r.value?.createdAt ?? r.indexedAt, media: r.previewMedia,
                       nested: r.nestedQuote, sensitive: ContentLabels.isNsfw(r))
    }

    var body: some View {
        let r = shown
        Group {
            if r.isNotFound || r.isBlocked || r.isDetached {
                placeholder(r.isBlocked ? "Blocked post" : r.isDetached ? "Removed by its author" : "Post not found")
            } else if let content {
                quoteTaps(card(content).postZoomSource(zoomFrame), uri: content.uri) {
                    openQuote(content)
                }
            } else if r.uri != nil {
                placeholder("Loading quoted post…")
            }
        }
        .task(id: r.uri) { await hydrateIfNeeded() }
    }

    @ViewBuilder
    private func quoteTaps<Preview: View>(_ preview: Preview, uri: String, open: @escaping () -> Void) -> some View {
        if let likeTarget {
            preview.feedPostTap(likeTarget, enabled: true, openingURI: uri, open: open)
        } else {
            preview.onTapGesture(perform: open)
        }
    }

    private func openQuote(_ c: Content) {
        zoomFrame.capture(c.uri)
        if let post = hydrated ?? shown.openingPost {
            router.open(post)
        } else {
            router.push(.post(uri: c.uri))
        }
    }

    private func card(_ c: Content) -> some View {
        let blurred = c.sensitive && settings.nsfw == .blurred && !revealed
        return VStack(alignment: .leading, spacing: compact ? 4 : 6) {
            HStack(spacing: 5) {
                AvatarView(url: c.author.avatar, size: compact ? 16 : 20)
                Text(c.author.name)
                    .font((compact ? Font.caption : .subheadline).weight(.semibold))
                    .lineLimit(1)
                    .layoutPriority(1)
                Text(compact ? relativeTime(c.time) : "@\(c.author.handle) · \(relativeTime(c.time))")
                    .font(compact ? .caption2 : .subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            if !c.text.isEmpty {
                Text(c.text)
                    .font(compact ? .caption : .subheadline)
                    .lineLimit(showFullText ? nil : (compact ? 4 : 8))
                    .fixedSize(horizontal: false, vertical: showFullText)
                    .multilineTextAlignment(.leading)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            if settings.textOnly, c.text.isEmpty, let media = c.media {
                Text(verbatim: media.textAlternative(sensitive: c.sensitive))
                    .font(compact ? .caption : .subheadline)
            }
            if !settings.textOnly, let media = c.media,
               !(c.sensitive && settings.nsfw == .sfw), let first = media.first {
                mediaPreview(first, count: media.count, blurred: blurred)
            }
            if depth < Self.maxDepth, let nested = c.nested {
                QuotedPostCard(record: nested, depth: depth + 1, compact: compact,
                               showFullText: showFullText, likeTarget: likeTarget)
            }
        }
        .padding(compact ? 8 : 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous)
            .strokeBorder(.separator, lineWidth: 0.8))
        .accessibilityElement(children: .combine)
    }

    private func mediaPreview(_ item: PostMedia.Item, count: Int, blurred: Bool) -> some View {
        Color.clear
            .aspectRatio(max(item.isGIF ? 0.5 : 1.2, min(item.aspect, 2)), contentMode: .fit)
            .overlay {
                PostThumbnail(item: item, width: compact ? 240 : 420, blurred: blurred)
                    .blur(radius: blurred ? 20 : 0)
            }
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            .feedPinch(item, blurred: blurred)
            .overlay {
                if blurred {
                    BlurRevealLabel(compact: compact)
                } else if item.isVideo {
                    Image(systemName: "play.circle.fill")
                        .font(.system(size: compact ? 26 : 34))
                        .foregroundStyle(.white)
                        .shadow(radius: 3)
                }
            }
            .overlay(alignment: .bottomTrailing) {
                if count > 1 {
                    Label("\(count)", systemImage: "square.on.square")
                        .font(.caption2.weight(.semibold))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 3)
                        .background(.ultraThinMaterial, in: Capsule())
                        .padding(6)
                }
            }
            .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            // Steal the tap from the card while blurred so it unblurs instead of opening.
            .modifier(QuoteMediaRevealGesture(enabled: blurred, likeTarget: likeTarget) { revealed = true })
            .accessibilityLabel(item.isVideo ? "Video" : (item.alt ?? "Image"))
            .accessibilityHint(blurred ? "Double tap to reveal" : "")
    }

    private func placeholder(_ text: String) -> some View {
        Text(text)
            .font(.caption)
            .foregroundStyle(.secondary)
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(.separator, lineWidth: 0.8))
    }

    /// The AppView stops embedding a couple of levels down: the deepest quote in a chain arrives
    /// without its pictures. The quoted record still says it had an embed, so when one this card
    /// would draw is missing, the post is fetched whole.
    private func hydrateIfNeeded() async {
        let r = shown
        guard hydrated == nil, let uri = r.uri, !r.isNotFound, !r.isBlocked, !r.isDetached else { return }
        let rawEmbed = r.value?.embed?.type
        // At the last layer a bare quote isn't drawn, so there's nothing worth fetching for it.
        let worthDrawing = rawEmbed != nil && !(depth >= Self.maxDepth && rawEmbed == "app.bsky.embed.record")
        guard r.author == nil || (r.embeds == nil && worthDrawing) else { return }
        if let cached = QuotedPostCache.shared.posts[uri] {
            hydrated = cached
            return
        }
        let posts: [PostView]?
        if session.isLoggedIn {
            posts = try? await session.withAuthRetry { t in try await BskyAPI.posts(t, uris: [uri]) }
        } else {
            posts = try? await BskyAPI.posts(session.transport, uris: [uri])
        }
        guard let post = posts?.first else { return }
        QuotedPostCache.shared.posts[uri] = post
        hydrated = post
    }
}

/// Applies a high-priority tap only while media is blurred — `highPriorityGesture(nil)` isn't
/// available, so this keeps the gesture off the view once it's revealed.
private struct QuoteMediaRevealGesture: ViewModifier {
    let enabled: Bool
    let likeTarget: PostView?
    let onReveal: () -> Void

    func body(content: Content) -> some View {
        if enabled, let likeTarget {
            content.feedPostTap(likeTarget, enabled: true, open: onReveal)
        } else if enabled {
            content.highPriorityGesture(TapGesture().onEnded(onReveal))
        } else {
            content
        }
    }
}
