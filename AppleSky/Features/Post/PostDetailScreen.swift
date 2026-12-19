import SwiftUI

/// Flow and the browser already present their comments in a sheet. Present
/// replies, quotes, sign-in and sharing here so dismissing them keeps the thread
/// in place. Full-page destinations go back to the visible app stack.
struct PresentedThread: View {
    let post: PostView
    var browserScroll: BrowserThreadScroll? = nil
    var drawerMoving = false
    @Environment(Router.self) private var parent
    @Environment(\.dismiss) private var dismiss
    @State private var local = Router()

    var body: some View {
        PostDetailScreen(uri: post.uri, compactHeader: post,
                         commentsOnly: browserScroll == nil, browserScroll: browserScroll, drawerMoving: drawerMoving)
            .modifier(PostPresentations())
            .environment(local)
            .onChange(of: local.homePath.last) { _, destination in
                guard let destination else { return }
                dismiss()
                parent.push(destination)
            }
    }
}

/// Keep scrolling measurements off SwiftUI's update path. Only the jump action
/// needs the positions, measured relative to the content rather than the window.
@MainActor
final class TopCommentNavigator {
    enum Direction { case next, previous }

    var offset: CGFloat = 0
    private var tops: [String: CGFloat] = [:]
    // A short final comment may not scroll all the way to the top. Remember
    // which one we requested until the reader takes over with a manual drag.
    private var selected: String?

    func record(_ id: String, at top: CGFloat) { tops[id] = top }
    func resumeManualScroll() { selected = nil }

    func reset() {
        selected = nil
        offset = 0
        tops.removeAll()
    }

    func retain(_ ids: [String]) {
        let remaining = Set(ids)
        tops = tops.filter { remaining.contains($0.key) }
        if let selected, !remaining.contains(selected) { self.selected = nil }
    }

    func move(_ direction: Direction, in ids: [String]) -> String? {
        let target: Int
        if let selected, let index = ids.firstIndex(of: selected) {
            target = index + (direction == .next ? 1 : -1)
        } else {
            // After a drag, jump to the closest header in the requested direction.
            // Allow a point of rounding at the top edge.
            switch direction {
            case .next:
                target = (ids.lastIndex { (tops[$0] ?? .infinity) <= offset + 1 } ?? -1) + 1
            case .previous:
                target = ids.lastIndex { (tops[$0] ?? .infinity) < offset - 1 } ?? -1
            }
        }
        guard ids.indices.contains(target) else { return nil }
        selected = ids[target]
        return selected
    }
}

extension ThreadView {
    /// Follow only the parent chain, skipping unavailable entries and the focused post.
    var earlierPosts: [PostView] {
        var seen = Set([post?.uri].compactMap { $0 })
        var result: [PostView] = []
        var node = parent
        while let current = node {
            if let parentPost = current.post {
                guard seen.insert(parentPost.uri).inserted else { break }
                result.append(parentPost)
            }
            node = current.parent
        }
        return result.reversed()
    }
}

/// A fetched thread is replaced as a unit. Keep just its current layout,
/// including the IDs used by the jump buttons, across unrelated view updates.
final class ThreadReplyLayout {
    struct Options: Equatable {
        var sort: ThreadSort = .hotness
        var hidden: Set<String> = []
        var hiddenByOwner: Set<String> = []
        var showingHidden = false
        var collapsed: Set<String> = []
    }

    struct Row: Identifiable {
        let id: String
        // The tree already owns the post and all of its embeds.
        let node: ThreadView
        let indent: Int
        let childCount: Int
        let collapsed: Bool
        let hiddenByOwner: Bool
        let continues: Bool
    }

    final class Cache {
        private var last: ThreadReplyLayout?

        func layout(for root: ThreadView, options: Options) -> ThreadReplyLayout {
            if let last, last.root === root, last.options == options { return last }
            let result = ThreadReplyLayout(root, options: options)
            last = result
            return result
        }
    }

    private let root: ThreadView
    private let options: Options
    let rows: [Row]
    let topIDs: [String]
    let parents: [PostView]

    private init(_ root: ThreadView, options: Options) {
        self.root = root
        self.options = options
        parents = root.earlierPosts
        var rows: [Row] = []
        var topIDs: [String] = []
        func visit(_ nodes: [ThreadView], depth: Int) {
            for node in options.sort.ordered(nodes) {
                guard let post = node.post, !options.hidden.contains(post.uri) else { continue }
                let hidden = options.hiddenByOwner.contains(post.uri)
                guard !hidden || options.showingHidden else { continue }
                let children = node.replies ?? []
                let count = children.count { $0.post != nil }
                let collapsed = options.collapsed.contains(post.uri)
                let id = (depth == 0 ? "top-" : "nest-") + post.uri
                if depth == 0 { topIDs.append(id) }
                // Keep the original limits on indentation and inline nesting.
                let descend = count > 0 && depth < 12
                let more = count > 0 || (post.replyCount ?? 0) > 0
                rows.append(Row(id: id, node: node, indent: min(depth, 5), childCount: count,
                                collapsed: collapsed, hiddenByOwner: hidden,
                                continues: !collapsed && !descend && more))
                if descend && !collapsed { visit(children, depth: depth + 1) }
            }
        }
        visit(root.replies ?? [], depth: 0)
        self.rows = rows
        self.topIDs = topIDs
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
    var browserScroll: BrowserThreadScroll? = nil
    var drawerMoving = false

    @Environment(SessionStore.self) private var session
    @Environment(AppSettings.self) private var settings
    @Environment(Router.self) private var router
    @State private var thread: ThreadView?
    @State private var lastVisit: (uri: String, generation: Int, at: ContinuousClock.Instant)?
    @State private var error: String?
    @State private var replyText = ""
    @State private var replyBusy = false
    @FocusState private var replyFocused: Bool
    @State private var lightboxMedia: LightboxSelection?
    @State private var interactions = InteractionStore.shared
    /// Replies the thread's author has hidden, plus whether *I* am that author.
    @State private var hiddenReplies: Set<String> = []
    @State private var showingHidden = false
    @State private var readingPosition = ScrollPosition(id: "main", anchor: .top)
    @State private var threadSort: ThreadSort = .hotness
    @State private var showingGate = false
    /// Comment subtrees the reader has collapsed, by post URI.
    @State private var collapsed: Set<String> = []
    @State private var gate = ReplyGate()
    @State private var quotesDisabled = false
    @State private var jumps = TopCommentNavigator()
    @State private var replyCache = ThreadReplyLayout.Cache()
    @Namespace private var threadContent
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Group {
            if thread != nil || compactHeader != nil {
                threadList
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
        .onChange(of: focusedPost?.uri, initial: true) { _, viewed in
            if let viewed, viewed == uri { session.viewedSubscription(viewed) }
        }
        .task(id: uri) {
            let generation = session.generation
            // A quick round trip via the author should preserve the live thread
            // and composer. Pull-to-refresh and explicit reloads always bypass this.
            if let lastVisit, lastVisit.uri == uri, lastVisit.generation == generation,
               ProfileSwipeMotion.isRecent(lastVisit.at.duration(to: .now)), thread != nil, error == nil { return }
            await load()
            guard !Task.isCancelled, generation == session.generation else { return }
            await loadGate()
            if !Task.isCancelled, generation == session.generation, thread != nil, error == nil {
                lastVisit = (uri, generation, .now)
            }
        }
        // Edge-to-edge viewer — not a sheet sliding up over the post.
        .fullScreenCover(item: $lightboxMedia) { media in
            MediaLightbox(media)
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if let post = focusedPost {
                bottomBar(post)
                    .padding(.horizontal, 14)
                    .padding(.top, 8)
                    // One-post mode ignores the home-indicator safe area so the panel can run
                    // edge-to-edge; pad the composer clear of it ourselves.
                    .padding(.bottom, commentsOnly ? 28 : 6)
            }
        }
        .interactiveProfilePush(post: commentsOnly ? nil : focusedPost,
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
            guard !Task.isCancelled else { return }
            // Insert the context and resolve the initial anchor in the same layout pass.
            // Subsequent refreshes must preserve the reader's current scroll position.
            if thread == nil, !commentsOnly, fetched.parent != nil, !readingPosition.isPositionedByUser {
                readingPosition.scrollTo(id: "main", anchor: .top)
            }
            thread = fetched
            // Fresh viewer state: drop any optimistic like/repost the server has already
            // answered, and any whose write never landed.
            var fresh = fetched.earlierPosts
            if let p = fetched.post { fresh.insert(p, at: 0) }
            interactions.reconcile(with: fresh)
            interactions.reconcileReplies(in: fetched)
        } catch {
            self.error = friendlyError(error)
        }
    }

    // MARK: Layout

    private var focusedPost: PostView? {
        (thread?.post ?? compactHeader).map(interactions.currentVersion(of:))
    }

    private var threadList: some View {
        let layout = thread.map { root in
            replyCache.layout(for: root, options: .init(
                sort: threadSort, hidden: interactions.hiddenURIs, hiddenByOwner: hiddenReplies,
                showingHidden: showingHidden, collapsed: collapsed))
        }
        let parents = commentsOnly ? [] : (layout?.parents ?? []).filter {
            !interactions.isHidden($0.uri) && !settings.hidesAsNsfw($0)
                && $0.author.viewer?.muted != true && $0.author.viewer?.blocking == nil
        }
        let topIds = layout?.topIDs ?? []
        let focused = focusedPost
        return ScrollViewReader { proxy in
            GeometryReader { viewport in
                ScrollView {
                    // The parent chain sits above the initial scroll target. Give it exact
                    // heights before anchoring "main" so scrolling back never refines an
                    // estimate above the reader. The much larger reply tree stays lazy.
                    VStack(alignment: .leading, spacing: 0) {
                        ForEach(parents) { parent in
                            CompactPostRow(post: interactions.currentVersion(of: parent), indent: 0,
                                           deferThumbnail: parent.uri != parents.last?.uri)
                                .overlay(alignment: .bottom) { Divider().padding(.leading, 42) }
                                .id(parent.uri)
                        }
                        // Even a short reply with no comments can rest at the top.
                        LazyVStack(alignment: .leading, spacing: 0) {
                            if let post = focused {
                                Group {
                                    if commentsOnly {
                                        CommentsHeader(post: post)
                                    } else {
                                        MainPostView(post: post,
                                                     focusReply: drawerMoving ? nil : { replyFocused = true }) { media, index in
                                            lightboxMedia = LightboxSelection(media, start: index)
                                        }
                                    }
                                }
                            }
                            Divider()
                            if let layout {
                                commentSortRow
                                replies(layout)
                            } else if let error {
                                ErrorRetryView(message: error) { await load() }
                            } else {
                                ProgressView().frame(maxWidth: .infinity).padding(.top, 24)
                            }
                        }
                        .frame(minHeight: parents.isEmpty ? nil : viewport.size.height, alignment: .top)
                        .id("main")
                    }
                    .scrollTargetLayout()
                    .padding(.horizontal, 12)
                    .coordinateSpace(name: threadContent)
                    .threadPostSurface()
                }
                .scrollPosition($readingPosition, anchor: .top)
                .threadBackdrop()
                .onScrollGeometryChange(for: CGFloat.self) { geometry in
                    geometry.contentOffset.y + geometry.contentInsets.top
                } action: { _, offset in
                    jumps.offset = offset
                    browserScroll?.offset = offset
                }
                .onScrollPhaseChange { _, phase in
                    if phase == .interacting { jumps.resumeManualScroll() }
                }
                .scrollDismissesKeyboard(.immediately)
                .modifier(OptionalRefreshable(enabled: !commentsOnly && browserScroll == nil) { await load() })
                .overlay(alignment: .bottomTrailing) {
                    if topIds.count >= 2 {
                        nextTopCommentButton(ids: topIds, proxy: proxy)
                    }
                }
                .onChange(of: uri) { _, _ in
                    jumps.reset()
                    readingPosition = ScrollPosition(id: "main", anchor: .top)
                }
                .onChange(of: threadSort) { jumps.resumeManualScroll() }
                .onChange(of: topIds) { _, ids in jumps.retain(ids) }
            }
        }
    }

    private func nextTopCommentButton(ids: [String], proxy: ScrollViewProxy) -> some View {
        func jump(_ direction: TopCommentNavigator.Direction) {
            guard let id = jumps.move(direction, in: ids) else { return }
            withAnimation(reduceMotion ? nil : .snappy(duration: 0.28)) {
                proxy.scrollTo(id, anchor: .top)
            }
        }

        return Image(systemName: "chevron.down")
            .font(.body.weight(.semibold))
            .foregroundStyle(.primary)
            .frame(width: 44, height: 44)
            .background(.ultraThinMaterial, in: Circle())
            .contentShape(Circle())
            .gesture(
                LongPressGesture(minimumDuration: 0.4, maximumDistance: 12)
                    .exclusively(before: TapGesture())
                    .onEnded { gesture in
                        switch gesture {
                        case .first: jump(.previous)
                        case .second: jump(.next)
                        }
                    }
            )
            .accessibilityElement()
            .accessibilityAddTraits(.isButton)
            .accessibilityLabel("Next top comment")
            .accessibilityHint("Touch and hold to go to the previous top-level comment.")
            .accessibilityAction { jump(.next) }
            .accessibilityAction(named: "Previous top-level comment") { jump(.previous) }
            .padding(.trailing, 10)
            .padding(.bottom, 10)
    }

    @ViewBuilder
    private func replies(_ layout: ThreadReplyLayout) -> some View {
        ForEach(layout.rows) { row in
            // One lazy stack child per reply, regardless of nesting depth.
            VStack(alignment: .leading, spacing: 0) {
                if let post = row.node.post {
                    CompactPostRow(post: interactions.currentVersion(of: post),
                                   indent: row.indent,
                                   replyCount: row.childCount,
                                   isCollapsed: row.collapsed,
                                   hiddenByOwner: row.hiddenByOwner,
                                   onToggleHidden: hideAction(for: post),
                                   onToggleCollapse: {
                                       withAnimation(.snappy) {
                                           if row.collapsed { collapsed.remove(post.uri) }
                                           else { collapsed.insert(post.uri) }
                                       }
                                   })
                        .opacity(row.hiddenByOwner ? 0.45 : 1)
                    Divider().padding(.leading, 52 + CGFloat(row.indent) * 16)
                    if row.continues { continueThreadRow(post, indent: row.indent) }
                }
            }
            .background {
                if row.indent == 0 {
                    Color.clear.onGeometryChange(for: CGFloat.self) { [threadContent] geometry in
                        geometry.frame(in: .named(threadContent)).minY
                    } action: { top in jumps.record(row.id, at: top) }
                }
            }
            .id(row.id)
        }
        if !hiddenReplies.isEmpty {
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
        .padding(.leading, 52 + CGFloat(indent) * 16)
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
        guard let post = thread?.post else { return }
        let rootUri = post.record?.reply?.root.uri ?? post.uri
        guard let rootDid = ATUri(rootUri)?.did else { return }
        let transport = session.transport
        let generation = session.generation
        let originalSort = threadSort
        let signedIn = session.isLoggedIn
        async let order = signedIn ? BskyAPI.threadSort(transport) : nil
        let record = await BskyAPI.threadgateRecord(transport, did: rootDid, postUri: rootUri)
        guard !Task.isCancelled, session.generation == generation else { return }
        hiddenReplies = Set(record.hiddenReplies)
        if rootDid == session.activeDid { gate = record.gate }
        let preference = await order
        guard !Task.isCancelled, session.generation == generation, threadSort == originalSort else { return }
        threadSort = preference ?? .hotness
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
                    ForEach(ThreadSort.commentSorts, id: \.self) { sort in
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
            .menuOrder(.fixed)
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

    @Environment(Router.self) private var router

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 4) {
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
                    }
                }
                .buttonStyle(.plain)
                PostHeaderActions(post: post)
            }

            PostContents(post: post, openLightbox: openLightbox)

            EarlierPostLink(post: post)
            HStack(spacing: 8) {
                Text(relativeTime(post.record?.createdAt ?? post.indexedAt))
                    .font(.caption).foregroundStyle(.secondary)
                EditedIndicator(post: post)
            }

            if let focusReply {
                // The actions belong to the post, so they travel with it — comment, repost,
                // like, bookmark and share in a row right under the timestamp.
                PostActionCluster(post: post, onReply: focusReply, showsMore: false)
                    .transition(.identity)
            }
        }
        .padding(.vertical, 10)
    }

}

/// Keep links, translations, media reveal and the lightbox consistent in posts and forum topics.
struct PostContents: View {
    let post: PostView
    var inForum = false
    let openLightbox: (PostMedia, Int) -> Void
    @Environment(AppSettings.self) private var settings
    @State private var revealed = false

    @State private var mediaCache = PostMediaCache()
    private var media: PostMedia? { mediaCache.media(for: post) }
    private var blurred: Bool { settings.nsfw == .blurred && ContentLabels.isNsfw(post) && !revealed }

    var body: some View {
        let text = post.displayText(textOnly: settings.textOnly)
        if !text.isEmpty {
            PostTextView(text: text, facets: post.record?.facets, font: .body,
                         sourcePost: post,
                         translationID: post.uri, translationLangs: post.record?.langs)
        }
        if !settings.textOnly, let media { mediaGallery(media) }
        if let quoted = post.embed?.quotedRecord { QuotedPostCard(record: quoted, showFullText: true) }
        if let ext = post.embed?.external, media == nil {
            ExternalLinkCard(external: ext, sourcePost: post)
        }
    }

    @ViewBuilder
    private func mediaGallery(_ media: PostMedia) -> some View {
        let hasVideo = media.items.contains(where: \.isVideo)
        VStack(spacing: 6) {
            ForEach(media.items.enumerated(), id: \.offset) { i, item in
                Group {
                    // A video carries its own controls, so it is *not* wrapped in the
                    // open-the-lightbox button — that button used to eat every tap meant
                    // for play, scrub or mute. Tap the picture or the expand control for full screen.
                    if item.isVideo, let url = item.playlistURL {
                        galleryItem(media, index: i, item: item) {
                            MinimalVideoPlayer(url: url, aspect: item.aspect, autoplay: !inForum && !blurred,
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
                EditedIndicator(post: post)
                Text(relativeTime(post.record?.createdAt ?? post.indexedAt))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if !post.text.isEmpty {
                PostTextView(text: post.text, facets: post.record?.facets, font: .body,
                             sourcePost: post,
                             translationID: post.uri, translationLangs: post.record?.langs)
            }
            if let quoted = post.embed?.quotedRecord {
                QuotedPostCard(record: quoted, showFullText: true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, 12)
    }
}

/// The image or placeholder can never change a compact row's height.
struct ThreadThumbnailFrame<Content: View>: View {
    let aspect: Double
    @ViewBuilder let content: () -> Content

    var body: some View {
        Rectangle().fill(.quaternary)
            .aspectRatio(CGFloat(max(0.6, min(aspect, 2))), contentMode: .fit)
            .frame(maxWidth: 180)
            .overlay { content() }
            .clipShape(RoundedRectangle(cornerRadius: 8))
    }
}

/// Ancestor/reply row.
struct CompactPostRow: View {
    let post: PostView
    let indent: Int
    var deferThumbnail = false
    @State private var zoomFrame = PostZoomFrame()
    @State private var thumbnailVisible = false
    /// How many children are actually loaded under this one, for the collapse label.
    var replyCount: Int = 0
    var isCollapsed = false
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
                    .frame(height: 44)
                    .onTapGesture(perform: openPost)
                    .doubleTapToLike(post, heartSize: 44)
                VStack(alignment: .leading, spacing: 3) {
                    header
                    comment
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                        .onTapGesture(perform: openPost)
                        .doubleTapToLike(post, heartSize: 44)
                    // These links have their own destinations. Keep them outside the
                    // tap target that opens the enclosing reply, even for empty replies.
                    if let quoted = post.embed?.quotedRecord {
                        QuotedPostCard(record: quoted, showFullText: true)
                    } else if let link = post.embed?.external, !PostMedia.isGifExternal(link.uri) {
                        ExternalLinkCard(external: link, sourcePost: post)
                    }
                    if isCollapsed, replyCount > 0, let onToggleCollapse {
                        Button("Show \(replyCount) \(replyCount == 1 ? "reply" : "replies")",
                               action: onToggleCollapse)
                            .font(.footnote.weight(.medium))
                            .buttonStyle(.plain)
                            .foregroundStyle(Color.accentColor)
                            .padding(.vertical, 6)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .contextMenu { actions }

            // Keep action taps out of the open-post and double-tap gesture area.
            // Reclaim the avatar gutter as a thread gets deeper.
            PostActionCluster(post: post, onReply: reply, compact: true, hiddenByOwner: hiddenByOwner,
                              onToggleHidden: onToggleHidden, comment: true, replyVisibility: replyVisibility)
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
        .postZoomSource(zoomFrame)
        .accessibilityElement(children: .contain)
    }

    private func openPost() {
        zoomFrame.capture(post.uri)
        router.open(post)
    }

    private var header: some View {
        HStack(spacing: 4) {
            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 5) {
                    Button(action: openProfile) {
                        AuthorNameView(author: post.author, font: .footnote.weight(.semibold), badgeSize: 11)
                            .frame(minHeight: 22)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("comment-author")
                    .accessibilityHint("Open profile")
                    Text(relativeTime(post.record?.createdAt ?? post.indexedAt))
                        .font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                }
                Button(action: openProfile) {
                    Text(verbatim: "@\(post.author.handle)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .frame(minHeight: 20)
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("comment-handle")
                .accessibilityHint("Open profile")
            }
            Spacer(minLength: 0)
            EditedIndicator(post: post)
            WatchButton(post: post)
        }
    }

    private var comment: some View {
        VStack(alignment: .leading, spacing: 4) {
            let text = post.displayText(textOnly: settings.textOnly)
            if !text.isEmpty {
                PostTextView(text: text, facets: post.record?.facets,
                             font: .body, sourcePost: post,
                             translationID: post.uri, translationLangs: post.record?.langs)
            }
            if !settings.textOnly, let first = PostMedia.source(post.embed)?.first {
                let thumbnail = ThreadThumbnailFrame(aspect: first.aspect) {
                    if !deferThumbnail || thumbnailVisible {
                        CachedImage(url: first.thumbURL ?? first.fullURL, targetWidth: 180)
                            .blur(radius: settings.nsfw == .blurred && ContentLabels.isNsfw(post) ? 20 : 0)
                    }
                }
                if deferThumbnail {
                    thumbnail.onScrollVisibilityChange(threshold: 0.01) { visible in
                        if visible { thumbnailVisible = true }
                    }
                } else {
                    thumbnail
                }
            }
        }
    }

    private func reply() {
        guard session.isLoggedIn else { router.showingLogin = true; return }
        router.compose(replyingTo: post)
    }

    private func openProfile() {
        router.push(.profile(actor: post.author.did))
    }

    private var replyVisibility: ReplyVisibilityAction? {
        guard replyCount > 0, let onToggleCollapse else { return nil }
        return ReplyVisibilityAction(collapsed: isCollapsed, toggle: onToggleCollapse)
    }

    @ViewBuilder
    private var actions: some View {
        replyVisibility
        if let onToggleHidden {
            Button(role: hiddenByOwner ? nil : .destructive, action: onToggleHidden) {
                Label(hiddenByOwner ? "Unhide reply" : "Hide reply",
                      systemImage: hiddenByOwner ? "eye" : "eye.slash")
            }
        }
        PostContextMenu(post: post, compact: true)
    }
}

/// Quote embed card.
struct ExternalLinkCard: View {
    let external: EmbedExternalView
    var sourcePost: PostView? = nil
    @Environment(AppSettings.self) private var settings

    @Environment(Router.self) private var router

    var body: some View {
        if let url = URL(string: external.uri) {
            Button {
                router.openBrowser(url: url, post: sourcePost)
            } label: {
                HStack(spacing: 10) {
                    if !settings.textOnly, let thumb = external.thumb.flatMap(URL.init(string:)) {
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
    @State private var index = PostPageIndex()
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
                    .postListRow()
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
        .postListCanvas()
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
            posts += index.newPosts(page.posts, reset: cursor == nil)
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
