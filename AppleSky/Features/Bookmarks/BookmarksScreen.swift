import SwiftUI

/// Bluesky's own private bookmarks.
///
/// Artboards have a separate profile visibility flag and use public records.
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
            let visible = posts.filter { InteractionStore.shared.bookmarked($0.post) && !InteractionStore.shared.isHidden($0.post.uri) && !settings.hidesAsNsfw($0.post) }
            if let error, visible.isEmpty {
                ErrorRetryView(message: error) { await load(reset: true) }
            } else if visible.isEmpty && loading {
                ProgressView()
            } else if visible.isEmpty, let cursor {
                Button("Load older bookmarks") { Task { await load(reset: false) } }
                    .task(id: cursor) { await load(reset: false) }
            } else if visible.isEmpty {
                ContentUnavailableView("No bookmarks", systemImage: "bookmark",
                                       description: Text("Bookmarks you make here or in any other Bluesky app show up in this list, privately."))
            } else {
                MasonryGrid(items: visible,
                            onReachEnd: { Task { await load(reset: false) } }) { item, width in
                    PostCardView(item: item, width: width)
                }
                .refreshable { await load(reset: true) }
            }
        }
        .navigationTitle("Recently saved")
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
            let available: [PostView] = page.bookmarks.compactMap {
                guard var post = $0.item?.asPostView, !settings.hidesAsNsfw(post) else { return nil }
                if post.viewer == nil { post.viewer = ViewerState() }
                post.viewer?.bookmarked = true
                return post
            }
            let fresh = index.newPosts(available, reset: reset).map { FeedViewPost(post: $0) }
            if reset { posts = fresh } else { posts += fresh }
            cursor = page.bookmarks.isEmpty || (!reset && page.cursor == cursor) ? nil : page.cursor
        } catch {
            self.error = friendlyError(error)
        }
    }
}
