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

struct PostShareButton<Caption: View>: View {
    let post: PostView
    var onRequest: ((GridShareRequest) -> Void)? = nil
    @ViewBuilder let caption: () -> Caption

    @Environment(SessionStore.self) private var session
    @Environment(Router.self) private var router

    var body: some View {
        if let url = bskyAppUrl(forPost: post.uri, authorHandle: post.author.handle) {
            Button {
                let request = GridShareRequest(post: post, url: url,
                    owner: session.activeDid, version: session.generation)
                if let onRequest { onRequest(request) }
                else { router.gridShareRequest = request }
            } label: {
                caption()
            }
            .accessibilityLabel("Share")
        }
    }
}

struct PostMoreMenu<Actions: View>: View {
    let post: PostView
    var comment = false
    @ViewBuilder let actions: () -> Actions

    var body: some View {
        ScrollingMenu(content: actions) {
            Image(systemName: "ellipsis")
                .font(.system(size: 16, weight: .medium))
                .rotationEffect(.degrees(90))
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .accessibilityLabel("More")
        .accessibilityHint("Actions on the post by @\(post.author.handle)")
        .accessibilityIdentifier(comment ? "comment-more" : "post-more")
    }
}

extension PostView {
    var visibleBookmarkCount: Int? {
        guard let bookmarkCount, bookmarkCount > 0 else { return nil }
        return bookmarkCount
    }
}

/// Bound the glyph itself, including wide symbols such as Repost and the custom Share asset.
/// Only the number compresses when the available width is tight.
struct InlineActionLabel: View {
    let system: String
    let count: Int?
    var side: CGFloat = 17
    var matchHeight = false
    var pill = false
    private var iconSize: CGFloat { system == "SharePlane" ? side + 3 : side }

    var body: some View {
        HStack(spacing: 3) {
            Image.actionIcon(system)
                .resizable()
                .scaledToFit()
                .fontWeight(.medium)
                // The SharePlane asset includes a small transparent inset.
                // The wide repost arrows need their natural width to reach the same height.
                .frame(width: matchHeight ? nil : iconSize, height: iconSize)
                .fixedSize(horizontal: matchHeight, vertical: false)
            if let count {
                Text(Self.total(count))
                    .font((pill ? Font.footnote : .subheadline).weight(.semibold).monospacedDigit())
                    .dynamicTypeSize(...DynamicTypeSize.xLarge)
                    .lineLimit(1)
                    .allowsTightening(true)
                    .minimumScaleFactor(pill ? 0.45 : 0.55)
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

/// Reserve the natural width of each count before allocating any optional gaps.
/// Only the space above a 44pt target compresses on small screens.
private struct PostActionLayout: Layout {
    let pills: Bool
    let showsMore: Bool

    struct Cache {
        var widths: [CGFloat] = []
        var total: CGFloat = 0
        var height: CGFloat = 44
    }

    func makeCache(subviews: Subviews) -> Cache {
        var cache = Cache()
        for button in subviews {
            let size = button.sizeThatFits(.unspecified)
            let width = max(44, ceil(size.width))
            cache.widths.append(width)
            cache.total += width
            cache.height = max(cache.height, size.height)
        }
        return cache
    }

    private func requiredGaps(_ count: Int) -> CGFloat {
        pills ? CGFloat(max(0, count - (showsMore ? 2 : 1))) * 4 : 0
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout Cache) -> CGSize {
        let gaps = requiredGaps(subviews.count)
        let width = proposal.width.flatMap { $0.isFinite ? $0 : nil } ?? cache.total + gaps
        return CGSize(width: max(width, CGFloat(subviews.count) * 44 + gaps), height: cache.height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout Cache) {
        let trailingAction = subviews.count - (showsMore ? 2 : 1)
        let extra = cache.total - 44 * CGFloat(subviews.count)
        let slack = bounds.width - requiredGaps(subviews.count) - cache.total
        let scale = extra > 0 ? min(1, max(0, 1 + slack / extra)) : 1
        // Give spare width to the four counted capsules instead of growing
        // the gaps or indenting the row. Share and More keep their own targets.
        let pillExtra = pills ? max(0, slack) / CGFloat(max(1, trailingAction)) : 0
        let inset = pills ? 0 : min(8, max(0, slack / CGFloat(max(1, trailingAction))))
        let gap: CGFloat = pills ? 4 : min(16, max(0, slack - inset) / CGFloat(max(1, trailingAction - 1)))
        var x = bounds.minX + inset
        for i in subviews.indices {
            let width = 44 + (cache.widths[i] - 44) * scale + (i < trailingAction ? pillExtra : 0)
            if i == trailingAction { x = bounds.maxX - width - (showsMore ? 44 : 0) }
            subviews[i].place(at: CGPoint(x: x, y: bounds.midY), anchor: .leading,
                              proposal: ProposedViewSize(width: width, height: bounds.height))
            x += width + (i < trailingAction ? gap : 0)
        }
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
    @State private var showingSave = false

    var body: some View {
        let state = interactions.actionState(for: post)
        Group {
            if browserDock {
                actionRow(state).dynamicTypeSize(...DynamicTypeSize.xxxLarge)
            } else {
                actionRow(state)
            }
        }
        .frame(maxWidth: .infinity)
        .sheet(isPresented: $showingSave) {
            SaveToBoardSheet(post: post)
                .presentationDetents([.medium, .large])
        }
    }

    // MARK: Post actions

    private func actionRow(_ state: InteractionStore.ActionState) -> some View {
        PostActionLayout(pills: pills, showsMore: showsMore) {
            likeItem(state)
            repostMenu(state)
            replyItem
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

    private func likeItem(_ state: InteractionStore.ActionState) -> some View {
        let liked = state.liked
        return item(liked ? "heart.fill" : "heart",
             count: state.likes,
             tint: liked ? .pink : nil,
             label: "Like") {
            guard signedIn else { return }
            Task { await interactions.toggleLike(post: post, session: session) }
        }
    }

    private var bookmarkItem: some View {
        let saved = interactions.bookmarked(post)
        let count = interactions.bookmarkCount(post)
        return SaveGesture(saved: saved, tap: {
            guard signedIn else { return }
            Task { await interactions.toggleBookmark(post, session: session) }
        }, hold: {
            guard signedIn else { return }
            showingSave = true
        }) {
            itemLabel(saved ? "bookmark.fill" : "bookmark", count: count)
                .foregroundStyle(saved ? AnyShapeStyle(Color.accentColor) : restingStyle)
        }
        .accessibilityValue(count.map { String($0) } ?? "")
    }

    /// Keep the confirmation step for public reposts.
    private func repostMenu(_ state: InteractionStore.ActionState) -> some View {
        Menu {
            Button {
                guard signedIn else { return }
                Task { await interactions.toggleRepost(post: post, session: session) }
            } label: {
                Label(state.reposted ? "Undo repost" : "Repost",
                      systemImage: "arrow.2.squarepath")
            }
            QuotePostButton(post: post, beforeLogin: beforeLogin)
        } label: {
            itemLabel("arrow.2.squarepath", count: state.reposts)
        }
        .menuOrder(.fixed)
        .menuStyle(.button)
        .buttonStyle(.plain)
        .foregroundStyle(state.reposted ? AnyShapeStyle(Color.green) : restingStyle)
        .accessibilityLabel("Repost")
        .accessibilityValue(String(state.reposts))
    }

    private var shareItem: some View {
        PostShareButton(post: post) {
            itemLabel("SharePlane", count: nil)
        }
        .buttonStyle(.plain)
        .foregroundStyle(restingStyle)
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
        let visibleCount = count == 0 && !pills ? nil : count
        if browserDock {
            BrowserActionLabel(system: system, count: visibleCount)
        } else if pills {
            InlineActionLabel(system: system, count: count, pill: true)
                .shadow(color: .black.opacity(0.55), radius: 2)
                .padding(.horizontal, 8)
                .frame(minWidth: 44, maxWidth: .infinity)
                .reelActionPill()
        } else {
            let side: CGFloat = timeline || comment ? 17 : 19
            InlineActionLabel(system: system, count: visibleCount, side: side,
                              matchHeight: artFeed && system == "arrow.2.squarepath")
                .padding(.horizontal, 2)
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(Rectangle())
        }
    }
}

extension View {
    func reelActionPill() -> some View {
        frame(height: ReelControlLayout.actionPillHeight)
            .background(.white.opacity(0.16), in: Capsule())
            .overlay(Capsule().strokeBorder(.white.opacity(0.12), lineWidth: 0.5))
            .frame(height: ReelControlLayout.actionHeight)
            .contentShape(Rectangle())
    }
}
