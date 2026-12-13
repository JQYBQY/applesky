import SwiftUI

private struct VisualCandidate: Identifiable {
    let post: PostView
    let url: URL
    var id: String { post.uri }
}

struct RelatedPostsScreen: View {
    let uri: String
    let account: String?
    @Environment(SessionStore.self) private var session
    @Environment(Router.self) private var router
    @State private var source: PostView?
    @State private var selected = 0
    @State private var suggestions: [VisualCandidate] = []
    @State private var busy = false
    @State private var message: String?
    @State private var query = ""
    @State private var search: String?
    @State private var searchNote: String?
    @State private var lastSearch: (query: String, posts: [PostView])?
    @State private var authorPosts: [PostView]?
    @State private var retry = 0

    private var index: PostMatchIndex { InteractionStore.shared.matches }

    var body: some View {
        List {
            if session.activeDid != account {
                Text("Reopen this post from the active account.")
            } else if let source, index.eligible(source) {
                let media = PostMedia.from(source)
                let urls = PostLinks.reverseImageCandidates(in: source)
                if !urls.isEmpty {
                    Section {
                        HStack {
                            ForEach(Array(urls.prefix(4).enumerated()), id: \.offset) { i, url in
                                Button {
                                    selected = i
                                } label: {
                                    CachedImage(url: media?.items[safeIndex: i]?.thumbURL ?? url, targetWidth: 110)
                                        .frame(width: 60, height: 60).clipped()
                                        .clipShape(RoundedRectangle(cornerRadius: 12))
                                        .padding(3)
                                        .overlay(RoundedRectangle(cornerRadius: 14)
                                            .stroke(i == selected ? Color.accentColor : .clear, lineWidth: 2))
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel(media?.isVideo == true ? "Video poster" : "Image \(i + 1)")
                                .accessibilityAddTraits(i == selected ? .isSelected : [])
                            }
                        }
                    } header: {
                        Text(urls.count > 1 ? "Choose a reference" : "Reference")
                    }
                }
                Section {
                    if index.earlier(than: source).isEmpty {
                        Text("No earlier exact match found yet.").foregroundStyle(.secondary)
                    } else {
                        EarlierPostLink(post: source)
                    }
                } header: {
                    Text("Earlier posts")
                } footer: {
                    Text("Checks recent posts and search results for the same file or matching text. Indexing time can’t establish authorship or permission.")
                }
                Section {
                    HStack {
                        TextField("Search Bluesky for a style or phrase", text: $query)
                            .submitLabel(.search).onSubmit { runSearch() }
                        Button("Search", systemImage: "magnifyingglass") { runSearch() }
                            .labelStyle(.iconOnly).buttonStyle(.borderless)
                            .disabled(busy || query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                    if let searchNote { Text(searchNote).font(.footnote).foregroundStyle(.secondary) }
                    if search != nil {
                        Button("Back to recent posts") { search = nil }
                    }
                } footer: {
                    Text("Search sends only your query to Bluesky. Visual comparisons run on this device.")
                }
                if busy { ProgressView("Comparing posts…") }
                if let message {
                    Text(message).font(.subheadline).foregroundStyle(.secondary)
                    Button("Try again") { lastSearch = nil; retry += 1 }
                }
                if !suggestions.isEmpty {
                    Section {
                        ForEach(suggestions) { result in
                            if index.eligible(result.post) {
                                Button { router.push(.post(uri: result.post.uri)) } label: {
                                    HStack(spacing: 12) {
                                        CachedImage(url: result.url, targetWidth: 110)
                                            .frame(width: 84, height: 84).clipped()
                                            .clipShape(RoundedRectangle(cornerRadius: 12))
                                        VStack(alignment: .leading, spacing: 4) {
                                            Text("@\(result.post.author.handle)").font(.subheadline.bold()).lineLimit(1)
                                            Text(PostImagePolicy.text(result.post.text)).font(.footnote)
                                                .foregroundStyle(.secondary).lineLimit(3)
                                        }
                                        Spacer()
                                        Image(systemName: "chevron.right").font(.caption).foregroundStyle(.tertiary)
                                    }
                                }.buttonStyle(.plain)
                            }
                        }
                    } header: {
                        Text(media?.isVideo == true ? "Closest video posters" : "Closest images")
                    } footer: {
                        Text("Ranked by visual resemblance within this sample. A similar style doesn’t imply a copy.")
                    }
                }
            } else if let message { Text(message) } else { ProgressView() }
        }
        .navigationTitle("Matches & inspiration")
        .navigationBarTitleDisplayMode(.inline)
        .task(id: Request(image: selected, search: search, active: session.activeDid, retry: retry)) {
            await compare()
        }
    }

    private struct Request: Hashable {
        let image: Int
        let search: String?
        let active: String?
        let retry: Int
    }

    private func runSearch() {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !busy, !q.isEmpty else { return }
        if search == q { lastSearch = nil; retry += 1 }
        search = q
    }

    private func compare() async {
        guard session.activeDid == account else { return }
        busy = true
        defer { if !Task.isCancelled { busy = false } }
        suggestions = []
        message = nil
        searchNote = nil
        do {
            let post: PostView?
            if let cached = source ?? PostSeed.shared.post(for: uri) {
                post = cached
            } else {
                post = try await session.withAuthRetry { [uri] t in try await BskyAPI.posts(t, uris: [uri]).first }
            }
            try Task.checkCancellation()
            guard session.activeDid == account, let post, index.eligible(post) else {
                message = "Post unavailable."
                return
            }
            source = post
            index.remember(post)
            let video = PostMedia.from(post)?.isVideo == true
            if query.isEmpty {
                let tag = post.record?.facets?.flatMap(\.features).compactMap(\.tag).first
                let phrase = PostImagePolicy.text(post.text).split(whereSeparator: \.isWhitespace).prefix(7).joined(separator: " ")
                query = tag.map { "#" + $0 } ?? (phrase.isEmpty ? (video ? "#animation" : "#art") : "\"\(phrase)\"")
            }
            var pool = index.recent
            if let search {
                if let lastSearch, lastSearch.query == search {
                    pool = lastSearch.posts
                } else {
                    pool = try await session.withAuthRetry { t in
                        try await BskyAPI.searchPosts(t, q: search, limit: 50).posts
                    }
                    try Task.checkCancellation()
                    guard session.activeDid == account else { return }
                    lastSearch = (search, pool)
                    for p in pool { index.remember(p) }
                }
                searchNote = "Checked \(pool.count) results for \(search)."
            }
            guard let media = PostMedia.from(post) else { return }
            guard let item = media.items[safeIndex: selected], let reference = item.thumbURL ?? item.fullURL else {
                message = "There’s no preview for this media."
                return
            }
            let files = Set(MatchKey.keys(post).filter { if case .text = $0 { return false }; return true })
            func candidates(_ posts: [PostView]) -> [VisualCandidate] {
                var found: [VisualCandidate] = []
                var seen = Set<String>()
                for p in posts where p.uri != post.uri && index.eligible(p) {
                    guard let m = PostMedia.from(p), m.isVideo == video,
                          files.isDisjoint(with: MatchKey.keys(p)), seen.insert(p.uri).inserted,
                          let url = m.items.first?.thumbURL ?? m.items.first?.fullURL else { continue }
                    found.append(VisualCandidate(post: p, url: url))
                    if found.count == 24 { break }
                }
                return found
            }
            var sample = candidates(pool)
            if search == nil && sample.count < 8 {
                do {
                    if authorPosts == nil {
                        let page = try await session.withAuthRetry { t in
                            try await BskyAPI.authorFeed(t, actor: post.author.did, filter: "posts_with_media", limit: 30)
                        }
                        try Task.checkCancellation()
                        guard session.activeDid == account else { return }
                        authorPosts = page.feed.filter { $0.reason == nil }.map(\.post)
                        for p in authorPosts ?? [] { index.remember(p) }
                    }
                    sample = candidates(pool + (authorPosts ?? []))
                    searchNote = "Included recent posts by @\(post.author.handle)."
                } catch {
                    if Task.isCancelled || sample.isEmpty { throw error }
                    searchNote = friendlyError(error).map { "Using recent posts only. " + $0 }
                }
            }
            guard !sample.isEmpty else {
                message = "No other \(video ? "videos" : "images") to compare. Try a style or hashtag above."
                return
            }
            let ranked = try await VisualRanker.rank(reference: reference, candidates: sample.map(\.url)) { url in
                await ImageLoader.shared.image(for: url, targetWidth: 160)?.cgImage
            }
            try Task.checkCancellation()
            guard session.activeDid == account else { return }
            suggestions = ranked.prefix(10).map { sample[$0.index] }
            if suggestions.isEmpty { message = "Couldn’t compare these previews. Try another search." }
        } catch {
            if !Task.isCancelled { message = friendlyError(error) }
        }
    }
}

private extension Array {
    subscript(safeIndex index: Int) -> Element? { indices.contains(index) ? self[index] : nil }
}

/// Two public pairs. Rehydrate on demand under the current account's moderation settings.
struct MatchExamples: View {
    @Environment(SessionStore.self) private var session
    @Environment(Router.self) private var router
    @State private var posts: [PostView] = []
    @State private var error: String?
    @State private var loading = true

    private static let examples = [
        "at://did:plc:yqfmy2p54vqgekrcz5zzykhl/app.bsky.feed.post/3mzxtp77hyc2g",
        "at://did:plc:xzdv4n22xzfdpeppb22cqfqa/app.bsky.feed.post/3mzxtpumsnk2e",
        "at://did:plc:p5h5ai6lj6bc53b7mmvy3rf2/app.bsky.feed.post/3mwprkl6hwc2x",
        "at://did:plc:yqfmy2p54vqgekrcz5zzykhl/app.bsky.feed.post/3mwqpuuiqsk2c"
    ]

    var body: some View {
        List {
            Text("These ESA accounts shared the same files. One post mentions the earlier account. A match alone tells us nothing about permission.")
            if loading { ProgressView() }
            if let error { Text(error) }
            ForEach(posts) { post in
                Section {
                    Button {
                        router.push(.post(uri: post.uri))
                    } label: {
                        VStack(alignment: .leading, spacing: 8) {
                            CachedImage(url: PostMedia.from(post)?.items.first?.thumbURL, targetWidth: 320, contentMode: .fit)
                                .frame(maxWidth: .infinity).frame(height: 140)
                            Text("@\(post.author.handle)").font(.headline)
                            Text(PostImagePolicy.text(post.text)).font(.subheadline).lineLimit(3)
                        }
                    }.buttonStyle(.plain)
                    EarlierPostLink(post: post)
                } header: {
                    Text(PostMedia.from(post)?.isVideo == true ? "Video · Northern lights" : "Image · El Niño")
                }
            }
        }
        .navigationTitle("Matching posts")
        .task(id: session.activeDid) {
            let account = session.activeDid
            loading = true
            posts = []
            error = nil
            defer { if !Task.isCancelled { loading = false } }
            do {
                let ids = Self.examples
                let batch = try await session.withAuthRetry { t in try await BskyAPI.posts(t, uris: ids) }
                try Task.checkCancellation()
                guard session.activeDid == account else { return }
                let index = InteractionStore.shared.matches
                for p in batch { index.remember(p) }
                posts = [1, 3].compactMap { i in
                    batch.first { p in
                        p.uri == ids[i] && index.earlier(than: p).contains { $0.earlier.uri == ids[i - 1] }
                    }
                }
                if posts.count < 2 { error = "Some examples are unavailable." }
            } catch {
                if !Task.isCancelled { self.error = friendlyError(error) }
            }
        }
    }
}
