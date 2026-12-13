import SwiftUI

/// Saved posts as a forum: one row per thread, bumped to the top by its most recent reply.
/// The left pane of `HomePager` (swipe right from the feed), and a pushed screen from Boards.
struct SavedThreadsScreen: View {
    /// As a pane it draws its own header and only loads once you swipe toward it; pushed
    /// from Boards it uses the navigation bar and loads on appear.
    var embedded = false
    var isActive = true

    @Environment(SessionStore.self) private var session
    @Environment(Router.self) private var router
    @State private var store = SavedThreadsStore.shared

    var body: some View {
        if embedded {
            body(embedded: true)
                .safeAreaInset(edge: .top, spacing: 0) {
                    PaneHeader {
                        Text("Threads")
                            .font(.headline)
                            .padding(.horizontal, 18)
                            .frame(height: 38)
                            .glassEffect(in: .capsule)
                    }
                }
        } else {
            body(embedded: false)
                .navigationTitle("Threads")
                .navigationBarTitleDisplayMode(.inline)
        }
    }

    @ViewBuilder
    private func body(embedded: Bool) -> some View {
        Group {
            if !session.isLoggedIn {
                SignInPrompt(feature: "Saved threads")
            } else if store.threads.isEmpty && store.isLoading {
                ProgressView("Checking for new replies…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let error = store.error, store.threads.isEmpty {
                ErrorRetryView(message: error) { await store.refresh(session: session) }
            } else if store.threads.isEmpty {
                RefreshablePlaceholder(refresh: { await store.refresh(session: session) }) {
                    ContentUnavailableView("No saved threads", systemImage: "bookmark",
                                           description: Text("Save a post to a board and it shows up here, bumped up whenever someone replies."))
                }
            } else {
                list
            }
        }
        .task(id: "\(session.generation)-\(isActive)") {
            guard isActive else { return }
            await store.loadIfNeeded(session: session)
        }
    }

    private var list: some View {
        List {
            ForEach(store.threads) { thread in
                Button {
                    store.markRead(thread)
                    router.open(thread.root)
                } label: {
                    SavedThreadRow(thread: thread)
                }
                .buttonStyle(.plain)
                .postZoomSource(thread.root.uri)
                .listRowInsets(EdgeInsets(top: 8, leading: 14, bottom: 8, trailing: 14))
                .contextMenu { PostContextMenu(post: thread.root) }
            }
            if store.isLoading {
                HStack {
                    Spacer()
                    ProgressView()
                    Spacer()
                }
                .listRowSeparator(.hidden)
            } else if store.savedCount > store.threads.count {
                Text("Showing the \(store.threads.count) most recently saved of \(store.savedCount). The rest are on their boards.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .center)
                    .listRowSeparator(.hidden)
            }
        }
        .listStyle(.plain)
        .refreshable { await store.refresh(session: session) }
    }
}

/// One forum row: thumbnail, subject line, and the thread's activity on the right.
private struct SavedThreadRow: View {
    let thread: SavedThread

    private var post: PostView { thread.root }
    private var media: PostMedia? { PostMedia.from(post) }

    /// Forum subject line: first line of the post, its alt text, or a placeholder.
    private var subject: String {
        let text = post.text.split(separator: "\n").first.map(String.init)?
            .trimmingCharacters(in: .whitespaces) ?? ""
        if !text.isEmpty { return text }
        if let alt = media?.items.first?.alt, !alt.isEmpty { return alt }
        return media?.isVideo == true ? "Video post" : (media != nil ? "Image post" : "Post")
    }

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            ZStack {
                if let thumb = media?.items.first?.thumbURL {
                    CachedImage(url: thumb, targetWidth: 110)
                        .blur(radius: ContentLabels.isNsfw(post) ? 12 : 0)
                } else {
                    Rectangle().fill(.quaternary)
                        .overlay {
                            Image(systemName: "text.alignleft")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                }
            }
            .frame(width: 54, height: 54)
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))

            VStack(alignment: .leading, spacing: 3) {
                Text(subject)
                    .font(.subheadline.weight(thread.isNew ? .semibold : .regular))
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)

                HStack(spacing: 4) {
                    AvatarView(url: post.author.avatar, size: 14)
                    Text(post.author.name)
                        .lineLimit(1)
                    if let board = thread.boards.first {
                        Text("· \(board)")
                            .lineLimit(1)
                            .foregroundStyle(.tertiary)
                    }
                }
                .font(.caption2)
                .foregroundStyle(.secondary)

                HStack(spacing: 6) {
                    Label(thread.replyCount == 0 ? "No replies" : "\(thread.replyCount)",
                          systemImage: "bubble.left")
                    if let by = thread.lastReplyBy {
                        Text("· \(by.name) replied \(relativeTime(thread.lastActivity))")
                            .lineLimit(1)
                    } else {
                        Text("· \(relativeTime(thread.lastActivity))")
                    }
                }
                .font(.caption2)
                .foregroundStyle(thread.isNew ? AnyShapeStyle(Color.accentColor) : AnyShapeStyle(.secondary))
            }

            Spacer(minLength: 0)

            if thread.isNew {
                Circle()
                    .fill(Color.accentColor)
                    .frame(width: 8, height: 8)
                    .padding(.top, 6)
                    .accessibilityLabel("New replies")
            }
        }
        .contentShape(Rectangle())
    }
}
