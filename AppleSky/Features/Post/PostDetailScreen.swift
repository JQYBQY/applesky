import SwiftUI

/// Flow and the browser already present their comments in a sheet. Present
/// replies, quotes, sign-in and sharing here so dismissing them keeps the thread
/// in place. Full-page destinations go back to the visible app stack.
struct PresentedThread: View {
    let post: PostView
    var browserDocked = false
    @Environment(Router.self) private var parent
    @Environment(\.dismiss) private var dismiss
    @State private var local = Router()

    var body: some View {
        PostDetailScreen(uri: post.uri, compactHeader: post,
                         commentsOnly: !browserDocked, browserDocked: browserDocked)
            .modifier(PostPresentations())
            .environment(local)
            .onChange(of: local.homePath.last) { _, destination in
                guard let destination else { return }
                dismiss()
                parent.push(destination)
            }
    }
}

/// Thread view: ancestors, main post, nested replies, and a reply composer (artsky PostDetail).
struct PostDetailScreen: View {
    let uri: String
    /// Already-known post, shown immediately while the thread loads (used by the
    /// in-app browser's docked card so it never flashes a spinner).
    var compactHeader: PostView? = nil
    /// One-post mode's comments sheet: just what the post says, then its comments. The media is
    /// still on screen behind the sheet, so it isn't shown again.
    var commentsOnly = false
    /// Docked in the in-app browser: pulling down at the top has to drag the dock down over
    /// the page, so the thread forgoes its pull-to-refresh there.
    var browserDocked = false

    @Environment(SessionStore.self) private var session
    @Environment(AppSettings.self) private var settings
    @Environment(Router.self) private var router
    @State private var thread: ThreadView?
    @State private var error: String?
    @State private var replyText = ""
    @State private var replyBusy = false
    @FocusState private var replyFocused: Bool
    @State private var lightboxMedia: PostMedia?
    @State private var lightboxStart = 0
    @State private var interactions = InteractionStore.shared
    /// Replies the thread's author has hidden, plus whether *I* am that author.
    @State private var hiddenReplies: Set<String> = []
    @State private var showingHidden = false
    @State private var threadSort: ThreadSort = .hotness
    @State private var showingGate = false
    /// Comment subtrees the reader has collapsed, by post URI.
    @State private var collapsed: Set<String> = []
    @State private var gate = ReplyGate()
    @State private var quotesDisabled = false
    /// Next root-level reply to jump to via the floating chevron (Reddit-style).
    @State private var nextTopIndex = 0
    var body: some View {
        Group {
            if let thread {
                threadList(thread)
            } else if let compactHeader {
                // We already hold the post, so keep showing it even if the thread request
                // fails — only the comments are missing.
                ScrollView {
                    Group {
                        if commentsOnly {
                            CommentsHeader(post: compactHeader)
                        } else {
                            MainPostView(post: compactHeader,
                                         focusReply: { replyFocused = true }) { media, index in
                                lightboxStart = index
                                lightboxMedia = media
                            }
                        }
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
                .scrollDismissesKeyboard(.immediately)
            } else if let error {
                ErrorRetryView(message: error) { await load() }
            } else {
                ProgressView()
            }
        }
        // The comments panel lives inside Home's own stack, where a title would become the back
        // button's label on the next screen pushed.
        .navigationTitle(commentsOnly ? "" : "Post")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if isMyThread && !commentsOnly {
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        showingGate = true
                    } label: {
                        Image(systemName: "bubble.left.and.exclamationmark.bubble.right")
                    }
                    .accessibilityLabel("Reply controls")
                }
            }
        }
        .sheet(isPresented: $showingGate) {
            ThreadGateSheet(gate: $gate, quotesDisabled: $quotesDisabled) { await saveGate() }
        }
        .task(id: uri) {
            await load()
            await loadGate()
        }
        // Edge-to-edge viewer — not a sheet sliding up over the post.
        .fullScreenCover(item: $lightboxMedia) { media in
            MediaLightbox(media: media, startIndex: lightboxStart)
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if let post = thread?.post ?? compactHeader {
                bottomBar(post)
                    .padding(.horizontal, 14)
                    .padding(.top, 8)
                    // One-post mode ignores the home-indicator safe area so the panel can run
                    // edge-to-edge; pad the composer clear of it ourselves.
                    .padding(.bottom, commentsOnly ? 28 : 6)
            }
        }
        .interactiveProfilePush(post: commentsOnly ? nil : (thread?.post ?? compactHeader),
                                reservingLeadingEdge: true)
    }

    /// What sits in the tab bar band at the bottom of the screen: the comment composer for
    /// signed-in readers, a sign-in prompt for everyone else. The actions used to live here;
    /// they've moved up under the post, where they belong to it.
    @ViewBuilder
    private func bottomBar(_ post: PostView) -> some View {
        if session.isLoggedIn {
            replyBar(post)
        } else {
            Button {
                router.showingLogin = true
            } label: {
                Label("Sign in to comment", systemImage: "bubble.left")
                    .font(.footnote.weight(.medium))
                    .frame(maxWidth: .infinity)
                    .frame(height: 40)
                    .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .glassEffect(.regular.interactive(), in: .capsule)
        }
    }

    private func load() async {
        error = nil
        do {
            let fetched = try await session.withAuthRetry { [uri] t in try await BskyAPI.thread(t, uri: uri) }
            thread = fetched
            // Fresh viewer state: drop any optimistic like/repost the server has already
            // answered, and any whose write never landed.
            var fresh = ancestors(of: fetched)
            if let p = fetched.post { fresh.insert(p, at: 0) }
            interactions.reconcile(with: fresh)
            interactions.reconcileReplies(in: fetched)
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
        let parents = ancestors(of: thread)
        let topIds = topReplyIds(from: thread)
        return ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    if !commentsOnly {
                        Color.clear.frame(height: 0).id("thread-top")
                        ForEach(parents) { parent in
                            CompactPostRow(post: parent, indent: 0)
                                .id(parent.uri)
                            Divider().padding(.leading, 52)
                        }
                        // Sits just above the post you opened — left peeking after the
                        // initial scroll so it's obvious the conversation continues upward.
                        if let above = parents.last {
                            Button {
                                withAnimation(.snappy(duration: 0.25)) {
                                    proxy.scrollTo("thread-top", anchor: .top)
                                }
                            } label: {
                                HStack(spacing: 6) {
                                    Image(systemName: "chevron.up")
                                        .font(.caption.weight(.semibold))
                                    Text("Replying to @\(above.author.handle)")
                                        .font(.caption.weight(.medium))
                                    Spacer(minLength: 0)
                                    Text("See earlier")
                                        .font(.caption2.weight(.semibold))
                                }
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 4)
                                .padding(.vertical, 10)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("See earlier posts in thread")
                            .id("thread-up-cue")
                        }
                    }
                    if let post = thread.post {
                        Group {
                            if commentsOnly {
                                CommentsHeader(post: post)
                            } else {
                                MainPostView(post: post,
                                             focusReply: { replyFocused = true }) { media, index in
                                    lightboxStart = index
                                    lightboxMedia = media
                                }
                            }
                        }
                        .id("main")
                    }
                    Divider()
                    commentSortRow
                    replies(thread.replies ?? [], indent: 0)
                }
                .padding(.horizontal, 12)
            }
            .scrollDismissesKeyboard(.immediately)
            .modifier(OptionalRefreshable(enabled: !commentsOnly && !browserDocked) { await load() })
            .overlay(alignment: .bottomTrailing) {
                if topIds.count >= 2 {
                    nextTopCommentButton(ids: topIds, proxy: proxy)
                }
            }
            .task(id: thread.post?.uri) {
                nextTopIndex = 0
                guard !commentsOnly, thread.parent != nil else { return }
                // Let LazyVStack materialise the main post before scrolling to it.
                await Task.yield()
                try? await Task.sleep(for: .milliseconds(32))
                var jump = Transaction()
                jump.disablesAnimations = true
                withTransaction(jump) {
                    // Not flush to the top: leave the "Replying to…" cue (and a sliver of
                    // the parent) on screen so it's clear you can move up.
                    proxy.scrollTo("main", anchor: UnitPoint(x: 0.5, y: 0.22))
                }
            }
            .onChange(of: threadSort) { _, _ in nextTopIndex = 0 }
        }
    }

    /// Stable scroll ids for root-level replies, in the same order the list draws them.
    private func topReplyIds(from thread: ThreadView) -> [String] {
        sorted(thread.replies ?? []).compactMap { node -> String? in
            guard let post = node.post else { return nil }
            if interactions.isHidden(post.uri) { return nil }
            if !showingHidden, hiddenReplies.contains(post.uri) { return nil }
            return "top-\(post.uri)"
        }
    }

    private func nextTopCommentButton(ids: [String], proxy: ScrollViewProxy) -> some View {
        let atEnd = nextTopIndex >= ids.count
        return Button {
            guard nextTopIndex < ids.count else { return }
            let id = ids[nextTopIndex]
            withAnimation(.snappy(duration: 0.28)) {
                proxy.scrollTo(id, anchor: .top)
            }
            nextTopIndex += 1
        } label: {
            Image(systemName: "chevron.down")
                .font(.body.weight(.semibold))
                .foregroundStyle(.primary)
                .frame(width: 40, height: 40)
                .background(.ultraThinMaterial, in: Circle())
                .opacity(atEnd ? 0.35 : 1)
        }
        .buttonStyle(.plain)
        .disabled(atEnd)
        .padding(.trailing, 10)
        .padding(.bottom, 10)
        .accessibilityLabel("Next top comment")
    }

    /// How deep the left margin keeps stepping in. Past this, replies keep nesting logically
    /// but stop eating horizontal space — the same thing Reddit and HN do, because at 2pt of
    /// text per line the indent is worse than the ambiguity.
    private static let maxVisualIndent = 5
    /// Past here a chain gets its own screen rather than a sliver of this one.
    private static let maxRenderedDepth = 12

    @ViewBuilder
    private func replies(_ nodes: [ThreadView], indent: Int) -> some View {
        let visible = sorted(nodes).filter { node in
            guard let post = node.post else { return false }
            if interactions.isHidden(post.uri) { return false }
            return showingHidden || !hiddenReplies.contains(post.uri)
        }
        ForEach(Array(visible.enumerated()), id: \.offset) { _, node in
            if let post = node.post {
                let children = node.replies?.filter { $0.post != nil } ?? []
                // The server sends a count even when it stopped sending the replies.
                let hasMore = (post.replyCount ?? 0) > children.count
                let isCollapsed = collapsed.contains(post.uri)

                CompactPostRow(post: post,
                               indent: min(indent, Self.maxVisualIndent),
                               replyCount: children.count,
                               isCollapsed: isCollapsed,
                               canCollapse: !children.isEmpty,
                               hiddenByOwner: hiddenReplies.contains(post.uri),
                               onToggleHidden: hideAction(for: post),
                               onToggleCollapse: {
                                   withAnimation(.snappy) {
                                       if isCollapsed { collapsed.remove(post.uri) } else { collapsed.insert(post.uri) }
                                   }
                               })
                    .id(indent == 0 ? "top-\(post.uri)" : "nest-\(post.uri)")
                    .opacity(hiddenReplies.contains(post.uri) ? 0.45 : 1)

                Divider().padding(.leading, 52 + CGFloat(min(indent, Self.maxVisualIndent)) * 16)

                if !isCollapsed {
                    if !children.isEmpty, indent < Self.maxRenderedDepth {
                        AnyView(replies(children, indent: indent + 1))
                    } else if !children.isEmpty || hasMore {
                        continueThreadRow(post, indent: indent)
                    }
                }
            }
        }
        if indent == 0, !hiddenReplies.isEmpty {
            Button(showingHidden ? "Hide hidden replies" : "Show \(hiddenReplies.count) hidden \(hiddenReplies.count == 1 ? "reply" : "replies")") {
                withAnimation { showingHidden.toggle() }
            }
            .font(.footnote)
            .padding(.vertical, 10)
        }
    }

    /// Opens the sub-thread on its own screen, where it starts from full width again.
    private func continueThreadRow(_ post: PostView, indent: Int) -> some View {
        Button {
            router.open(post)
        } label: {
            Label("Continue this thread", systemImage: "arrow.turn.down.right")
                .font(.footnote)
        }
        .buttonStyle(.plain)
        .foregroundStyle(Color.accentColor)
        .padding(.vertical, 8)
        .padding(.leading, 52 + CGFloat(min(indent, Self.maxVisualIndent)) * 16)
    }

    /// The thread's own ordering preference, synced from Bluesky preferences.
    private func sorted(_ nodes: [ThreadView]) -> [ThreadView] {
        switch threadSort {
        case .oldest:
            return nodes.sorted { ($0.post?.indexedAt ?? "") < ($1.post?.indexedAt ?? "") }
        case .newest:
            return nodes.sorted { ($0.post?.indexedAt ?? "") > ($1.post?.indexedAt ?? "") }
        case .mostLikes:
            return nodes.sorted { ($0.post?.likeCount ?? 0) > ($1.post?.likeCount ?? 0) }
        case .random:
            return nodes.shuffled()
        case .hotness:
            // What the server already gave us — its own ranking.
            return nodes
        }
    }

    /// Only the thread owner can change the visibility of other people's replies.
    private func hideAction(for post: PostView) -> (() -> Void)? {
        guard isMyThread, post.author.did != session.activeDid,
              let root = thread?.post else { return nil }
        let rootUri = root.record?.reply?.root.uri ?? root.uri
        return { Task { await toggleHidden(post, rootUri: rootUri) } }
    }

    /// True when the post at the top of this thread is mine — hiding replies is the thread
    /// author's tool, and the threadgate record lives in their repo.
    private var isMyThread: Bool {
        guard let did = session.activeDid, let post = thread?.post else { return false }
        if let root = post.record?.reply?.root.uri { return ATUri(root)?.did == did }
        return post.author.did == did
    }

    /// Writes the edited rules back to the thread root's threadgate, keeping hidden replies.
    private func saveGate() async {
        guard let did = session.activeDid, let post = thread?.post else { return }
        let rootUri = post.record?.reply?.root.uri ?? post.uri
        do {
            try await session.withAuthRetry { [gate, quotesDisabled] t in
                try await BskyAPI.setThreadgate(t, did: did, postUri: rootUri,
                                                gate: gate.everybody ? nil : gate)
                try await BskyAPI.setQuotesDisabled(t, did: did, postUri: rootUri,
                                                    disabled: quotesDisabled)
            }
            await loadGate()
        } catch {
            self.error = friendlyError(error)
        }
    }

    private func toggleHidden(_ post: PostView, rootUri: String) async {
        guard let did = session.activeDid else { return }
        let nowHidden = !hiddenReplies.contains(post.uri)
        do {
            try await session.withAuthRetry { t in
                try await BskyAPI.setReplyHidden(t, did: did, rootUri: rootUri,
                                                 replyUri: post.uri, hidden: nowHidden)
            }
            if nowHidden { hiddenReplies.insert(post.uri) } else { hiddenReplies.remove(post.uri) }
        } catch {
            self.error = friendlyError(error)
        }
    }

    /// Loads the thread's gate: which replies its author hid, and (if it's mine) the rules.
    private func loadGate() async {
        threadSort = await BskyAPI.threadSort(session.transport) ?? .hotness
        guard let post = thread?.post else { return }
        let rootUri = post.record?.reply?.root.uri ?? post.uri
        guard let rootDid = ATUri(rootUri)?.did else { return }
        let record = await BskyAPI.threadgateRecord(session.transport, did: rootDid, postUri: rootUri)
        hiddenReplies = Set(record.hiddenReplies)
        if rootDid == session.activeDid { gate = record.gate }
    }

    /// Quick text replies happen right here in the band where the actions used to live;
    /// anything with an image, a video, alt text or a content warning hands off to the full
    /// composer, carrying whatever is already typed. The image and send buttons sit inside
    /// the field itself, so the whole thing is one target under a thumb.
    private func replyBar(_ post: PostView) -> some View {
        let canSend = !replyBusy && !replyText.trimmingCharacters(in: .whitespaces).isEmpty
        return HStack(alignment: .center, spacing: 10) {
            accountSwitcher
            HStack(spacing: 10) {
                TextField("Write a comment…", text: $replyText, axis: .vertical)
                    .focused($replyFocused)
                    .lineLimit(1...4)
                    .textFieldStyle(.plain)
                Button {
                    router.compose(replyingTo: post, text: replyText)
                    replyText = ""
                    replyFocused = false
                } label: {
                    Image(systemName: "photo.badge.plus")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .frame(width: 30, height: 30)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Reply with media")
                Button {
                    Task { await sendReply(to: post) }
                } label: {
                    Group {
                        if replyBusy {
                            ProgressView().controlSize(.small)
                        } else {
                            Image(systemName: "arrow.up.circle.fill")
                                .font(.title3)
                                .foregroundStyle(canSend ? Color.accentColor : Color.secondary.opacity(0.5))
                        }
                    }
                    .frame(width: 30, height: 30)
                    .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .disabled(!canSend)
                .accessibilityLabel("Send comment")
            }
            .padding(.leading, 14)
            .padding(.trailing, 6)
            .padding(.vertical, 5)
            .glassEffect(in: Capsule())
        }
    }

    /// Active account's avatar. Tap to pick which signed-in account the comment is posted as.
    private var accountSwitcher: some View {
        Menu {
            ForEach(session.accounts) { account in
                Button {
                    if account.did != session.activeDid {
                        session.switchAccount(to: account.did)
                    }
                } label: {
                    if account.did == session.activeDid {
                        Label("@\(account.handle)", systemImage: "checkmark")
                    } else {
                        Text("@\(account.handle)")
                    }
                }
            }
            Divider()
            Button("Add account", systemImage: "plus") {
                router.showingLogin = true
            }
        } label: {
            AvatarView(url: session.active?.avatar, size: 36)
                .accessibilityLabel(session.active.map { "Commenting as @\($0.handle). Switch account." }
                                    ?? "Switch account")
        }
    }

    /// The orders the comment section offers: by likes, by time either way, and Bluesky's own
    /// "hot" ranking. (Random is a Bluesky option too, but not much use for reading a thread.)
    private static let commentSorts: [ThreadSort] = [.hotness, .mostLikes, .newest, .oldest]

    /// How the comments are ordered, right above them. Changing it re-sorts on the spot and,
    /// signed in, saves it as the account's reply order so every thread follows it.
    private var commentSortRow: some View {
        HStack {
            if !commentsOnly {
                Text("Comments").font(.subheadline.weight(.semibold))
            }
            Spacer()
            Menu {
                Picker("Sort comments", selection: Binding(get: { threadSort }, set: { changeSort($0) })) {
                    ForEach(Self.commentSorts, id: \.self) { sort in
                        Label(sort.shortLabel, systemImage: sort.icon).tag(sort)
                    }
                }
            } label: {
                Label(threadSort.shortLabel, systemImage: "arrow.up.arrow.down")
                    .font(.footnote.weight(.medium))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .glassEffect(.regular.interactive(), in: .capsule)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Sort comments, \(threadSort.shortLabel)")
        }
        .padding(.vertical, 8)
    }

    private func changeSort(_ sort: ThreadSort) {
        guard sort != threadSort else { return }
        threadSort = sort
        guard session.isLoggedIn else { return }
        Task { try? await session.withAuthRetry { t in try await BskyAPI.setThreadSort(t, sort) } }
    }

    private func sendReply(to post: PostView) async {
        replyBusy = true
        defer { replyBusy = false }
        do {
            try await PostReply.send(replyText, to: post, session: session)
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
    /// Focuses the comment composer down in the tab bar band — the action row's reply
    /// button. Nil in previews and anywhere there is no composer to focus.
    var focusReply: (() -> Void)? = nil
    let openLightbox: (PostMedia, Int) -> Void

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
                    FollowableAvatar(author: post.author, size: 40)
                    VStack(alignment: .leading, spacing: 1) {
                        AuthorNameView(author: post.author, font: .subheadline.weight(.semibold))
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
                             sourcePost: post,
                             translationID: post.uri, translationLangs: post.record?.langs)
            }

            if let media {
                mediaGallery(media)
            }

            // Quotes with media too, and a quote of a quote nests inside.
            if let quoted = post.embed?.quotedRecord {
                QuotedPostCard(record: quoted)
            }

            if let ext = post.embed?.external, media == nil {
                ExternalLinkCard(external: ext, sourcePost: post)
            }

            EarlierPostLink(post: post)
            FindRelatedButton(post: post)
                .font(.subheadline.weight(.medium))
                .buttonStyle(.borderless)
                .frame(minHeight: 36)
            // Quotes have their own button in the action row now, with the count on it.
            Text(relativeTime(post.record?.createdAt ?? post.indexedAt))
                .font(.caption)
                .foregroundStyle(.secondary)

            if let focusReply {
                // The actions belong to the post, so they travel with it — comment, repost,
                // like, bookmark and share in a row right under the timestamp.
                PostActionCluster(post: post, onReply: focusReply)
            }
        }
        .padding(.vertical, 10)
    }

    @ViewBuilder
    private func mediaGallery(_ media: PostMedia) -> some View {
        let hasVideo = media.items.contains(where: \.isVideo)
        VStack(spacing: 6) {
            ForEach(Array(media.items.enumerated()), id: \.offset) { i, item in
                Group {
                    // A video carries its own controls, so it is *not* wrapped in the
                    // open-the-lightbox button — that button used to eat every tap meant
                    // for play, scrub or mute. Full screen lives on the control bar.
                    if item.isVideo, let url = item.playlistURL {
                        galleryItem(media, index: i, item: item) {
                            MinimalVideoPlayer(url: url, aspect: item.aspect, autoplay: !blurred,
                                               post: post, posterURL: item.thumbURL)
                        }
                    } else {
                        galleryItem(media, index: i, item: item) {
                            // The feed already decoded the thumb, so it stands in while
                            // the full-size image lands — that's the wait you used to see
                            // opening a post from a profile.
                            ZStack {
                                CachedImage(url: item.thumbURL, targetWidth: 420,
                                            contentMode: .fit)
                                CachedImage(url: item.fullURL ?? item.thumbURL,
                                            targetWidth: 600, contentMode: .fit,
                                            showsPlaceholder: false)
                            }
                            .aspectRatio(item.aspect, contentMode: .fit)
                            // Tap only — a Button here fired on release for swipes the
                            // scroll view didn't claim, opening the viewer mid-scroll.
                            // A real tap still falls through once double-tap-to-like
                            // (high priority, above) fails to materialise.
                            .onTapGesture {
                                if !blurred { openLightbox(media, i) }
                            }
                            .accessibilityAddTraits(.isButton)
                        }
                    }
                }
            }
        }
        .doubleTapToLike(post, enabled: !hasVideo && !blurred)
    }

    private func galleryItem<Content: View>(_ media: PostMedia, index: Int, item: PostMedia.Item,
                                            @ViewBuilder content: () -> Content) -> some View {
        ZStack { content() }
            // Square corners: rounding cropped the art.
            .blur(radius: blurred ? 30 : 0)
            .overlay {
                if blurred {
                    BlurRevealLabel(prominent: true)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .contentShape(Rectangle())
                    // No animation — the reveal should land in the same frame as the tap.
                        .onTapGesture { revealed = true }
                }
            }
            .accessibilityLabel(item.alt ?? (item.isVideo ? "Video" : "Image \(index + 1)"))
    }

}

/// The top of one-post mode's comments sheet: who posted and what they wrote, with no media —
/// the post itself is still on screen behind the sheet.
private struct CommentsHeader: View {
    let post: PostView

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                AvatarView(url: post.author.avatar, size: 28)
                AuthorNameView(author: post.author, font: .subheadline.weight(.semibold))
                Text(relativeTime(post.record?.createdAt ?? post.indexedAt))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if !post.text.isEmpty {
                PostTextView(text: post.text, facets: post.record?.facets, font: .body,
                             sourcePost: post,
                             translationID: post.uri, translationLangs: post.record?.langs)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, 12)
    }
}

/// Ancestor/reply row.
struct CompactPostRow: View {
    let post: PostView
    let indent: Int
    /// How many children are actually loaded under this one, for the collapse label.
    var replyCount: Int = 0
    var isCollapsed = false
    var canCollapse = false
    var hiddenByOwner = false
    var onToggleHidden: (() -> Void)? = nil
    var onToggleCollapse: (() -> Void)? = nil

    @Environment(Router.self) private var router
    @Environment(SessionStore.self) private var session
    @Environment(AppSettings.self) private var settings

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(alignment: .top, spacing: 10) {
                FollowableAvatar(author: post.author, size: 32)
                    .onTapGesture { router.open(post) }
                    .doubleTapToLike(post, heartSize: 44)
                VStack(alignment: .leading, spacing: 3) {
                    header
                    comment
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                        .onTapGesture { router.open(post) }
                        .doubleTapToLike(post, heartSize: 44)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .contextMenu { actions }

            // Keep action taps out of the open-post and double-tap gesture area.
            // Reclaim the avatar gutter as a thread gets deeper.
            PostActionCluster(post: post, onReply: reply, compact: true)
                .padding(.leading, max(0, 42 - CGFloat(indent) * 16))
        }
        .padding(.top, 8)
        .padding(.bottom, 4)
        .padding(.leading, CGFloat(indent) * 16)
        .overlay(alignment: .leading) {
            HStack(spacing: 0) {
                ForEach(0..<indent, id: \.self) { _ in
                    Rectangle()
                        .fill(.quaternary)
                        .frame(width: 1)
                        .frame(maxHeight: .infinity)
                        .padding(.trailing, 15)
                }
            }
            .allowsHitTesting(false)
        }
        .postZoomSource(post.uri)
        .accessibilityElement(children: .contain)
    }

    private var header: some View {
        HStack(spacing: 4) {
            Button { router.open(post) } label: {
                HStack(spacing: 4) {
                    AuthorNameView(author: post.author, font: .footnote.weight(.semibold), badgeSize: 11)
                    Text(relativeTime(post.record?.createdAt ?? post.indexedAt))
                        .font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                    Spacer(minLength: 0)
                }
                .frame(minHeight: 32)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .doubleTapToLike(post, heartSize: 44)
            if canCollapse, let onToggleCollapse {
                Button(action: onToggleCollapse) {
                    Image(systemName: isCollapsed ? "chevron.down" : "chevron.up")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 32, height: 32)
                        .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(isCollapsed
                    ? "Expand \(replyCount) \(replyCount == 1 ? "reply" : "replies")"
                    : "Collapse replies")
            }
            Menu { actions } label: {
                Image(systemName: "ellipsis")
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(.secondary)
                    .frame(width: 36, height: 32)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("More")
            .accessibilityHint("Actions on the post by @\(post.author.handle)")
            .accessibilityIdentifier("comment-more")
        }
    }

    private var comment: some View {
        VStack(alignment: .leading, spacing: 4) {
            if !post.text.isEmpty {
                PostTextView(text: post.text, facets: post.record?.facets, lineLimit: 8,
                             font: .footnote, sourcePost: post,
                             translationID: post.uri, translationLangs: post.record?.langs)
            }
            if let media = PostMedia.from(post), let first = media.items.first {
                CachedImage(url: first.thumbURL, targetWidth: 180)
                    .frame(maxWidth: 180, maxHeight: 180 / max(0.6, min(first.aspect, 2)))
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                    .blur(radius: settings.nsfw == .blurred && ContentLabels.isNsfw(post) ? 20 : 0)
                    .clipped()
            }
            if isCollapsed, replyCount > 0 {
                Text("\(replyCount) \(replyCount == 1 ? "reply" : "replies") hidden")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func reply() {
        guard session.isLoggedIn else { router.showingLogin = true; return }
        router.compose(replyingTo: post)
    }

    @ViewBuilder
    private var actions: some View {
        Button("Reply to this comment", systemImage: "arrowshape.turn.up.left", action: reply)
        if let onToggleHidden {
            Button(role: hiddenByOwner ? nil : .destructive, action: onToggleHidden) {
                Label(hiddenByOwner ? "Unhide reply" : "Hide reply",
                      systemImage: hiddenByOwner ? "eye" : "eye.slash")
            }
        }
        PostContextMenu(post: post)
    }
}

/// Quote embed card.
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

/// Quotes list (artsky QuotesModal).
struct QuotesScreen: View {
    let uri: String

    @Environment(SessionStore.self) private var session
    @State private var posts: [PostView] = []
    @State private var cursor: String?
    @State private var loading = false
    @State private var error: String?
    /// Quotes I've detached this session — the AppView takes a moment to stop serving them.
    @State private var detached: Set<String> = []

    /// Detaching only makes sense on your own post, and only the author may write the postgate.
    private var isMine: Bool { ATUri(uri)?.did == session.activeDid }

    var body: some View {
        List {
            ForEach(posts) { post in
                CompactPostRow(post: post, indent: 0)
                    .listRowSeparator(.hidden)
                    .opacity(detached.contains(post.uri) ? 0.45 : 1)
                    .swipeActions {
                        if isMine {
                            Button(detached.contains(post.uri) ? "Reattach" : "Detach",
                                   role: detached.contains(post.uri) ? .none : .destructive) {
                                Task { await toggleDetached(post) }
                            }
                        }
                    }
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
                    .scrollablePlaceholder()
            }
        }
        .task { if posts.isEmpty { await load() } }
    }

    /// Detaching leaves the quote post standing but stops it showing your post inside it.
    private func toggleDetached(_ post: PostView) async {
        guard let did = session.activeDid else { return }
        let nowDetached = !detached.contains(post.uri)
        do {
            try await session.withAuthRetry { [uri] t in
                try await BskyAPI.setQuoteDetached(t, did: did, postUri: uri,
                                                   quoteUri: post.uri, detached: nowDetached)
            }
            if nowDetached { detached.insert(post.uri) } else { detached.remove(post.uri) }
        } catch {
            self.error = friendlyError(error)
        }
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

/// Editing reply controls on a thread you already posted. Same rules as the composer's
/// version, but this one saves immediately against the existing threadgate record.
struct ThreadGateSheet: View {
    @Binding var gate: ReplyGate
    @Binding var quotesDisabled: Bool
    var onSave: () async -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var saving = false

    var body: some View {
        NavigationStack {
            Form {
                Section("Who can reply") {
                    Toggle("Everybody", isOn: Binding(
                        get: { gate.everybody },
                        set: { on in
                            gate.everybody = on
                            if on { gate.mentioned = false; gate.following = false; gate.followers = false; gate.lists = [] }
                        }))
                    if !gate.everybody {
                        Toggle("People I mention", isOn: $gate.mentioned)
                        Toggle("People I follow", isOn: $gate.following)
                        Toggle("My followers", isOn: $gate.followers)
                        if gate.nobody {
                            Label("Nobody new will be able to reply.", systemImage: "info.circle")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
                Section {
                    Toggle("Let others quote this post", isOn: Binding(
                        get: { !quotesDisabled }, set: { quotesDisabled = !$0 }))
                } footer: {
                    Text("Stops new quote posts. Detach ones that already exist from the quotes list.")
                }
            }
            .navigationTitle("Reply controls")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button(saving ? "Saving…" : "Save") {
                        Task {
                            saving = true
                            await onSave()
                            saving = false
                            dismiss()
                        }
                    }
                    .disabled(saving)
                }
            }
        }
        .presentationDetents([.medium])
    }
}

/// Pull-to-refresh only when the screen actually wants it — one-post comments live in a
/// system sheet that dismisses on a top pull, so the refresh spinner must not fight that.
private struct OptionalRefreshable: ViewModifier {
    let enabled: Bool
    let action: () async -> Void

    func body(content: Content) -> some View {
        if enabled {
            content.refreshable { await action() }
        } else {
            content
        }
    }
}
