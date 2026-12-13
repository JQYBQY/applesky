import SwiftUI

/// Under a post: reply · repost · (quotes) · like in equal left-aligned slots across the
/// row, with bookmark · share hugging the trailing edge — the same rhythm X uses.
struct PostActionCluster: View {
    let post: PostView
    /// Reply means different things per screen: focus the composer, or open the thread.
    let onReply: () -> Void
    /// Runs before the login sheet is presented, so a full-screen pane can step aside first.
    var beforeLogin: () -> Void = {}
    /// Flow: a row of dark capsules under the caption, icon (+ count) inside each.
    var pills = false
    /// Comments, one-column and profile lists use quieter icons.
    var compact = false
    /// The in-app browser keeps five large actions within thumb reach.
    var browserDock = false

    @Environment(SessionStore.self) private var session
    @Environment(Router.self) private var router
    @State private var interactions = InteractionStore.shared
    @State private var boards = BoardsStore.shared
    @State private var showingSave = false

    private var isSaved: Bool { boards.savedUris.contains(post.uri) }

    var body: some View {
        Group {
            if browserDock {
                HStack(spacing: 0) {
                    replyItem
                    repostMenu
                    likeItem
                    bookmarkItem
                    shareItem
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

    // MARK: Timeline / detail — X-style equal slots, icons flush-left in each

    /// Reply · repost · quotes · like stretch evenly; bookmark · share sit on the right.
    private var timelineRow: some View {
        HStack(spacing: 0) {
            slot(replyItem)
            slot(repostMenu)
            slot(quotesItem)
            slot(likeItem)

            // Trailing pair — natural width, not a flex slot, so the left actions keep
            // even pacing across the remaining space.
            HStack(spacing: compact ? 4 : 14) {
                bookmarkItem
                shareItem
            }
        }
    }

    /// One equal column; icon + count hug the leading edge the way X lays them out.
    private func slot<V: View>(_ view: V) -> some View {
        view
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
    }

    // MARK: Flow pills

    /// Engagement pills hug the leading edge; bookmark · share stay on the trailing edge.
    /// Each pill is `fixedSize` so counts never wrap onto a second line when the row is tight.
    private var pillRow: some View {
        HStack(spacing: 6) {
            replyItem
            repostMenu
            quotesItem
            likeItem
            Spacer(minLength: 6)
            bookmarkItem
            shareItem
        }
    }

    // MARK: Controls

    private var replyItem: some View {
        item("bubble.left",
             count: pills ? nil : post.replyCount,
             label: browserDock ? "Comments" : "Reply",
             action: onReply)
    }

    private var quotesItem: some View {
        item("quote.opening", count: post.quoteCount, label: "View quotes") {
            router.push(.quotes(uri: post.uri))
        }
    }

    private var likeItem: some View {
        item(interactions.likeUri(for: post) != nil ? "heart.fill" : "heart",
             count: interactions.likeCount(for: post),
             tint: interactions.likeUri(for: post) != nil ? .pink : nil,
             label: "Like") {
            guard signedIn else { return }
            Task { await interactions.toggleLike(post: post, session: session) }
        }
    }

    private var bookmarkItem: some View {
        item(isSaved ? "bookmark.fill" : "bookmark",
             tint: isSaved ? Color.accentColor : nil,
             label: isSaved ? "Saved to board" : "Save to board") {
            guard signedIn else { return }
            showingSave = true
        }
    }

    /// Repost or quote, chosen from a menu the way Bluesky offers it. Quoting opens the
    /// composer with the post attached, so you write what goes with it.
    private var repostMenu: some View {
        Menu {
            Button {
                guard signedIn else { return }
                Task { await interactions.toggleRepost(post: post, session: session) }
            } label: {
                Label(interactions.repostUri(for: post) != nil ? "Undo repost" : "Repost",
                      systemImage: "arrow.2.squarepath")
            }
            Button {
                guard signedIn else { return }
                router.compose(quoting: post)
            } label: {
                Label("Quote post", systemImage: "quote.opening")
            }
        } label: {
            itemLabel("arrow.2.squarepath", count: interactions.repostCount(for: post))
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .foregroundStyle(interactions.repostUri(for: post) != nil ? AnyShapeStyle(Color.green) : restingStyle)
        .accessibilityLabel("Repost")
        .accessibilityValue(browserDock ? String(interactions.repostCount(for: post)) : "")
    }

    @ViewBuilder
    private var shareItem: some View {
        if let url = bskyAppUrl(forPost: post.uri, authorHandle: post.author.handle) {
            Menu {
                ShareLink(item: url) { Label("Share link", systemImage: "link") }
                if PostImagePolicy.allows(post) {
                    Button("Share as image", systemImage: "photo") { router.postImageRequest = post }
                }
            } label: {
                itemLabel("square.and.arrow.up", count: nil)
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
        if compact || browserDock { return AnyShapeStyle(.secondary) }
        return AnyShapeStyle(.primary)
    }

    private func item(_ system: String, count: Int? = nil, tint: Color? = nil,
                      label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            itemLabel(system, count: count, tint: tint)
        }
        .buttonStyle(.plain)
        .foregroundStyle(pills ? restingStyle : (tint.map { AnyShapeStyle($0) } ?? restingStyle))
        .accessibilityLabel(label)
        .accessibilityValue(browserDock ? count.map { String($0) } ?? "" : "")
    }

    @ViewBuilder
    private func itemLabel(_ system: String, count: Int?, tint: Color? = nil) -> some View {
        if browserDock {
            BrowserActionLabel(system: system, count: compactCount(count))
        } else if pills {
            // Compact capsules — big padding was leaving empty space and squeezing
            // counts into a second line (e.g. "419" reading as 41 / 9).
            HStack(spacing: 3) {
                Image(systemName: system)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(tint.map { AnyShapeStyle($0) } ?? restingStyle)
                if let count, count > 0 {
                    Text(compactCount(count))
                        .font(.caption2.weight(.semibold).monospacedDigit())
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .background(Color.white.opacity(0.16), in: Capsule())
            .contentShape(Capsule())
            .fixedSize()
        } else {
            // Icon + count hug leading; the slot frame supplies the equal column width.
            // Centering inside the slot was what made the pacing look off.
            HStack(spacing: 4) {
                Image(systemName: system)
                    .font(.system(size: compact ? 16 : 15, weight: .medium))
                    .frame(width: 20, height: 20)
                if let count, count > 0 {
                    Text(compactCount(count))
                        .font(.caption2.weight(.medium).monospacedDigit())
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                }
            }
            // Keep a tappable area inside the button even with no count.
            .frame(minWidth: compact ? 32 : nil, minHeight: compact ? 36 : 32,
                   alignment: compact && count == nil ? .center : .leading)
            .contentShape(Rectangle())
        }
    }
}
