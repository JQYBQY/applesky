import SwiftUI

/// Lightweight rows shared by the account preview and the Notifications tab.
struct NotificationRows: View {
    let notifications: [NotificationView]
    let subjects: [String: PostView]
    let open: (Destination) -> Void
    @Environment(AppSettings.self) private var settings

    var body: some View {
        ForEach(NotificationGroup.group(notifications)) { group in
            ForEach(group.items) { item in
                Button {
                    if let uri = item.postURI {
                        open(.post(uri: uri))
                    } else {
                        open(.profile(actor: item.author.did))
                    }
                } label: {
                    VStack(alignment: .leading, spacing: 8) {
                        if item.id == group.first.id { header(group) }
                        preview(item)
                            .padding(.leading, 46)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .listRowBackground(item.isRead == false ? Color.accentColor.opacity(0.06) : nil)
                .accessibilityHint(item.postURI == nil ? "Opens the profile" : "Opens this post")
            }
        }
    }

    private func header(_ group: NotificationGroup) -> some View {
        let author = group.first.author
        let style = Self.style(group.id.reason)
        return HStack(spacing: 10) {
            AvatarView(url: author.avatar, size: 36)
                .overlay(alignment: .bottomTrailing) {
                    Image(systemName: style.icon).font(.system(size: 10, weight: .bold))
                        .foregroundStyle(style.color).frame(width: 18, height: 18)
                        .background(.background, in: Circle()).offset(x: 3, y: 2)
                }
            Text("\(Text(author.name).bold())\(author.verification?.shows == true ? Text(" \(Image(systemName: "checkmark.circle.fill"))").foregroundColor(.accentColor) : Text("")) \(group.summary)")
                .font(.subheadline).lineLimit(3)
        }
    }

    private func preview(_ item: NotificationView) -> some View {
        let post = item.postURI.flatMap { subjects[$0] }
        let media = post.flatMap { PostMedia.from($0) }
        let hidden = item.author.viewer?.muted == true || item.author.viewer?.blockedBy == true ||
            item.author.viewer?.blocking != nil || (post.map {
                InteractionStore.shared.isHidden($0.uri) || $0.author.viewer?.muted == true ||
                $0.author.viewer?.blockedBy == true || $0.author.viewer?.blocking != nil ||
                (settings.nsfw != .nsfw && ContentLabels.isNsfw($0))
            } ?? false)
        let text = PostImagePolicy.text(post?.text ?? item.record?.text ?? "")
        return HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                if hidden {
                    Label("Preview hidden", systemImage: "eye.slash")
                } else if !text.isEmpty {
                    Text(text).lineLimit(2)
                } else if item.postURI != nil {
                    Text(media?.isVideo == true ? "Video" : media == nil ? "View post" : "Photo")
                }
                HStack(spacing: 5) {
                    if item.isRead == false {
                        Circle().fill(.tint).frame(width: 6, height: 6).accessibilityLabel("Unread")
                    }
                    Text(relativeTime(item.indexedAt)).font(.caption2).foregroundStyle(.secondary)
                }
            }
            .font(.subheadline)
            .foregroundStyle(.secondary)
            Spacer(minLength: 0)
            if !hidden, let media, let first = media.items.first, let url = first.thumbURL ?? first.fullURL {
                CachedImage(url: url, targetWidth: 72)
                    .frame(width: 62, height: 62).clipped()
                    .overlay(alignment: .bottomTrailing) {
                        if media.isVideo || media.items.count > 1 {
                            Image(systemName: media.isVideo ? "play.fill" : "square.stack.fill")
                                .font(.caption2).foregroundStyle(.white).padding(5)
                                .background(.black.opacity(0.62), in: Circle()).padding(4)
                        }
                    }
                    .clipShape(RoundedRectangle(cornerRadius: 10))
                    .accessibilityLabel(media.isVideo ? "Video" : media.items.count == 1 ? "Photo" : "\(media.items.count) images")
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
