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

/// Ancestors have exact heights above the reading anchor. Mount a small
/// group nearest the focus instead of constructing up to 80 rows on a tap.
struct ThreadContextWindow {
    static let batch = 6
    let posts: [PostView]
    let hasEarlier: Bool

    init(_ parents: [PostView], limit: Int, include: (PostView) -> Bool) {
        var nearest = [PostView]()
        var more = false
        for post in parents.reversed() where include(post) {
            if nearest.count >= limit { more = true; break }
            nearest.append(post)
        }
        posts = nearest.reversed()
        hasEarlier = more
    }
}

/// A fetched thread is replaced as a unit. Keep just its current layout,
/// including the IDs used by the jump buttons, across unrelated view updates.
final class ThreadReplyLayout {
    // The 13th visible level keeps a continuation link. Fetch one extra
    // level to detect replies even when the server omits replyCount.
    static let lastIndentLevel = 12
    static let requestDepth = lastIndentLevel + 2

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
                let descend = count > 0 && depth < Self.lastIndentLevel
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
    @Environment(\.dismiss) private var dismiss
    @State private var thread: ThreadView?
    @Environment(\.scenePhase) private var scenePhase
    @State private var incoming: ThreadView?
    @State private var unread = Set<String>()
    @State private var revealReply: String?
    @State private var sendFailure: String?
    @State private var revision = 0
    @State private var lastVisit: (uri: String, generation: Int, at: ContinuousClock.Instant)?
    @State private var error: String?
    @FocusState private var replyFocused: Bool
    @State private var lightboxMedia: LightboxSelection?
    @State private var interactions = InteractionStore.shared
    /// Replies the thread's author has hidden, plus whether *I* am that author.
    @State private var hiddenReplies: Set<String> = []
    @State private var showingHidden = false
    @State private var parentLimit = ThreadContextWindow.batch
    @State private var readingPosition = ScrollPosition(id: "main", anchor: .top)
    @State private var initialReplyPositionResolved = false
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

    private var isStandalone: Bool { !commentsOnly && browserScroll == nil }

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
        // Keep the native Back button and interactive swipe while the post scrolls
        // under the floating controls. Embedded drawers own their navigation.
        .navigationTitle("")
        .navigationBarTitleDisplayMode(.inline)
        .toolbarBackground(isStandalone ? .hidden : .automatic, for: .navigationBar)
        .toolbar {
            if isStandalone, let post = focusedPost {
                ToolbarItem(placement: .principal) {
                    PostAuthorTitle(author: post.author)
                }
                ToolbarItem(placement: .topBarTrailing) {
                    WatchButton(post: post, floating: true)
                        .glassEffect(.regular.interactive(), in: .circle)
                        .accessibilityIdentifier("post-watch")
                }
                .sharedBackgroundVisibility(.hidden)
            } else if isMyThread && !commentsOnly {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Reply controls", systemImage: "bubble.left.and.exclamationmark.bubble.right") {
                        showingGate = true
                    }
                }
            }
        }
        .sheet(isPresented: $showingGate) {
            ThreadGateSheet(gate: $gate, quotesDisabled: $quotesDisabled) { await saveGate() }
        }
        .onChange(of: focusedPost?.uri, initial: true) { _, viewed in
            if let viewed, viewed == uri { session.viewedSubscription(viewed) }
        }
        .onChange(of: thread?.post?.uri, initial: true) {
            if let post = thread?.post { ReadingLog.shared.post(post) }
        }
        .task(id: scenePhase == .active && !drawerMoving ? "\(uri)-\(session.generation)" : nil) {
            guard scenePhase == .active, !drawerMoving else { return }
            await monitorReplies()
        }
        .task(id: session.liveReplies.published?.uri) {
            guard let reply = session.liveReplies.published, reply.record?.embed != nil,
                  let parent = reply.record?.reply?.parent.uri,
                  parent == uri || thread.map({ LiveReplies.ids($0).contains(parent) }) == true else { return }
            let generation = session.generation
            // Fetch just the newly indexed child to replace its temporary media label.
            for delay in [1, 2, 5] {
                do { try await Task.sleep(for: .seconds(delay)) } catch { return }
                guard generation == session.generation, !Task.isCancelled else { return }
                guard let indexed = try? await session.withAuthRetry({ t in
                    try await BskyAPI.posts(t, uris: [reply.uri]).first
                }), indexed.uri == reply.uri, indexed.cid == reply.cid, indexed.embed != nil,
                   !Task.isCancelled, generation == session.generation, let thread else { continue }
                self.thread = LiveReplies.inserting(indexed, into: thread, replacingPreview: true)
                if let incoming { self.incoming = LiveReplies.inserting(indexed, into: incoming, replacingPreview: true) }
                break
            }
        }
        .onChange(of: session.liveReplies.published?.uri) {
            guard let reply = session.liveReplies.published, let post = focusedPost,
                  let ref = reply.record?.reply else { return }
            let base = thread ?? ThreadView()
            if thread == nil { base.post = post }
            let updated = session.liveReplies.merging(into: base, serverSnapshot: false)
            guard updated !== base else { return }
            thread = updated
            if let incoming { self.incoming = session.liveReplies.merging(into: incoming, serverSnapshot: false) }
            collapsed.remove(ref.parent.uri)
            revealReply = reply.uri
        }
        .alert("Couldn’t send reply", isPresented: Binding(get: { sendFailure != nil }, set: { if !$0 { sendFailure = nil } })) {
            Button("OK") { sendFailure = nil }
        } message: { Text(sendFailure ?? "") }
        .task(id: uri) {
            let generation = session.generation
            // A quick round trip via the author should preserve the live thread
            // and composer. Pull-to-refresh and explicit reloads always bypass this.
            if let lastVisit, lastVisit.uri == uri, lastVisit.generation == generation,
               ProfileSwipeMotion.isRecent(lastVisit.at.duration(to: .now)), thread != nil, error == nil { return }
            if let raw = session.forum?.recentOrder(), let sort = ThreadSort(rawValue: raw) {
                threadSort = sort
            }
            let expectedSort = threadSort
            async let preference = session.commentOrder()
            async let earlyGate: Void = loadGate(for: compactHeader)
            await load(opening: isStandalone)
            guard !Task.isCancelled, generation == session.generation else { return }
            await earlyGate
            if compactHeader == nil || compactHeader?.forumRoot != thread?.post?.forumRoot {
                await loadGate(for: thread?.post)
            }
            let sort = await preference
            if !Task.isCancelled, generation == session.generation, threadSort == expectedSort, let sort {
                threadSort = sort
            }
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
            ThreadComposer(post: post, replyFocused: $replyFocused, sendFailure: $sendFailure)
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

    private func load(opening: Bool = false) async {
        error = nil
        let generation = session.generation
        do {
            let fetched: ThreadView
            if opening, let task = PostSeed.shared.opening.take(uri: uri, generation: generation) {
                fetched = try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
            } else {
                fetched = try await session.withAuthRetry { [uri] t in try await BskyAPI.thread(t, uri: uri, depth: ThreadReplyLayout.requestDepth) }
            }
            guard !Task.isCancelled, session.generation == generation else { return }
            // Embedded drawers keep their existing scroll and drag behavior.
            if thread == nil, browserScroll != nil, !commentsOnly, fetched.parent != nil,
               !readingPosition.isPositionedByUser {
                readingPosition.scrollTo(id: "main", anchor: .top)
            }
            revision &+= 1
            incoming = nil
            unread.removeAll()
            thread = session.liveReplies.merging(into: fetched)
            // Fresh viewer state: drop any optimistic like/repost the server has already
            // answered, and any whose write never landed.
            var fresh = fetched.earlierPosts
            if let p = fetched.post { fresh.insert(p, at: 0) }
            interactions.reconcile(with: fresh)
            interactions.reconcileReplies(in: fetched)
        } catch {
            guard !Task.isCancelled, session.generation == generation else { return }
            self.error = friendlyError(error)
        }
    }

    // Only fetch while this thread is visible. Stage new rows separately so
    // sorting and variable-height media cannot displace a reader mid-scroll.
    private func monitorReplies() async {
        let generation = session.generation
        var delay = 16
        while !Task.isCancelled {
            do { try await Task.sleep(for: .seconds(delay)) } catch { return }
            guard !Task.isCancelled, generation == session.generation else { return }
            guard thread != nil, NetworkMonitor.shared.isOnline else { continue }
            let start = revision
            do {
                let fetched = try await session.withAuthRetry { [uri] t in
                    try await BskyAPI.thread(t, uri: uri, depth: ThreadReplyLayout.requestDepth, parentHeight: 0)
                }
                guard !Task.isCancelled, generation == session.generation, start == revision,
                      let thread, fetched.post?.uri == uri else { continue }
                delay = 16
                fetched.parent = thread.parent
                let updated = session.liveReplies.merging(into: fetched)
                let known = LiveReplies.ids(thread)
                let returned = LiveReplies.ids(updated)
                let added = returned.subtracting(known)
                if !added.isEmpty, let post = thread.post {
                    let root = post.record?.reply?.root.uri ?? post.uri
                    if let owner = ATUri(root)?.did {
                        let record = await BskyAPI.threadgateRecord(session.transport, did: owner, postUri: root)
                        guard !Task.isCancelled, generation == session.generation, start == revision, self.thread === thread else { continue }
                        hiddenReplies = Set(record.hiddenReplies)
                    }
                }
                let candidates = added.isEmpty ? [] : replyCacheRows(updated).filter { row in
                    guard let post = row.node.post else { return false }
                    return added.contains(post.uri) && !settings.hidesAsNsfw(post) &&
                        post.author.viewer?.muted != true && post.author.viewer?.blocking == nil
                }
                unread = Set(candidates.compactMap { $0.node.post?.uri })
                incoming = unread.isEmpty ? nil : updated
                if unread.isEmpty, needsHydration(thread), known.isSubset(of: returned) { self.thread = updated }
            } catch {
                delay = min(delay * 2, 120)
            }
        }
    }

    private func needsHydration(_ node: ThreadView) -> Bool {
        if let post = node.post, post.author.did == session.activeDid,
           post.record?.embed != nil, post.embed == nil, post.viewer == nil { return true }
        return node.replies?.contains(where: needsHydration) == true
    }

    private func replyCacheRows(_ snapshot: ThreadView) -> [ThreadReplyLayout.Row] {
        ThreadReplyLayout.Cache().layout(for: snapshot, options: .init(
            sort: threadSort, hidden: interactions.hiddenURIs, hiddenByOwner: hiddenReplies,
            showingHidden: showingHidden, collapsed: collapsed)).rows
    }

    private func showIncoming() {
        guard let incoming else { return }
        revealReply = replyCacheRows(incoming).first(where: { unread.contains($0.node.post?.uri ?? "") })?.node.post?.uri
        thread = incoming
        interactions.reconcileReplies(in: incoming)
        self.incoming = nil
        unread.removeAll()
        revision &+= 1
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
        let context = ThreadContextWindow(commentsOnly ? [] : layout?.parents ?? [], limit: parentLimit) {
            !interactions.isHidden($0.uri) && !settings.hidesAsNsfw($0)
                && $0.author.viewer?.muted != true && $0.author.viewer?.blocking == nil
        }
        let parents = context.posts
        let topIds = layout?.topIDs ?? []
        let focused = focusedPost
        let positionReplyOnOpen = isStandalone && !parents.isEmpty && focused?.uri == uri
        return ScrollViewReader { proxy in
            GeometryReader { viewport in
                ScrollView {
                    // The parent chain sits above the initial scroll target. Give it exact
                    // heights before anchoring "main" so scrolling back never refines an
                    // estimate above the reader. The much larger reply tree stays lazy.
                    VStack(alignment: .leading, spacing: 0) {
                        if context.hasEarlier {
                            Button {
                                // Reveal the preceding page with one familiar row for context.
                                parentLimit += ThreadContextWindow.batch
                                if let anchor = parents.first?.uri {
                                    readingPosition.scrollTo(id: anchor, anchor: .bottom)
                                }
                            } label: {
                                Label("Show earlier posts", systemImage: "chevron.up")
                                    .font(.subheadline.weight(.medium))
                                    .frame(maxWidth: .infinity, minHeight: 44)
                                    .contentShape(Rectangle())
                            }
                        }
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
                                        MainPostView(post: post, inBrowser: browserScroll != nil,
                                                     replyControls: isStandalone && isMyThread ? { showingGate = true } : nil,
                                                     focusReply: drawerMoving ? nil : { replyFocused = true }) { media, index in
                                            lightboxMedia = LightboxSelection(media, start: index)
                                        }
                                    }
                                }
                            }
                            Divider()
                            if let layout {
                                commentSortRow
                                replies(layout, jump: videoJump(for: focused, proxy: proxy))
                            } else if let error {
                                ErrorRetryView(message: error) { await load() }
                            } else {
                                ProgressView().frame(maxWidth: .infinity).padding(.top, 24)
                            }
                        }
                        .frame(minHeight: parents.isEmpty ? nil : viewport.size.height, alignment: .top)
                        .onGeometryChange(for: CGFloat?.self) { [threadContent] geometry in
                            guard positionReplyOnOpen else { return nil }
                            return geometry.frame(in: .named(threadContent)).minY
                        } action: { origin in
                            guard let origin, origin.isFinite, origin > 0, !initialReplyPositionResolved else { return }
                            initialReplyPositionResolved = true
                            // A seeded post can already be at the "main" ID before the parents
                            // arrive. Use its actual position once they enter the layout.
                            var transaction = Transaction()
                            transaction.disablesAnimations = true
                            withTransaction(transaction) { readingPosition.scrollTo(y: origin) }
                        }
                        .id("main")
                    }
                    .scrollTargetLayout()
                    .padding(.horizontal, 12)
                    .coordinateSpace(name: threadContent)
                    .threadPostSurface()
                }
                .scrollPosition($readingPosition, anchor: .top)
                .scrollEdgeEffectHidden(isStandalone, for: .top)
                .threadBackdrop()
                .onScrollGeometryChange(for: CGFloat.self) { geometry in
                    geometry.contentOffset.y + geometry.contentInsets.top
                } action: { _, offset in
                    jumps.offset = offset
                    browserScroll?.offset = offset
                }
                .onScrollPhaseChange { _, phase in
                    if phase == .interacting {
                        initialReplyPositionResolved = true
                        jumps.resumeManualScroll()
                    }
                }
                .scrollDismissesKeyboard(.immediately)
                .modifier(OptionalRefreshable(enabled: !commentsOnly && browserScroll == nil) { await load() })
                .overlay(alignment: .bottomTrailing) {
                    if topIds.count >= 2 {
                        nextTopCommentButton(ids: topIds, proxy: proxy)
                    }
                }
                .overlay(alignment: .top) {
                    if !unread.isEmpty {
                        ReplyUpdatesButton(count: unread.count, show: showIncoming)
                    }
                }
                .task(id: revealReply) {
                    guard let target = revealReply,
                          let row = layout?.rows.first(where: { $0.node.post?.uri == target }) else { return }
                    await Task.yield()
                    guard !Task.isCancelled else { return }
                    withAnimation(reduceMotion ? nil : .snappy) { proxy.scrollTo(row.id, anchor: .center) }
                    do { try await Task.sleep(for: .seconds(2)) } catch { return }
                    revealReply = nil
                }
                .onChange(of: uri) { _, _ in
                    jumps.reset()
                    parentLimit = ThreadContextWindow.batch
                    initialReplyPositionResolved = false
                    readingPosition = ScrollPosition(id: "main", anchor: .top)
                }
                .onChange(of: threadSort) { jumps.resumeManualScroll() }
                .onChange(of: topIds) { _, ids in jumps.retain(ids) }
            }
        }
    }

    private func videoJump(for post: PostView?, proxy: ScrollViewProxy) -> ((Double) -> Void)? {
        guard let post, !settings.textOnly, !settings.hidesAsNsfw(post),
              !(settings.nsfw == .blurred && ContentLabels.isNsfw(post)),
              PostMedia.source(post.embed)?.playlistURL != nil else { return nil }
        return { seconds in
            replyFocused = false
            let active = ActiveVideo.shared
            if commentsOnly {
                if active.post?.uri == post.uri {
                    active.jump(to: seconds, uri: post.uri)
                    dismiss()
                } else {
                    active.jump(to: seconds, uri: post.uri, onNextLoad: true)
                    router.open(post)
                }
            } else {
                active.jump(to: seconds, uri: post.uri)
                proxy.scrollTo("main", anchor: .top)
                Task { @MainActor in
                    await Task.yield()
                    withAnimation(reduceMotion ? nil : .snappy) {
                        proxy.scrollTo("movie-" + post.uri, anchor: .center)
                    }
                }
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
    private func replies(_ layout: ThreadReplyLayout, jump: ((Double) -> Void)?) -> some View {
        ForEach(layout.rows.enumerated(), id: \.element.id) { index, row in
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
                                   }, jump: jump)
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
            .background(row.node.post?.uri == revealReply ? Color.accentColor.opacity(0.10) : .clear, in: .rect(cornerRadius: 12))
            .onAppear {
                let upcoming = layout.rows.dropFirst(index + 1).prefix(8).lazy.compactMap {
                    $0.hiddenByOwner ? nil : $0.node.post
                }
                TranslationStore.shared.prefetch(upcoming, allowSensitive: settings.nsfw != .sfw)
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
            await loadGate(for: thread?.post)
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
    private func loadGate(for post: PostView?) async {
        guard let post, post.uri == uri else { return }
        let rootUri = post.record?.reply?.root.uri ?? post.uri
        guard let rootDid = ATUri(rootUri)?.did else { return }
        let transport = session.transport
        let generation = session.generation
        let record = await BskyAPI.threadgateRecord(transport, did: rootDid, postUri: rootUri)
        guard !Task.isCancelled, session.generation == generation else { return }
        hiddenReplies = Set(record.hiddenReplies)
        if rootDid == session.activeDid { gate = record.gate }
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
        session.chooseCommentOrder(sort)
    }

}

/// Draft and upload state belong to the composer. Typing should not
/// recompute the thread, its toolbar, or the ancestor chain.
private struct ThreadComposer: View {
    let post: PostView
    @FocusState.Binding var replyFocused: Bool
    @Binding var sendFailure: String?
    @Environment(Router.self) private var router
    @Environment(SessionStore.self) private var session
    @State private var replyText = ""
    @State private var replyBusy = false

    /// Quick text replies happen right here in the band where the actions used to live;
    /// anything with an image, a video, alt text or a content warning hands off to the full
    /// composer, carrying whatever is already typed. The image and send buttons sit inside
    /// the field itself, so the whole thing is one target under a thumb.
    var body: some View {
        let canSend = !replyBusy && !replyText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        return HStack(spacing: 10) {
            TextField("Write a comment…", text: $replyText, axis: .vertical)
                .focused($replyFocused)
                .disabled(replyBusy)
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
            .disabled(replyBusy)
            .accessibilityLabel("Reply with media")
            Button {
                Task { await sendReply(to: post) }
            } label: {
                Group {
                    if replyBusy {
                        SendingIndicator()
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
        .padding(.vertical, 8)
        .clipShape(.rect(cornerRadius: 22))
        .glassEffect(in: .rect(cornerRadius: 22))
    }

    private func sendReply(to post: PostView) async {
        replyBusy = true
        defer { replyBusy = false }
        do {
            try await PostReply.send(replyText, to: post, session: session)
            replyText = ""
            replyFocused = false
        } catch {
            sendFailure = friendlyError(error)
        }
    }
}

/// Keep the author in the title slot. In a leading toolbar group iOS
/// can collapse the text button and leave only the adjacent avatar.
private struct PostAuthorTitle: View {
    let author: ProfileViewBasic
    @Environment(Router.self) private var router

    var body: some View {
        HStack(spacing: 9) {
            FollowableAvatar(author: author, size: 28, openProfile: openProfile)
                .fixedSize()
            VStack(alignment: .leading, spacing: 0) {
                AuthorNameView(author: author, font: .subheadline.weight(.semibold), badgeSize: 11)
                    .minimumScaleFactor(0.85)
                if author.name != "@" + author.handle {
                    Text(verbatim: "@\(author.handle)").font(.caption2).foregroundStyle(.secondary)
                }
            }
            .lineLimit(1)
            .layoutPriority(1)
            .frame(minWidth: 52, idealWidth: 114, maxWidth: 140, minHeight: 44, alignment: .leading)
            .contentShape(Rectangle())
            .onTapGesture(perform: openProfile)
            .accessibilityAddTraits(.isButton)
            .accessibilityAction { openProfile() }
        }
        .padding(.horizontal, 7)
        .glassEffect(.regular, in: .capsule)
        .accessibilityIdentifier("post-author")
    }

    private func openProfile() { router.push(.profile(actor: author.did)) }
}

/// The focused post: full media, text, stats row, action bar.
struct MainPostView: View {
    let post: PostView
    let inBrowser: Bool
    var replyControls: (() -> Void)? = nil
    /// Focuses the comment composer down in the tab bar band — the action row's reply
    /// button. Nil in previews and anywhere there is no composer to focus.
    var focusReply: (() -> Void)? = nil
    let openLightbox: (PostMedia, Int) -> Void

    @Environment(Router.self) private var router

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if inBrowser {
                BrowserPostHeader(post: post) {
                    router.push(.profile(actor: post.author.did))
                }
            }

            PostContents(post: post, openLightbox: openLightbox)

            EarlierPostLink(post: post)
            HStack(spacing: 8) {
                Text(relativeTime(post.record?.createdAt ?? post.indexedAt))
                    .font(.caption).foregroundStyle(.secondary)
                EditedIndicator(post: post)
            }

            if let focusReply {
                PostActionCluster(post: post, onReply: focusReply, replyControls: replyControls)
                    .padding(.trailing, -8)
                    .transition(.identity)
            }
        }
        .padding(.top, inBrowser ? 0 : 10)
        .padding(.bottom, 10)
    }

}

/// Keep links, translations, media reveal and the lightbox consistent in posts and forum topics.
struct PostContents: View {
    let post: PostView
    var inForum = false
    var jump: ((Double) -> Void)? = nil
    let openLightbox: (PostMedia, Int) -> Void
    @Environment(AppSettings.self) private var settings
    @State private var revealed = false

    @State private var mediaCache = PostMediaCache()
    private var media: PostMedia? { mediaCache.media(for: post) }
    private var blurred: Bool { settings.nsfw == .blurred && ContentLabels.isNsfw(post) && !revealed }

    var body: some View {
        let text = post.displayText(textOnly: settings.textOnly)
        if !inForum, !settings.textOnly, let media { mediaGallery(media) }
        if !text.isEmpty {
            PostTextView(text: text, facets: post.record?.facets, font: .body,
                         sourcePost: post,
                         translationID: post.uri, translationLangs: post.record?.langs, jump: jump)
                .doubleTapToLike(post, enabled: !blurred)
        }
        if inForum, !settings.textOnly, let media { mediaGallery(media) }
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
                                .id("movie-" + post.uri)
                        }
                    } else {
                        galleryItem(media, index: i, item: item) {
                            // The feed already decoded the thumb, so it stands in while
                            // the full-size image lands — that's the wait you used to see
                            // opening a post from a profile.
                            Group {
                                if item.isGIF {
                                    PostThumbnail(item: item, width: 420, blurred: blurred)
                                        .aspectRatio(item.aspect == 1 ? nil : item.aspect, contentMode: .fit)
                                        .frame(maxWidth: .infinity)
                                } else {
                                    ProgressivePhoto(preview: item.thumbURL, width: 420,
                                                     full: item.fullURL ?? item.thumbURL, fullWidth: 600)
                                        .aspectRatio(item.aspect, contentMode: .fit)
                                }
                            }
                            .feedPinch(item, blurred: blurred, fit: true)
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
    @Environment(Router.self) private var router

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Button {
                    router.push(.profile(actor: post.author.did))
                } label: {
                    HStack(spacing: 8) {
                        AvatarView(url: post.author.avatar, size: 28)
                        AuthorNameView(author: post.author, font: .subheadline.weight(.semibold))
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityHint("Open profile")
                EditedIndicator(post: post)
                Text(relativeTime(post.record?.createdAt ?? post.indexedAt))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if !post.text.isEmpty {
                PostTextView(text: post.text, facets: post.record?.facets, font: .body,
                             sourcePost: post,
                             translationID: post.uri, translationLangs: post.record?.langs)
                    .doubleTapToLike(post)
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
    var jump: ((Double) -> Void)? = nil

    @Environment(Router.self) private var router
    @Environment(SessionStore.self) private var session
    @Environment(AppSettings.self) private var settings

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(alignment: .top, spacing: 10) {
                FollowableAvatar(author: post.author, size: 32, avatarIdentifier: "comment-avatar",
                                 openProfile: openProfile)
                    .frame(height: 44)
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

            // Keep action taps out of the open-post and double-tap gesture area.
            // Use the full width even on deep replies, keeping More at the right edge.
            HStack(spacing: 0) {
                PostActionCluster(post: post, onReply: reply, compact: true, showsMore: false, comment: true)
                PostMoreMenu(post: post, comment: true) { actions }
                    .foregroundStyle(.secondary)
            }
            .padding(.trailing, -8)
        }
        .padding(.top, 8)
        .padding(.bottom, 4)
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
                        .contentShape(Rectangle())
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
                             translationID: post.uri, translationLangs: post.record?.langs, jump: jump)
            }
            if !settings.textOnly, post.embed == nil, post.record?.embed != nil,
               post.uri == session.liveReplies.published?.uri {
                Label("Reply sent · Loading preview…", systemImage: "checkmark.circle")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            if !settings.textOnly, let first = PostMedia.source(post.embed)?.first {
                let thumbnail = ThreadThumbnailFrame(aspect: first.aspect) {
                    if !deferThumbnail || thumbnailVisible {
                        PostThumbnail(item: first, width: 180, blurred: settings.nsfw == .blurred && ContentLabels.isNsfw(post))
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

    @ViewBuilder
    private var actions: some View {
        if replyCount > 0, let onToggleCollapse {
            Button(isCollapsed ? "Expand replies" : "Collapse replies",
                   systemImage: isCollapsed ? "plus.circle" : "minus.circle",
                   action: onToggleCollapse)
        }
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
                if let error {
                    Button(error) { Task { await load() } }
                        .frame(maxWidth: .infinity)
                } else if loading {
                    ProgressView().frame(maxWidth: .infinity)
                }
            }
        }
        .preloadPostPage(cursor: error == nil ? cursor : nil) { await load() }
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
            cursor = page.posts.isEmpty || page.cursor == cursor ? nil : page.cursor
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
