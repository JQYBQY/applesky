import SwiftUI

/// Bluesky's own private bookmarks.
///
/// These are deliberately *not* artboards. A board is an `app.purplesky.collection` record —
/// public by default, shared with artsky, curated. A bookmark is a private server-side note
/// to yourself that no one else can see and nothing else syncs. Both exist here because they
/// answer different questions: "where do I file this?" and "where was that again?"
struct BookmarksScreen: View {
    @Environment(SessionStore.self) private var session
    @Environment(AppSettings.self) private var settings
    @State private var posts: [FeedViewPost] = []
    @State private var index = PostPageIndex()
    @State private var cursor: String?
    @State private var loading = false
    @State private var error: String?

    var body: some View {
        Group {
            if let error, posts.isEmpty {
                ErrorRetryView(message: error) { await load(reset: true) }
            } else if posts.isEmpty && loading {
                ProgressView()
            } else if posts.isEmpty {
                ContentUnavailableView("No bookmarks", systemImage: "bookmark",
                                       description: Text("Bookmarks you make here or in any other Bluesky app show up in this list, privately."))
            } else {
                MasonryGrid(items: posts,
                            estimatedHeight: { item, w in
                                PostCardView.estimatedHeight(item: item, width: w, cardView: settings.cardView, textOnly: settings.textOnly)
                            },
                            onReachEnd: { Task { await load(reset: false) } }) { item, width in
                    PostCardView(item: item, width: width)
                }
                .refreshable { await load(reset: true) }
            }
        }
        .navigationTitle("Bookmarks")
        .navigationBarTitleDisplayMode(.inline)
        .task { if posts.isEmpty { await load(reset: true) } }
    }

    private func load(reset: Bool) async {
        guard !loading else { return }
        if !reset && cursor == nil && !posts.isEmpty { return }
        loading = true
        defer { loading = false }
        do {
            let page = try await session.withAuthRetry { [cursor = reset ? nil : cursor] t in
                try await BskyAPI.bookmarks(t, cursor: cursor)
            }
            // Deleted or blocked bookmarks come back as stubs with no author; drop them.
            let available = page.bookmarks.compactMap { $0.item?.asPostView }
            let fresh = index.newPosts(available, reset: reset).map { FeedViewPost(post: $0) }
            if reset { posts = fresh } else { posts += fresh }
            cursor = page.bookmarks.isEmpty ? nil : page.cursor
        } catch {
            self.error = friendlyError(error)
        }
    }
}
