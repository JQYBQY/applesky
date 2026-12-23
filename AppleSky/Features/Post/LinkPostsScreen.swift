import SwiftUI

/// Flatten a fetched discussion once, preserving preorder and the existing
/// depth limits. Expanding a sibling no longer rebuilds this entire tree.
struct LinkReplyRow {
    let post: PostView
    let indent: Int

    static func rows(_ thread: ThreadView) -> [Self] {
        var rows: [Self] = []
        func visit(_ nodes: [ThreadView], depth: Int) {
            for node in nodes {
                guard let post = node.post else { continue }
                rows.append(Self(post: post, indent: min(depth, 5)))
                if depth < 8, let children = node.replies {
                    visit(children, depth: depth + 1)
                }
            }
        }
        visit(thread.replies ?? [], depth: 0)
        return rows
    }
}

/// Every post that shares a given URL, with expandable reply threads — Reddit-style
/// browsing of how a link is circulating on Bluesky.
struct LinkPostsScreen: View {
    let urlString: String

    @Environment(SessionStore.self) private var session
    @Environment(Router.self) private var router

    @State private var posts: [PostView] = []
    @State private var index = PostPageIndex()
    @State private var cursor: String?
    @State private var loading = false
    @State private var error: String?
    @State private var sort: Sort = .newest
    @State private var expanded: Set<String> = []
    @State private var threads: [String: [LinkReplyRow]] = [:]
    @State private var loadingThread: Set<String> = []
    @State private var threadErrors: [String: String] = [:]

    private var url: URL? { URL(string: urlString) }

    private enum Sort: String, CaseIterable, Identifiable {
        case newest, oldest, top
        var id: String { rawValue }
        var label: String {
            switch self {
            case .newest: "Newest"
            case .oldest: "Oldest"
            case .top: "Top"
            }
        }
        var apiSort: String { self == .top ? "top" : "latest" }
    }

    var body: some View {
        List {
            header
            ForEach(displayedPosts) { post in
                Section {
                    shareRow(post)
                        .postListRow()
                    if expanded.contains(post.uri) {
                        threadRows(for: post)
                    }
                }
            }
            if cursor != nil {
                if let error {
                    Button(error) { Task { await loadMore() } }
                        .frame(maxWidth: .infinity)
                } else if loading {
                    ProgressView().frame(maxWidth: .infinity)
                }
            }
        }
        .preloadPostPage(cursor: error == nil ? cursor : nil) { await loadMore() }
        .listStyle(.plain)
        .postListCanvas()
        .navigationTitle("Link discussion")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Picker("Sort", selection: $sort) {
                    ForEach(Sort.allCases) { Text($0.label).tag($0) }
                }
                .pickerStyle(.menu)
            }
        }
        .onChange(of: sort) { _, _ in Task { await reload() } }
        .overlay {
            if let error, posts.isEmpty {
                ErrorRetryView(message: error) { await reload() }
            } else if posts.isEmpty && !loading && error == nil {
                ContentUnavailableView("No posts with this link yet",
                                       systemImage: "link",
                                       description: Text("Bluesky search may still be catching up."))
                    .scrollablePlaceholder()
            }
        }
        .task { if posts.isEmpty { await reload() } }
    }

    private var displayedPosts: [PostView] {
        switch sort {
        case .newest, .top: return posts
        case .oldest:
            return posts.sorted {
                ($0.record?.createdAt ?? $0.indexedAt ?? "") < ($1.record?.createdAt ?? $1.indexedAt ?? "")
            }
        }
    }

    @ViewBuilder
    private var header: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let url {
                Link(destination: url) {
                    Text(url.absoluteString)
                        .font(.footnote)
                        .foregroundStyle(.tint)
                        .lineLimit(3)
                        .multilineTextAlignment(.leading)
                }
            } else {
                Text(urlString)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            Text("\(posts.count)\(cursor == nil ? "" : "+") posts sharing this link. Expand one to read its replies.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .padding(.vertical, 4)
        .listRowSeparator(.hidden)
    }

    @ViewBuilder
    private func shareRow(_ post: PostView) -> some View {
        let openProfile = { router.push(.profile(actor: post.author.did)) }
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                FollowableAvatar(author: post.author, size: 36, openProfile: openProfile)

                VStack(alignment: .leading, spacing: 2) {
                    Button(action: openProfile) {
                        AuthorNameView(author: post.author, font: .subheadline.weight(.semibold), badgeSize: 12)
                    }
                    .buttonStyle(.plain)
                    HStack(spacing: 4) {
                        Button(action: openProfile) {
                            Text(verbatim: "@\(post.author.handle)")
                        }
                        .buttonStyle(.plain)
                        Text("·")
                        Text(relativeTime(post.record?.createdAt ?? post.indexedAt))
                        if post.record?.reply != nil {
                            Text("·")
                            Text("reply")
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1)
                                .background(.quaternary, in: Capsule())
                        }
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                }
                Spacer(minLength: 0)
                WatchButton(post: post)
            }

            if !post.text.isEmpty {
                PostTextView(text: post.text, facets: post.record?.facets, font: .body,
                             sourcePost: post,
                             translationID: post.uri, translationLangs: post.record?.langs)
                    .doubleTapToLike(post)
            }

            HStack(spacing: 16) {
                Button {
                    toggleExpanded(post)
                } label: {
                    Label(expandedLabel(for: post),
                          systemImage: expanded.contains(post.uri) ? "chevron.up" : "bubble.left.and.bubble.right")
                }
                .buttonStyle(.plain)

                Button {
                    router.open(post)
                } label: {
                    Label("Open thread", systemImage: "arrow.up.right.square")
                }
                .buttonStyle(.plain)
                Spacer(minLength: 0)
                ScrollingMenu { PostContextMenu(post: post) } label: {
                    Image(systemName: "ellipsis").rotationEffect(.degrees(90)).frame(width: 36, height: 36).contentShape(Rectangle())
                }.accessibilityLabel("More")
            }
            .font(.caption.weight(.semibold))
            .foregroundStyle(.secondary)
            .padding(.top, 2)
        }
        .padding(.vertical, 6)
        .contentShape(Rectangle())
        .onTapGesture { router.open(post) }
        .contextMenu { PostContextMenu(post: post) }
        .listRowSeparator(.hidden)
    }

    @ViewBuilder
    private func threadRows(for post: PostView) -> some View {
        if loadingThread.contains(post.uri), threads[post.uri] == nil {
            ProgressView()
                .frame(maxWidth: .infinity)
                .padding(.vertical, 8)
                .listRowSeparator(.hidden)
        } else if let message = threadErrors[post.uri], threads[post.uri] == nil {
            Text(message)
                .font(.caption)
                .foregroundStyle(.secondary)
                .listRowSeparator(.hidden)
        } else if let replies = threads[post.uri] {
            if replies.isEmpty {
                Text("No replies yet")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.leading, 12)
                    .listRowSeparator(.hidden)
            } else {
                ForEach(replies.enumerated(), id: \.offset) { _, row in
                    CompactPostRow(post: row.post, indent: row.indent)
                        .postListRow()
                        .listRowInsets(EdgeInsets(top: 4, leading: 8, bottom: 4, trailing: 12))
                        .listRowSeparator(.hidden)
                }
            }
        }
    }

    private func expandedLabel(for post: PostView) -> String {
        let count = post.replyCount ?? 0
        if expanded.contains(post.uri) { return "Hide replies" }
        if count == 0 { return "Replies" }
        return "\(count) \(count == 1 ? "reply" : "replies")"
    }

    private func toggleExpanded(_ post: PostView) {
        if expanded.contains(post.uri) {
            expanded.remove(post.uri)
            return
        }
        expanded.insert(post.uri)
        if threads[post.uri] == nil {
            Task { await loadThread(post.uri) }
        }
    }

    private func reload() async {
        posts = []
        cursor = nil
        error = nil
        await loadMore()
    }

    private func loadMore() async {
        guard !loading else { return }
        loading = true
        defer { loading = false }
        let searchURL = url.map { PostLinks.canonical($0).absoluteString } ?? urlString
        do {
            let page = try await session.withAuthRetry { [cursor, sort] t in
                try await BskyAPI.searchPosts(t, q: "*", sort: sort.apiSort,
                                             url: searchURL, limit: 25, cursor: cursor)
            }
            let fresh = index.newPosts(page.posts, reset: cursor == nil)
            posts += fresh
            cursor = page.posts.isEmpty || page.cursor == cursor ? nil : page.cursor
            error = nil
        } catch {
            self.error = friendlyError(error)
        }
    }

    private func loadThread(_ uri: String) async {
        guard !loadingThread.contains(uri) else { return }
        loadingThread.insert(uri)
        defer { loadingThread.remove(uri) }
        do {
            let thread = try await session.withAuthRetry { t in
                try await BskyAPI.thread(t, uri: uri, depth: 20, parentHeight: 0)
            }
            InteractionStore.shared.reconcileReplies(in: thread)
            threads[uri] = LinkReplyRow.rows(thread)
            threadErrors.removeValue(forKey: uri)
        } catch {
            threadErrors[uri] = friendlyError(error)
        }
    }
}
