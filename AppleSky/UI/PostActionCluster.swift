import SwiftUI

struct QuotePostButton: View {
    let post: PostView
    let beforeLogin: () -> Void
    @Environment(SessionStore.self) private var session
    @Environment(Router.self) private var router

    var body: some View {
        Button("Quote post", systemImage: "quote.opening") {
            guard session.isLoggedIn else { beforeLogin(); router.showingLogin = true; return }
            router.compose(quoting: post)
        }
    }
}

struct PostMoreMenu<Actions: View>: View {
    let post: PostView
    var comment = false
    @ViewBuilder let actions: () -> Actions

    var body: some View {
        Menu(content: actions) {
            Image(systemName: "ellipsis")
                .font(.system(size: 16, weight: .medium))
                .rotationEffect(.degrees(90))
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .menuOrder(.fixed)
        .buttonStyle(.plain)
        .accessibilityLabel("More")
        .accessibilityHint("Actions on the post by @\(post.author.handle)")
        .accessibilityIdentifier(comment ? "comment-more" : "post-more")
    }
}

/// Bound the glyph itself, including wide symbols such as Repost and the custom Share asset.
/// Only the number compresses when the available width is tight.
struct InlineActionLabel: View {
    let system: String
    let count: Int?
    var side: CGFloat = 17
    private var iconSize: CGFloat { system == "SharePlane" ? side + 3 : side }

    var body: some View {
        HStack(spacing: 3) {
            Image.actionIcon(system)
                .resizable()
                .scaledToFit()
                .fontWeight(.medium)
                // The SharePlane asset includes a small transparent inset.
                .frame(width: iconSize, height: iconSize)
            if let count {
                Text(Self.total(count))
                    .font(.caption.weight(.semibold).monospacedDigit())
                    .dynamicTypeSize(...DynamicTypeSize.xxLarge)
                    .lineLimit(1)
                    .allowsTightening(true)
                    .minimumScaleFactor(0.45)
            }
        }
    }

    // Keep precision for small totals and leave the full count in the button's accessibility value.
    static func total(_ count: Int) -> String {
        if count < 1_000 { return String(count) }
        if count < 100_000 { return compactCount(count) }
        return count.formatted(.number.notation(.compactName).precision(.significantDigits(1...3)))
    }
}

/// Share one set of controls across post layouts.
struct PostActionCluster: View {
    let post: PostView
    /// Reply means different things per screen: focus the composer, or open the thread.
    let onReply: () -> Void
    /// Runs before the login sheet is presented, so a full-screen pane can step aside first.
    var beforeLogin: () -> Void = {}
    /// Reels shows compact totals for the actions with public counts.
    var pills = false
    /// Comments, one-column and profile lists use quieter icons.
    var compact = false
    /// The in-app browser keeps six actions within thumb reach.
    var browserDock = false
    var artFeed = false
    /// The single-column Home feed uses smaller glyphs without shrinking touch targets.
    var timeline = false
    /// Reels and comments supply their own trailing menus.
    var showsMore = true
    var comment = false
    var replyDisabled = false
    var replyControls: (() -> Void)? = nil

    @Environment(SessionStore.self) private var session
    @Environment(Router.self) private var router
    @State private var interactions = InteractionStore.shared
    @State private var boards = BoardsStore.shared
    @State private var showingSave = false

    private var isSaved: Bool { boards.membership.contains(post.uri) }

    var body: some View {
        Group {
            if artFeed {
                HStack(spacing: 0) {
                    likeItem
                    replyItem
                    repostMenu
                    shareItem
                    Spacer(minLength: 0)
                    bookmarkItem
                    moreItem
                }
            } else if browserDock {
                HStack(spacing: 0) {
                    replyItem
                    repostMenu
                    likeItem
                    bookmarkItem
                    shareItem
                    moreItem
                }
                .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
            } else if pills {
                pillRow
            } else {
                timelineRow
            }
        }
        .frame(maxWidth: .infinity)
        .sheet(isPresented: $showingSave) {
            SaveToBoardSheet(post: post)
                .presentationDetents([.medium, .large])
        }
    }

    // MARK: Post actions

    private var timelineRow: some View {
        HStack(spacing: 0) {
            replyItem
            repostMenu
            likeItem
            bookmarkItem
            shareItem
            if showsMore { moreItem }
        }
    }

    private var pillRow: some View {
        HStack(spacing: 5) {
            replyItem
            repostMenu
            likeItem
            bookmarkItem
            shareItem
            if showsMore { moreItem }
        }
    }

    // MARK: Controls

    private var replyItem: some View {
        item("bubble.left",
             count: post.replyCount ?? 0,
             label: browserDock ? "Comments" : "Reply",
             action: onReply)
            .disabled(replyDisabled)
    }

    private var moreItem: some View {
        PostMoreMenu(post: post) {
            if let replyControls {
                Button("Reply controls", systemImage: "bubble.left.and.exclamationmark.bubble.right",
                       action: replyControls)
            }
            PostContextMenu(post: post, compact: true, beforeLogin: beforeLogin)
        }
        .foregroundStyle(restingStyle)
    }

    private var likeItem: some View {
        let liked = interactions.likeUri(for: post) != nil
        return item(liked ? "heart.fill" : "heart",
             count: interactions.likeCount(for: post),
             tint: liked ? .pink : nil,
             label: "Like") {
            guard signedIn else { return }
            Task { await interactions.toggleLike(post: post, session: session) }
        }
    }

    private var bookmarkItem: some View {
        item(isSaved ? "bookmark.fill" : "bookmark",
             count: pills ? post.bookmarkCount : nil,
             tint: isSaved ? Color.accentColor : nil,
             label: isSaved ? "Saved to board" : "Save to board") {
            guard signedIn else { return }
            showingSave = true
        }
    }

    /// Keep the confirmation step for public reposts.
    private var repostMenu: some View {
        Menu {
            Button {
                guard signedIn else { return }
                Task { await interactions.toggleRepost(post: post, session: session) }
            } label: {
                Label(interactions.repostUri(for: post) != nil ? "Undo repost" : "Repost",
                      systemImage: "arrow.2.squarepath")
            }
            QuotePostButton(post: post, beforeLogin: beforeLogin)
        } label: {
            itemLabel("arrow.2.squarepath", count: interactions.repostCount(for: post))
        }
        .menuOrder(.fixed)
        .menuStyle(.button)
        .buttonStyle(.plain)
        .foregroundStyle(interactions.repostUri(for: post) != nil ? AnyShapeStyle(Color.green) : restingStyle)
        .accessibilityLabel("Repost")
        .accessibilityValue(String(interactions.repostCount(for: post)))
    }

    @ViewBuilder
    private var shareItem: some View {
        if let url = bskyAppUrl(forPost: post.uri, authorHandle: post.author.handle) {
            Button {
                router.gridShareRequest = GridShareRequest(post: post, url: url,
                    owner: session.activeDid, version: session.generation)
            } label: {
                itemLabel("SharePlane", count: nil)
            }
            .buttonStyle(.plain)
            .foregroundStyle(restingStyle)
            .accessibilityLabel("Share")
        }
    }

    /// True when the action can go ahead; otherwise the login sheet is on its way.
    private var signedIn: Bool {
        guard session.isLoggedIn else {
            beforeLogin()
            router.showingLogin = true
            return false
        }
        return true
    }

    /// Flow pills sit over the picture, so they're white. Compact list rows match X:
    /// quieter icons, with counts still on them.
    private var restingStyle: AnyShapeStyle {
        if pills { return AnyShapeStyle(Color.white) }
        if compact || browserDock || timeline { return AnyShapeStyle(.secondary) }
        return AnyShapeStyle(.primary)
    }

    private func item(_ system: String, count: Int? = nil, tint: Color? = nil,
                      label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            itemLabel(system, count: count)
        }
        .buttonStyle(.plain)
        .foregroundStyle(tint.map { AnyShapeStyle($0) } ?? restingStyle)
        .accessibilityLabel(label)
        .accessibilityValue(count.map { String($0) } ?? "")
    }

    @ViewBuilder
    private func itemLabel(_ system: String, count: Int?) -> some View {
        if artFeed {
            InlineActionLabel(system: system, count: count == 0 ? nil : count, side: 19)
                .padding(.horizontal, 6)
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(Rectangle())
        } else if browserDock {
            BrowserActionLabel(system: system, count: compactCount(count))
        } else if pills {
            InlineActionLabel(system: system, count: count)
                .shadow(color: .black.opacity(0.55), radius: 2)
                .padding(.horizontal, 3)
                .frame(minWidth: 44, maxWidth: count == nil ? 44 : .infinity)
                .frame(height: ReelControlLayout.actionHeight)
                .background(.white.opacity(0.16), in: Capsule())
                .overlay(Capsule().strokeBorder(.white.opacity(0.12), lineWidth: 0.5))
                .contentShape(Rectangle())
        } else {
            let side: CGFloat = timeline || comment ? 17 : 19
            InlineActionLabel(system: system, count: count == 0 ? nil : count, side: side)
                .frame(minWidth: 32, maxWidth: count == nil ? 44 : .infinity, minHeight: 44)
                .contentShape(Rectangle())
        }
    }
}
