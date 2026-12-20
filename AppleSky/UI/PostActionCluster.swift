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

struct PostHeaderActions<Actions: View>: View {
    let post: PostView
    var showWatch = true
    var comment = false
    @ViewBuilder let actions: () -> Actions

    var body: some View {
        HStack(spacing: 0) {
            if showWatch { WatchButton(post: post) }
            Menu(content: actions) {
                Image(systemName: "ellipsis")
                    .font(.system(size: 17, weight: .medium))
                    .rotationEffect(.degrees(90))
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .menuOrder(.fixed)
            .accessibilityLabel("More")
            .accessibilityHint("Actions on the post by @\(post.author.handle)")
            .accessibilityIdentifier(comment ? "comment-more" : "post-more")
        }
        .buttonStyle(.plain)
    }
}

extension PostHeaderActions where Actions == PostContextMenu {
    init(post: PostView, showWatch: Bool = true) {
        self.init(post: post, showWatch: showWatch) { PostContextMenu(post: post, compact: true) }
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
    /// Omit More when the header already provides it.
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
        Menu {
            if let replyControls {
                Button("Reply controls", systemImage: "bubble.left.and.exclamationmark.bubble.right",
                       action: replyControls)
            }
            PostContextMenu(post: post, compact: true, beforeLogin: beforeLogin)
        } label: { itemLabel("ellipsis", count: nil) }
        .menuOrder(.fixed)
        .buttonStyle(.plain)
        .foregroundStyle(restingStyle)
        .accessibilityLabel("More")
        .accessibilityHint("Actions on the post by @\(post.author.handle)")
        .accessibilityIdentifier("post-more")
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
            itemLabel(system, count: count, tint: tint)
        }
        .buttonStyle(.plain)
        .foregroundStyle(tint.map { AnyShapeStyle($0) } ?? restingStyle)
        .accessibilityLabel(label)
        .accessibilityValue(count.map { String($0) } ?? "")
    }

    @ViewBuilder
    private func itemLabel(_ system: String, count: Int?, tint: Color? = nil) -> some View {
        if artFeed {
            HStack(spacing: 4) {
                Image.actionIcon(system)
                    .font(.system(size: 23))
                    .fixedSize()
                if let count, count > 0 {
                    Text(compactCount(count))
                        .font(.subheadline.weight(.medium))
                        .lineLimit(1)
                        .minimumScaleFactor(0.65)
                }
            }
            .padding(.horizontal, 4)
            .frame(minWidth: 44, minHeight: 44)
            .contentShape(Rectangle())
        } else if browserDock {
            BrowserActionLabel(system: system, count: compactCount(count))
        } else if pills {
            let icon = Image.actionIcon(system).font(.system(size: 19, weight: .medium))
            Group {
                if let count {
                    let number = Text(count == 0 ? "0" : compactCount(count))
                        .font(.caption.weight(.semibold).monospacedDigit()).lineLimit(1)
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 4) { icon; number }.fixedSize()
                        VStack(spacing: 1) { icon; number.minimumScaleFactor(0.65) }
                    }
                } else { icon }
            }
            .shadow(color: .black.opacity(0.55), radius: 2)
            .padding(.horizontal, 5)
            .frame(minWidth: 44, maxWidth: count == nil ? 44 : .infinity)
            .frame(height: ReelControlLayout.actionHeight)
            .background(.white.opacity(0.16), in: Capsule())
            .overlay(Capsule().strokeBorder(.white.opacity(0.12), lineWidth: 0.5))
            .contentShape(Rectangle())
        } else {
            actionContents(system, count: count, tint: tint)
                .frame(minWidth: 32, maxWidth: count == nil ? 44 : .infinity, minHeight: 44)
                .contentShape(Rectangle())
        }
    }

    /// Keep the icon full size. On narrow screens and deep replies, move the count
    /// underneath instead of truncating a number or shrinking the entire button.
    @ViewBuilder
    private func actionContents(_ system: String, count: Int?, tint: Color?) -> some View {
        let small = timeline || comment
        let side: CGFloat = small ? 20 : 24
        let pointSize: CGFloat = small ? 17 : (compact ? 20 : 22)
        // SharePlane has a 22 pt canvas with about 19 pt of visible ink.
        // SF Symbols otherwise draw the bookmark taller at the same font size.
        let icon = Group {
            if !small && !compact && (system == "bookmark" || system == "bookmark.fill") {
                Image(systemName: system).resizable().scaledToFit().frame(height: 19)
            } else {
                Image.actionIcon(system)
            }
        }
            .font(.system(size: pointSize, weight: small ? .regular : .medium))
            .foregroundStyle(tint.map { AnyShapeStyle($0) } ?? restingStyle)
            .rotationEffect(.degrees(system == "ellipsis" ? 90 : 0))
            .frame(width: side, height: side)
        if let count, count > 0 {
            let number = Text(compactCount(count))
                .font((small ? Font.caption2 : Font.caption).weight(.semibold).monospacedDigit())
                .lineLimit(1)
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 3) { icon; number }.fixedSize()
                VStack(spacing: 0) {
                    icon
                    number.minimumScaleFactor(0.65)
                }
            }
        } else {
            icon
        }
    }
}
