import SwiftUI

/// Reply · repost · quotes · like · save · share. Two dresses for the same actions: a plain icon row
/// directly under a post, and `vertical` — the TikTok-style column down the right-hand side of
/// one-post mode.
struct PostActionCluster: View {
    let post: PostView
    /// Reply means different things per screen: focus the composer, or open the thread.
    let onReply: () -> Void
    /// Runs before the login sheet is presented, so a full-screen pane can step aside first.
    var beforeLogin: () -> Void = {}
    /// One-post mode: a column on the right, big icons with their counts underneath, white
    /// over the picture.
    var vertical = false

    @Environment(SessionStore.self) private var session
    @Environment(Router.self) private var router
    @State private var interactions = InteractionStore.shared
    @State private var boards = BoardsStore.shared
    @State private var showingSave = false

    private var isSaved: Bool { boards.savedUris.contains(post.uri) }

    var body: some View {
        Group {
            if vertical {
                VStack(spacing: 12) { actions }
            } else {
                HStack(spacing: 0) { actions }
                    .frame(maxWidth: .infinity)
            }
        }
        .sheet(isPresented: $showingSave) {
            SaveToBoardSheet(post: post)
                .presentationDetents([.medium, .large])
        }
    }

    @ViewBuilder
    private var actions: some View {
        item("bubble.left", count: post.replyCount, label: "Reply", action: onReply)

        item("arrow.2.squarepath",
             count: interactions.repostCount(for: post),
             tint: interactions.repostUri(for: post) != nil ? .green : nil,
             label: "Repost") {
            guard signedIn else { return }
            Task { await interactions.toggleRepost(post: post, session: session) }
        }

        // Who quoted this post. Quotation marks rather than a speech bubble, so it can't be taken
        // for the comments button beside it. Open to guests too, since it's only reading.
        item("quote.opening", count: post.quoteCount, label: "View quotes") {
            router.push(.quotes(uri: post.uri))
        }

        item(interactions.likeUri(for: post) != nil ? "heart.fill" : "heart",
             count: interactions.likeCount(for: post),
             tint: interactions.likeUri(for: post) != nil ? .pink : nil,
             label: "Like") {
            guard signedIn else { return }
            Task { await interactions.toggleLike(post: post, session: session) }
        }

        item(isSaved ? "bookmark.fill" : "bookmark",
             tint: isSaved ? Color.accentColor : nil,
             label: isSaved ? "Saved to board" : "Save to board") {
            guard signedIn else { return }
            showingSave = true
        }

        if let url = bskyAppUrl(forPost: post.uri, authorHandle: post.author.handle) {
            ShareLink(item: url) {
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

    /// Icons sit over the picture in the column, so they're white there rather than primary.
    private var restingStyle: AnyShapeStyle {
        vertical ? AnyShapeStyle(Color.white) : AnyShapeStyle(.primary)
    }

    private func item(_ system: String, count: Int? = nil, tint: Color? = nil,
                      label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            itemLabel(system, count: count)
        }
        .buttonStyle(.plain)
        .foregroundStyle(tint.map { AnyShapeStyle($0) } ?? restingStyle)
        .accessibilityLabel(label)
    }

    @ViewBuilder
    private func itemLabel(_ system: String, count: Int?) -> some View {
        if vertical {
            VStack(spacing: 2) {
                Image(systemName: system)
                    .font(.system(size: 21, weight: .semibold))
                    .frame(height: 25)
                // Always the same height, so an action without a count keeps the rhythm.
                Text(count.map { $0 > 0 ? compactCount($0) : "" } ?? "")
                    .font(.caption2.weight(.semibold).monospacedDigit())
                    .frame(height: 12)
            }
            .frame(width: 44)
            .shadow(color: .black.opacity(0.45), radius: 3, y: 1)
            .contentShape(Rectangle())
        } else {
            HStack(spacing: 4) {
                Image(systemName: system)
                if let count, count > 0 {
                    Text(compactCount(count))
                        .font(.caption2.weight(.semibold).monospacedDigit())
                }
            }
            .font(.footnote.weight(.semibold))
            .frame(maxWidth: .infinity)
            .padding(.vertical, 6)
            .contentShape(Rectangle())
        }
    }
}
