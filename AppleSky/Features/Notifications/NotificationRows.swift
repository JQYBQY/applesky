import SwiftUI

enum NotificationPreviewPolicy: Equatable {
    case hidden, blurMedia, clear

    static func decide(restricted: Bool, sensitive: Bool, preference: NsfwPreference,
                       hasMedia: Bool) -> Self {
        guard !restricted else { return .hidden }
        guard sensitive else { return .clear }
        switch preference {
        case .sfw: return .hidden
        case .blurred: return hasMedia ? .blurMedia : .hidden
        case .nsfw: return .clear
        }
    }
}

struct NotificationPreview {
    let media: PostMedia.Source?
    let policy: NotificationPreviewPolicy
    let usesFallback: Bool

    @MainActor init(post: PostView?, restricted: Bool, preference: NsfwPreference) {
        let sensitive = post.map { ContentLabels.isNsfw($0) } ?? false
        let direct = PostMedia.source(post?.embed)
        let fallback = !restricted && sensitive && preference == .blurred && direct == nil
            ? Self.fallbackMedia(post?.embed) : nil
        usesFallback = fallback != nil
        policy = .decide(restricted: restricted, sensitive: sensitive, preference: preference,
                         hasMedia: direct != nil || usesFallback)
        media = policy == .hidden ? nil : direct ?? fallback
    }

    /// Link cards, quoted posts and videos without a playable stream can
    /// still have a safe-to-blur poster. Never borrow a restricted quote.
    @MainActor private static func fallbackMedia(_ embed: EmbedView?) -> PostMedia.Source? {
        guard let embed else { return nil }
        if let thumb = embed.thumbnail ?? embed.media?.thumbnail ?? embed.external?.thumb ?? embed.media?.external?.thumb {
            return .images([EmbedImageView(thumb: thumb)])
        }
        guard let quote = embed.quotedRecord, !quote.isBlocked, !quote.isNotFound, !quote.isDetached,
              let uri = quote.uri, !InteractionStore.shared.isHidden(uri),
              let author = quote.author, author.viewer?.blockedBy != true,
              author.viewer?.blocking == nil, author.viewer?.muted != true else { return nil }
        return quote.previewMedia
    }
}

/// Compact reactions already have a button around the preview. The first
/// tap reveals in place, and a subsequent tap follows the usual route.
private struct NotificationPreviewButton<Content: View>: View {
    let blurred: Bool
    var opensProfile = false
    let action: () -> Void
    @ViewBuilder let content: (Bool) -> Content
    @State private var revealed = false

    var body: some View {
        let covered = blurred && !revealed
        Button {
            if covered { revealed = true } else { action() }
        } label: {
            content(covered)
        }
        .accessibilityHint(covered ? "Reveals this media" : opensProfile ? "Opens the profile" : "Opens this post")
    }
}

extension NotificationView {
    // The timestamp sits in a narrow rail. Keep older dates on one line too.
    var compactTime: String {
        guard let indexedAt, let date = parseISODate(indexedAt) else { return "" }
        if -date.timeIntervalSinceNow < 30 * 86400 { return relativeTime(date) }
        return date.formatted(.dateTime.month(.abbreviated).day())
    }

    var shortActivity: String {
        switch reason {
        case "reply": "Replied to you"
        case "mention": "Mention"
        case "quote": "Quote"
        default: "New post"
        }
    }

    var activityLabel: String {
        switch reason {
        case "reply": "Replied to your post"
        case "mention": "Mentioned you"
        case "quote": "Quoted your post"
        default: "New post"
        }
    }

    var activitySymbol: String {
        switch reason {
        case "reply": "bubble.left"
        case "mention": "at"
        case "quote": "quote.opening"
        default: "bell"
        }
    }
}

extension NotificationGroup {
    /// Give each authored post its own boundary. Keep grouped reactions together.
    func showsDivider(after item: NotificationView) -> Bool {
        item.id == items.last?.id || item.postURI == item.uri
    }
}

extension View {
    func notificationRow(unread: Bool = false, isPost: Bool = true,
                         showsDivider: Bool = true) -> some View {
        frame(maxWidth: .infinity, alignment: .leading)
            .overlay(alignment: .bottom) {
                if showsDivider {
                    Divider().allowsHitTesting(false).accessibilityHidden(true)
                }
            }
            .listRowInsets(EdgeInsets())
            .listRowSeparator(.hidden)
            .postListRow(unread: unread, isPost: isPost, endsGroup: false)
    }
}

/// The first New posts row can reach the enclosing List's pan. Give the
/// system's full-width back gesture first refusal for the whole list,
/// without installing another drag or overriding navigation delegates.
private struct NewPostsSwipePriority: UIViewRepresentable {
    func makeUIView(context: Context) -> Probe { Probe() }
    func updateUIView(_ view: Probe, context: Context) {}

    final class Probe: UIView {
        override func didMoveToWindow() {
            super.didMoveToWindow()
            guard window != nil, let nav = pushedController?.navigationController,
                  let back = nav.interactiveContentPopGestureRecognizer else { return }
            var ancestor = superview
            while let view = ancestor {
                if let list = view as? UIScrollView {
                    list.panGestureRecognizer.require(toFail: back)
                    return
                }
                ancestor = view.superview
            }
        }
    }
}

/// Use the feed layout for authored posts and compact rows for reactions and the account sheet.
struct NotificationRows: View {
    let groups: [NotificationGroup]
    let subjects: [String: PostView]
    var compact = false
    var bundlePosts = true
    @State private var expanded: Set<String> = []
    let open: (Destination) -> Void
    @Environment(AppSettings.self) private var settings

    @Environment(SessionStore.self) private var session

    private struct RevealScope: Hashable {
        let viewer: String?
        let uri: String
        let cid: String
        let preference: String
    }

    private func markOpened(_ items: [NotificationView]) {
        guard items.contains(where: session.notificationReads.unread) else { return }
        session.notificationReads.markOpened(items)
        ActivityAlerts.shared.clearNotification()
    }

    private func unread(_ group: NotificationGroup) -> Bool {
        group.items.contains(where: session.notificationReads.unread)
    }

    var body: some View {
        ForEach(groups) { group in
            if bundlePosts, group.first.reason == "subscribed-post" {
                let authors = group.authors(where: session.notificationReads.unread)
                postBundle(group, authors: authors)
                    .notificationRow(unread: !authors.isEmpty)
            } else if group.first.isPostReaction, let uri = group.first.postURI {
                let isUnread = unread(group)
                reaction(group, uri: uri, isUnread: isUnread)
                    .buttonStyle(.plain)
                    .notificationRow(unread: isUnread)
            } else {
                ForEach(group.items) { item in
                    let uri = item.postURI
                    Group {
                        if !bundlePosts, item.reason == "subscribed-post", let post = subjects[item.uri],
                           post.author.did == item.author.did, !isRestricted(item, post) {
                            row(item, uri: uri, in: group)
                                .onScrollVisibilityChange(threshold: 0.25) { visible in
                                    if visible { markOpened([item]) }
                                }
                        } else {
                            row(item, uri: uri, in: group)
                        }
                    }
                    .buttonStyle(.plain)
                    .background {
                        if !bundlePosts, item.reason == "subscribed-post", item.id == groups.first?.first.id {
                            NewPostsSwipePriority().allowsHitTesting(false)
                        }
                    }
                    .notificationRow(unread: session.notificationReads.unread(item), isPost: uri != nil,
                                     showsDivider: group.showsDivider(after: item))
                }
            }
        }
    }

    private func activityIcon(_ group: NotificationGroup, isUnread: Bool) -> some View {
        let style = Self.style(group.first.reason)
        return VStack(spacing: 4) {
            Image(systemName: style.icon)
                .font(.title2.weight(.semibold)).foregroundStyle(style.color)
                .frame(height: compact ? 32 : 40)
            Text(group.first.compactTime).lineLimit(1).minimumScaleFactor(0.7)
                .font(.caption2.monospacedDigit()).foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            if isUnread {
                Circle().fill(.tint).frame(width: 6, height: 6).accessibilityLabel("Unread")
            }
        }
        .frame(width: 40)
    }

    private func reaction(_ group: NotificationGroup, uri: String, isUnread: Bool) -> some View {
        let authors = group.authors
        let count = authors.count - 1
        let others = count == 0 ? "" : count == 1 ? " and 1 other" : " and \(count) others"
        let post = subjects[uri]
        let preview = NotificationPreview(post: post, restricted: isRestricted(group.first, post), preference: settings.nsfw)
        let thumbnail = settings.textOnly ? nil : preview.media?.previewURL
        let limit = compact ? 3 : 6
        let showingAll = expanded.contains(group.id)
        let size: CGFloat = compact ? 32 : 40
        return HStack(alignment: .top, spacing: 10) {
            activityIcon(group, isUnread: isUnread)
            VStack(alignment: .leading, spacing: 6) {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: size, maximum: size), spacing: 5)],
                          alignment: .leading, spacing: 6) {
                    ForEach(authors.prefix(showingAll ? authors.count : limit)) { author in
                        Button { markOpened(group.items); open(.profile(actor: author.did)) } label: {
                            AvatarView(url: author.avatar, size: size)
                        }
                        .accessibilityLabel("Open profile of \(author.name)")
                    }
                    if authors.count > limit {
                        Button {
                            if showingAll { expanded.remove(group.id) } else { expanded.insert(group.id) }
                        } label: {
                            HStack(spacing: 2) {
                                if !showingAll { Text("+\(authors.count - limit)") }
                                Image(systemName: showingAll ? "chevron.up" : "chevron.down")
                            }
                            .font(.caption.weight(.semibold)).lineLimit(1).minimumScaleFactor(0.7)
                            .frame(width: size, height: size).contentShape(Rectangle())
                        }
                        .accessibilityLabel(showingAll ? "Show fewer people" : "Show all \(authors.count) people")
                    }
                }
                NotificationPreviewButton(blurred: preview.policy == .blurMedia && thumbnail != nil) {
                    markOpened(group.items)
                    open(.post(uri: uri))
                } content: { covered in
                    VStack(alignment: .leading, spacing: 4) {
                        Text("\(Text(group.first.author.name).bold())\(others) \(group.summary)")
                            .font(.subheadline)
                        previewContent(group.first, post: post, preview: preview, url: thumbnail, blurred: covered)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .id(RevealScope(viewer: session.activeDid, uri: uri, cid: post?.cid ?? group.first.cid,
                                preference: settings.nsfw.rawValue))
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
    }

    private func postBundle(_ group: NotificationGroup, authors: [ProfileViewBasic]) -> some View {
        let size: CGFloat = compact ? 26 : 32
        return Button {
            open(.newPostNotifications)
        } label: {
            HStack(alignment: .top, spacing: 12) {
                activityIcon(group, isUnread: !authors.isEmpty)
                VStack(alignment: .leading, spacing: 6) {
                    if let first = authors.first {
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: size, maximum: size), spacing: 5)],
                                  alignment: .leading, spacing: 5) {
                            ForEach(authors) { author in
                                AvatarView(url: author.avatar, size: size)
                            }
                        }
                        .accessibilityHidden(true)
                        let others = authors.count - 1
                        let more = others == 0 ? "" : others == 1 ? " and 1 other" : " and \(others) others"
                        Text("New posts from \(Text(first.name).bold())\(more)")
                            .font(.subheadline)
                    } else {
                        Text("New post notifications").font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                Image(systemName: "chevron.right")
                    .font(.caption.bold()).foregroundStyle(.tertiary).padding(.top, 9)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
        .accessibilityHint("Opens all new post notifications")
        .accessibilityIdentifier("new-post-notifications")
    }

    @ViewBuilder
    private func row(_ item: NotificationView, uri: String?, in group: NotificationGroup) -> some View {
        let post = uri.flatMap { subjects[$0] }
        let preview = NotificationPreview(post: post, restricted: isRestricted(item, post), preference: settings.nsfw)
        if !compact, !preview.usesFallback, preview.policy != .hidden,
           let post, post.uri == item.uri, post.author.did == item.author.did {
            ProfilePostRow(item: FeedViewPost(post: post), notification: item)
                .simultaneousGesture(TapGesture().onEnded { markOpened([item]) })
                .id(RevealScope(viewer: session.activeDid, uri: post.uri, cid: post.cid,
                                preference: settings.nsfw.rawValue))
                .overlay(alignment: .topLeading) {
                    if session.notificationReads.unread(item) {
                        Circle().fill(.tint).frame(width: 6, height: 6)
                            .padding(.leading, 4).padding(.top, 27)
                            .accessibilityLabel("Unread").allowsHitTesting(false)
                    }
                }
        } else {
            let thumbnail = settings.textOnly ? nil : preview.media?.previewURL
            NotificationPreviewButton(blurred: preview.policy == .blurMedia && thumbnail != nil, opensProfile: uri == nil) {
                markOpened([item])
                if let uri {
                    open(.post(uri: uri))
                } else {
                    open(.profile(actor: item.author.did))
                }
            } content: { covered in
                HStack(alignment: .top, spacing: 10) {
                    VStack(spacing: 4) {
                        avatar(item)
                        Text(item.compactTime).lineLimit(1).minimumScaleFactor(0.7)
                            .font(.caption2.monospacedDigit()).foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                        if session.notificationReads.unread(item) {
                            Circle().fill(.tint).frame(width: 6, height: 6).accessibilityLabel("Unread")
                        }
                    }
                    .frame(width: 40)
                    VStack(alignment: .leading, spacing: 4) {
                        if uri == item.uri {
                            VStack(alignment: .leading, spacing: 2) {
                                AuthorNameView(author: item.author, font: .subheadline.weight(.semibold))
                                Text(item.shortActivity).font(.footnote).foregroundStyle(.secondary)
                                    .accessibilityLabel(item.activityLabel)
                            }
                        } else {
                            Text("\(Text(item.author.name).bold()) \(group.summary)").font(.subheadline)
                                .frame(minHeight: 36, alignment: .center)
                        }
                        if uri != nil {
                            previewContent(item, post: post, preview: preview, url: thumbnail, blurred: covered)
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
                .contentShape(Rectangle())
            }
            .id(RevealScope(viewer: session.activeDid, uri: uri ?? item.uri, cid: post?.cid ?? item.cid,
                            preference: settings.nsfw.rawValue))
        }
    }

    private func avatar(_ item: NotificationView) -> some View {
        let style = Self.style(item.reason)
        return AvatarView(url: item.author.avatar, size: 36)
            .overlay(alignment: .bottomTrailing) {
                Image(systemName: style.icon).font(.system(size: 10, weight: .bold))
                    .foregroundStyle(style.color).frame(width: 18, height: 18)
                    .background(.background, in: Circle()).offset(x: 3, y: 2)
            }
    }

    private func isRestricted(_ item: NotificationView, _ post: PostView?) -> Bool {
        item.author.viewer?.muted == true || item.author.viewer?.blockedBy == true ||
            item.author.viewer?.blocking != nil || (post.map {
                InteractionStore.shared.isHidden($0.uri) || $0.author.viewer?.muted == true ||
                $0.author.viewer?.blockedBy == true || $0.author.viewer?.blocking != nil
            } ?? false)
    }

    private func previewContent(_ item: NotificationView, post: PostView?, preview: NotificationPreview,
                                url: URL?, blurred: Bool) -> some View {
        let hidden = preview.policy == .hidden
        let media = preview.media
        let text = hidden ? "" : PostImagePolicy.text(post?.text ?? item.record?.text ?? "")
        let large = !compact && preview.usesFallback && item.uri == post?.uri
        let layout = large ? AnyLayout(VStackLayout(alignment: .leading, spacing: 6)) : AnyLayout(HStackLayout(spacing: 12))
        return layout {
            VStack(alignment: .leading, spacing: 4) {
                if hidden {
                    Label("Preview hidden", systemImage: "eye.slash")
                } else if !text.isEmpty {
                    Text(text).lineLimit(2)
                } else {
                    Text(media?.isVideo == true ? "Video" : media == nil ? "View post" : "Photo")
                }
            }
            .font(.subheadline)
            .foregroundStyle(.secondary)
            if !large { Spacer(minLength: 0) }
            if let media, let url {
                let side: CGFloat = preview.policy == .blurMedia ? 80 : 62
                Group {
                    if large {
                        Color.clear.aspectRatio(1.5, contentMode: .fit)
                            .overlay { CachedImage(url: url, targetWidth: 360) }
                    } else {
                        CachedImage(url: url, targetWidth: 84)
                            .frame(width: side, height: side)
                    }
                }
                    .clipped()
                    .blur(radius: blurred ? (large ? 24 : 14) : 0, opaque: true)
                    .overlay {
                        if blurred { BlurRevealLabel(compact: !large) }
                    }
                    .overlay(alignment: .bottomTrailing) {
                        if !blurred && (media.isVideo || media.count > 1) {
                            Image(systemName: media.isVideo ? "play.fill" : "square.stack.fill")
                                .font(.caption2).foregroundStyle(.white).padding(5)
                                .background(.black.opacity(0.62), in: Circle()).padding(4)
                        }
                    }
                    .clipShape(RoundedRectangle(cornerRadius: 10))
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(blurred ? "Media blurred" : media.isVideo ? "Video" : media.count == 1 ? "Photo" : "\(media.count) images")
            }
        }
    }

    private static func style(_ reason: String) -> (icon: String, color: Color) {
        switch reason {
        case "like", "like-via-repost": ("heart.fill", .pink)
        case "repost", "repost-via-repost": ("arrow.2.squarepath", .green)
        case "follow": ("person.badge.plus", .blue)
        case "mention": ("at", .accentColor)
        case "reply": ("bubble.left.fill", .accentColor)
        case "quote": ("quote.opening", .accentColor)
        default: ("bell.fill", .accentColor)
        }
    }
}
