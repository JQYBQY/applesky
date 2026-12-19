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
                    Group {
                        if !bundlePosts, item.reason == "subscribed-post", let post = subjects[item.uri],
                           post.author.did == item.author.did, !isRestricted(item, post) {
                            row(item, in: group)
                                .onScrollVisibilityChange(threshold: 0.25) { visible in
                                    if visible { markOpened([item]) }
                                }
                        } else {
                            row(item, in: group)
                        }
                    }
                    .buttonStyle(.plain)
                    .notificationRow(unread: session.notificationReads.unread(item), isPost: item.postURI != nil,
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
        let media = PostMedia.source(post?.embed)
        let policy = NotificationPreviewPolicy.decide(
            restricted: isRestricted(group.first, post), sensitive: post.map { ContentLabels.isNsfw($0) } ?? false,
            preference: settings.nsfw, hasMedia: media != nil)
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
                Button { markOpened(group.items); open(.post(uri: uri)) } label: {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("\(Text(group.first.author.name).bold())\(others) \(group.summary)")
                            .font(.subheadline)
                        preview(group.first, post: post, policy: policy, media: media)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .accessibilityHint("Opens this post")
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
    private func row(_ item: NotificationView, in group: NotificationGroup) -> some View {
        let post = item.postURI.flatMap { subjects[$0] }
        let media = PostMedia.source(post?.embed)
        let policy = NotificationPreviewPolicy.decide(
            restricted: isRestricted(item, post), sensitive: post.map { ContentLabels.isNsfw($0) } ?? false,
            preference: settings.nsfw, hasMedia: media != nil)
        if !compact, policy != .hidden, let post, post.uri == item.uri, post.author.did == item.author.did {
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
            Button {
                markOpened([item])
                if let uri = item.postURI {
                    open(.post(uri: uri))
                } else {
                    open(.profile(actor: item.author.did))
                }
            } label: {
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
                        if item.postURI == item.uri {
                            VStack(alignment: .leading, spacing: 2) {
                                AuthorNameView(author: item.author, font: .subheadline.weight(.semibold))
                                Text(item.shortActivity).font(.footnote).foregroundStyle(.secondary)
                                    .accessibilityLabel(item.activityLabel)
                            }
                        } else {
                            Text("\(Text(item.author.name).bold()) \(group.summary)").font(.subheadline)
                                .frame(minHeight: 36, alignment: .center)
                        }
                        if item.postURI != nil {
                            preview(item, post: post, policy: policy, media: media)
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
                .contentShape(Rectangle())
            }
            .accessibilityHint(item.postURI == nil ? "Opens the profile" : "Opens this post")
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

    private func preview(_ item: NotificationView, post: PostView?, policy: NotificationPreviewPolicy,
                         media: PostMedia.Source?) -> some View {
        let hidden = policy == .hidden
        let blurred = policy == .blurMedia
        let text = hidden ? "" : PostImagePolicy.text(post?.text ?? item.record?.text ?? "")
        return HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                if hidden {
                    Label("Preview hidden", systemImage: "eye.slash")
                } else if !text.isEmpty {
                    Text(text).lineLimit(2)
                } else if item.postURI != nil {
                    Text(media?.isVideo == true ? "Video" : media == nil ? "View post" : "Photo")
                }
            }
            .font(.subheadline)
            .foregroundStyle(.secondary)
            Spacer(minLength: 0)
            if !hidden, !settings.textOnly, let media, let url = media.previewURL {
                CachedImage(url: url, targetWidth: 72)
                    .frame(width: 62, height: 62).clipped()
                    .blur(radius: blurred ? 14 : 0, opaque: true)
                    .overlay {
                        if blurred { Image(systemName: "eye.slash.fill").foregroundStyle(.white).shadow(radius: 2) }
                    }
                    .overlay(alignment: .bottomTrailing) {
                        if media.isVideo || media.count > 1 {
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
