import SwiftUI

/// Thread view: ancestors, main post, nested replies, and a reply composer (artsky PostDetail).
struct PostDetailScreen: View {
    let uri: String
    /// Already-known post, shown immediately while the thread loads (used by the
    /// in-app browser's docked card so it never flashes a spinner).
    var compactHeader: PostView? = nil

    @Environment(SessionStore.self) private var session
    @Environment(AppSettings.self) private var settings
    @Environment(Router.self) private var router
    @State private var thread: ThreadView?
    @State private var error: String?
    @State private var replyText = ""
    @State private var replyBusy = false
    @State private var downvoteCount: Int?
    @State private var lightboxMedia: PostMedia?
    @State private var interactions = InteractionStore.shared

    var body: some View {
        Group {
            if let thread {
                threadList(thread)
            } else if let compactHeader {
                // We already hold the post, so keep showing it even if the thread request
                // fails — only the comments are missing.
                ScrollView {
                    MainPostView(post: compactHeader, downvoteCount: downvoteCount) { media in
                        lightboxMedia = media
                    }
                    .padding(.horizontal, 12)
                    if let error {
                        VStack(spacing: 8) {
                            Text("Couldn't load comments").font(.footnote).foregroundStyle(.secondary)
                            Text(error).font(.caption2).foregroundStyle(.tertiary)
                                .multilineTextAlignment(.center)
                            Button("Retry") { Task { await load() } }
                                .buttonStyle(.bordered)
                                .font(.footnote)
                        }
                        .padding(.top, 20)
                    } else {
                        ProgressView().padding(.top, 24)
                    }
                }
            } else if let error {
                ErrorRetryView(message: error) { await load() }
            } else {
                ProgressView()
            }
        }
        .navigationTitle("Post")
        .navigationBarTitleDisplayMode(.inline)
        .task(id: uri) { await load() }
        .sheet(item: $lightboxMedia) { media in
            MediaLightbox(media: media)
        }
        .safeAreaInset(edge: .bottom) {
            if session.isLoggedIn, let post = thread?.post {
                replyBar(post)
            }
        }
    }

    private func load() async {
        error = nil
        do {
            thread = try await session.withAuthRetry { [uri] t in try await BskyAPI.thread(t, uri: uri) }
            downvoteCount = await DownvoteAPI.count(postUri: uri)
        } catch {
            self.error = friendlyError(error)
        }
    }

    // MARK: Layout

    private func ancestors(of node: ThreadView) -> [PostView] {
        var out: [PostView] = []
        var cur = node.parent
        while let c = cur {
            if let p = c.post { out.insert(p, at: 0) }
            cur = c.parent
        }
        return out
    }

    private func threadList(_ thread: ThreadView) -> some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(ancestors(of: thread)) { parent in
                        CompactPostRow(post: parent, indent: 0)
                        Divider().padding(.leading, 52)
                    }
                    if let post = thread.post {
                        MainPostView(post: post, downvoteCount: downvoteCount) { media in
                            lightboxMedia = media
                        }
                        .id("main")
                    }
                    Divider()
                    replies(thread.replies ?? [], indent: 0)
                }
                .padding(.horizontal, 12)
            }
            .refreshable { await load() }
            .onAppear {
                if thread.parent != nil { proxy.scrollTo("main", anchor: .top) }
            }
        }
    }

    @ViewBuilder
    private func replies(_ nodes: [ThreadView], indent: Int) -> some View {
        ForEach(Array(nodes.enumerated()), id: \.offset) { _, node in
            if let post = node.post, !interactions.isHidden(post.uri) {
                CompactPostRow(post: post, indent: indent)
                Divider().padding(.leading, 52 + CGFloat(indent) * 16)
                if let children = node.replies, !children.isEmpty, indent < 6 {
                    AnyView(replies(children, indent: indent + 1))
                }
            }
        }
    }

    private func replyBar(_ post: PostView) -> some View {
        HStack(spacing: 8) {
            TextField("Write a comment…", text: $replyText, axis: .vertical)
                .lineLimit(1...4)
                .textFieldStyle(.plain)
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .glassEffect(in: Capsule())
            Button {
                Task { await sendReply(to: post) }
            } label: {
                if replyBusy { ProgressView() } else { Image(systemName: "arrow.up.circle.fill").font(.title2) }
            }
            .disabled(replyBusy || replyText.trimmingCharacters(in: .whitespaces).isEmpty)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
    }

    private func sendReply(to post: PostView) async {
        guard let did = session.activeDid else { return }
        replyBusy = true
        defer { replyBusy = false }
        let text = replyText.trimmingCharacters(in: .whitespaces)
        let rootRef = post.record?.reply?.root ?? StrongRef(uri: post.uri, cid: post.cid)
        let transport = session.transport
        let facets = await RichText.detectFacets(in: text) { handle in
            try? await BskyAPI.resolveHandle(transport, handle: handle)
        }
        var record: [String: JSONValue] = [
            "$type": .string("app.bsky.feed.post"),
            "text": .string(text),
            "createdAt": .string(isoNow()),
            "reply": .object([
                "root": .object(["uri": .string(rootRef.uri), "cid": .string(rootRef.cid)]),
                "parent": .object(["uri": .string(post.uri), "cid": .string(post.cid)]),
            ]),
        ]
        if !facets.isEmpty, let data = try? JSONEncoder().encode(facets),
           let json = try? JSONDecoder().decode(JSONValue.self, from: data) {
            record["facets"] = json
        }
        do {
            _ = try await session.withAuthRetry { [record] t in
                try await BskyAPI.createRecord(t, repo: did, collection: "app.bsky.feed.post", record: .object(record))
            }
            replyText = ""
            await load()
        } catch {
            self.error = friendlyError(error)
        }
    }
}

/// The focused post: full media, text, stats row, action bar.
struct MainPostView: View {
    let post: PostView
    let downvoteCount: Int?
    let openLightbox: (PostMedia) -> Void

    @Environment(SessionStore.self) private var session
    @Environment(AppSettings.self) private var settings
    @Environment(Router.self) private var router
    @State private var interactions = InteractionStore.shared
    @State private var revealed = false

    private var media: PostMedia? { PostMedia.from(post) }
    private var blurred: Bool { settings.nsfw == .blurred && ContentLabels.isNsfw(post) && !revealed }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Button {
                router.push(.profile(actor: post.author.did))
            } label: {
                HStack(spacing: 8) {
                    AvatarView(url: post.author.avatar, size: 40)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(post.author.name).font(.subheadline.weight(.semibold))
                        Text("@\(post.author.handle)").font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Menu {
                        PostContextMenu(post: post)
                    } label: {
                        Image(systemName: "ellipsis")
                            .padding(8)
                            .contentShape(Rectangle())
                    }
                }
            }
            .buttonStyle(.plain)

            if !post.text.isEmpty {
                PostTextView(text: post.text, facets: post.record?.facets, font: .body,
                             sourcePost: post)
            }

            if let media {
                mediaGallery(media)
            }

            if let quoted = post.embed?.record, quoted.type?.contains("embed.record") != nil || quoted.uri != nil {
                QuotedPostCard(record: quoted)
            }

            if let ext = post.embed?.external, media == nil {
                ExternalLinkCard(external: ext, sourcePost: post)
            }

            HStack(spacing: 4) {
                Text(relativeTime(post.record?.createdAt ?? post.indexedAt))
                if let quotes = post.quoteCount, quotes > 0 {
                    Text("·")
                    Button("\(quotes) quotes") { router.push(.quotes(uri: post.uri)) }
                }
            }
            .font(.caption)
            .foregroundStyle(.secondary)

            actionBar
        }
        .padding(.vertical, 10)
    }

    @ViewBuilder
    private func mediaGallery(_ media: PostMedia) -> some View {
        VStack(spacing: 6) {
            ForEach(Array(media.items.enumerated()), id: \.offset) { i, item in
                Button {
                    if !blurred { openLightbox(media) }
                } label: {
                    ZStack {
                        if item.isVideo, let url = item.playlistURL {
                            InlineVideoPlayer(url: url, aspect: item.aspect)
                        } else {
                            CachedImage(url: item.fullURL ?? item.thumbURL, targetWidth: 600, contentMode: .fit)
                                .aspectRatio(item.aspect, contentMode: .fit)
                        }
                    }
                    .clipShape(RoundedRectangle(cornerRadius: 12))
                    .blur(radius: blurred ? 30 : 0)
                    .overlay {
                        if blurred {
                            VStack(spacing: 6) {
                                Image(systemName: "eye.slash")
                                Text("Sensitive content").font(.caption)
                                Text("Tap to reveal").font(.caption2).foregroundStyle(.secondary)
                            }
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            .contentShape(Rectangle())
                            .onTapGesture { withAnimation { revealed = true } }
                        }
                    }
                    .accessibilityLabel(item.alt ?? (item.isVideo ? "Video" : "Image \(i + 1)"))
                }
                .buttonStyle(.plain)
            }
        }
    }

    private var actionBar: some View {
        HStack(spacing: 26) {
            Label(compactCount(post.replyCount), systemImage: "bubble.left")
                .foregroundStyle(.secondary)
            Button {
                guard session.isLoggedIn else { router.showingLogin = true; return }
                Task { await interactions.toggleRepost(post: post, session: session) }
            } label: {
                Label(compactCount(interactions.repostCount(for: post)), systemImage: "arrow.2.squarepath")
                    .foregroundStyle(interactions.repostUri(for: post) != nil ? .green : .secondary)
            }
            Button {
                guard session.isLoggedIn else { router.showingLogin = true; return }
                Task { await interactions.toggleLike(post: post, session: session) }
            } label: {
                Label(compactCount(interactions.likeCount(for: post)),
                      systemImage: interactions.likeUri(for: post) != nil ? "heart.fill" : "heart")
                    .foregroundStyle(interactions.likeUri(for: post) != nil ? .pink : .secondary)
            }
            Button {
                guard session.isLoggedIn else { router.showingLogin = true; return }
                Task { await interactions.toggleDownvote(post: post, session: session) }
            } label: {
                Label(downvoteCount.map { compactCount($0 + (interactions.isDownvoted(post.uri) ? 1 : 0)) } ?? "",
                      systemImage: interactions.isDownvoted(post.uri) ? "arrowshape.down.fill" : "arrowshape.down")
                    .foregroundStyle(interactions.isDownvoted(post.uri) ? .orange : .secondary)
            }
            SaveToBoardButton(post: post)
            Spacer()
        }
        .font(.footnote)
        .buttonStyle(.plain)
    }
}

/// Ancestor/reply row.
struct CompactPostRow: View {
    let post: PostView
    let indent: Int

    @Environment(Router.self) private var router
    @Environment(SessionStore.self) private var session
    @Environment(AppSettings.self) private var settings
    @State private var interactions = InteractionStore.shared

    var body: some View {
        Button {
            router.push(.post(uri: post.uri))
        } label: {
            HStack(alignment: .top, spacing: 8) {
                AvatarView(url: post.author.avatar, size: 32)
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 4) {
                        Text(post.author.name).font(.footnote.weight(.semibold)).lineLimit(1)
                        Text(relativeTime(post.record?.createdAt ?? post.indexedAt))
                            .font(.caption2).foregroundStyle(.secondary)
                        Spacer()
                    }
                    if !post.text.isEmpty {
                        PostTextView(text: post.text, facets: post.record?.facets, lineLimit: 8,
                                     font: .footnote, sourcePost: post)
                    }
                    if let media = PostMedia.from(post), let first = media.items.first {
                        CachedImage(url: first.thumbURL, targetWidth: 180)
                            .frame(maxWidth: 180, maxHeight: 180 / max(0.6, min(first.aspect, 2)))
                            .clipShape(RoundedRectangle(cornerRadius: 8))
                            .blur(radius: settings.nsfw == .blurred && ContentLabels.isNsfw(post) ? 20 : 0)
                            .clipped()
                    }
                    HStack(spacing: 18) {
                        Label(compactCount(post.replyCount), systemImage: "bubble.left")
                        Button {
                            guard session.isLoggedIn else { router.showingLogin = true; return }
                            Task { await interactions.toggleLike(post: post, session: session) }
                        } label: {
                            Label(compactCount(interactions.likeCount(for: post)),
                                  systemImage: interactions.likeUri(for: post) != nil ? "heart.fill" : "heart")
                                .foregroundStyle(interactions.likeUri(for: post) != nil ? .pink : .secondary)
                        }
                        .buttonStyle(.plain)
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
            }
            .padding(.vertical, 8)
            .padding(.leading, CGFloat(indent) * 16)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .contextMenu { PostContextMenu(post: post) }
    }
}

/// Quote embed card.
struct QuotedPostCard: View {
    let record: EmbedRecordView

    @Environment(Router.self) private var router

    var body: some View {
        if record.isNotFound || record.isBlocked {
            Text(record.isBlocked ? "Blocked post" : "Post not found")
                .font(.caption)
                .foregroundStyle(.secondary)
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(.background.secondary, in: RoundedRectangle(cornerRadius: 10))
        } else if let uri = record.uri {
            Button {
                router.push(.post(uri: uri))
            } label: {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 6) {
                        AvatarView(url: record.author?.avatar, size: 18)
                        Text(record.author?.name ?? "").font(.caption.weight(.medium)).lineLimit(1)
                        Text(relativeTime(record.value?.createdAt ?? record.indexedAt))
                            .font(.caption2).foregroundStyle(.secondary)
                    }
                    if let text = record.value?.text, !text.isEmpty {
                        Text(text).font(.caption).lineLimit(4)
                    }
                    if let embeds = record.embeds,
                       let media = embeds.compactMap({ PostMedia.from(embed: $0) }).first,
                       let first = media.items.first {
                        CachedImage(url: first.thumbURL, targetWidth: 300)
                            .frame(height: 140)
                            .clipShape(RoundedRectangle(cornerRadius: 8))
                    }
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(.background.secondary, in: RoundedRectangle(cornerRadius: 10))
                .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(.separator.opacity(0.5), lineWidth: 0.5))
            }
            .buttonStyle(.plain)
        }
    }
}

struct ExternalLinkCard: View {
    let external: EmbedExternalView
    var sourcePost: PostView? = nil

    @Environment(Router.self) private var router

    var body: some View {
        if let url = URL(string: external.uri) {
            Button {
                router.openBrowser(url: url, post: sourcePost)
            } label: {
                HStack(spacing: 10) {
                    if let thumb = external.thumb.flatMap(URL.init(string:)) {
                        CachedImage(url: thumb, targetWidth: 72)
                            .frame(width: 72, height: 72)
                            .clipShape(RoundedRectangle(cornerRadius: 8))
                    }
                    VStack(alignment: .leading, spacing: 3) {
                        Text(external.title?.isEmpty == false ? external.title! : external.uri)
                            .font(.caption.weight(.medium)).lineLimit(2)
                        if let d = external.description, !d.isEmpty {
                            Text(d).font(.caption2).foregroundStyle(.secondary).lineLimit(2)
                        }
                        Text(url.host() ?? "").font(.caption2).foregroundStyle(.tertiary)
                    }
                    Spacer(minLength: 0)
                }
                .padding(8)
                .background(.background.secondary, in: RoundedRectangle(cornerRadius: 10))
            }
            .buttonStyle(.plain)
        }
    }
}

/// Inline HLS player with controls for the detail view.
import AVKit

struct InlineVideoPlayer: View {
    let url: URL
    let aspect: Double
    @State private var player: AVPlayer?

    var body: some View {
        VideoPlayer(player: player)
            .aspectRatio(max(0.5, min(aspect, 2.5)), contentMode: .fit)
            .onAppear {
                if player == nil { player = AVPlayer(url: url) }
                player?.play()
            }
            .onDisappear { player?.pause() }
    }
}

/// Quotes list (artsky QuotesModal).
struct QuotesScreen: View {
    let uri: String

    @Environment(SessionStore.self) private var session
    @State private var posts: [PostView] = []
    @State private var cursor: String?
    @State private var loading = false
    @State private var error: String?

    var body: some View {
        List {
            ForEach(posts) { post in
                CompactPostRow(post: post, indent: 0)
                    .listRowSeparator(.hidden)
            }
            if cursor != nil {
                ProgressView()
                    .frame(maxWidth: .infinity)
                    .onAppear { Task { await load() } }
            }
        }
        .listStyle(.plain)
        .navigationTitle("Quotes")
        .navigationBarTitleDisplayMode(.inline)
        .overlay {
            if let error, posts.isEmpty {
                ErrorRetryView(message: error) { await load() }
            } else if posts.isEmpty && !loading && cursor == nil && error == nil {
                ContentUnavailableView("No quotes yet", systemImage: "text.quote")
            }
        }
        .task { if posts.isEmpty { await load() } }
    }

    private func load() async {
        guard !loading else { return }
        loading = true
        defer { loading = false }
        do {
            let page = try await session.withAuthRetry { [uri, cursor] t in
                try await BskyAPI.quotes(t, uri: uri, cursor: cursor)
            }
            posts += page.posts.filter { p in !posts.contains(where: { $0.uri == p.uri }) }
            cursor = page.posts.isEmpty ? nil : page.cursor
            error = nil
        } catch {
            self.error = friendlyError(error)
        }
    }
}
