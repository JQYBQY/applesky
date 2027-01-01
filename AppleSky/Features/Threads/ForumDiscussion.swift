import SwiftUI

/// Number only the visible posts in this snapshot. Navigation always targets a URI.
struct ForumTranscript: Equatable {
    let posts: [PostView]
    let positions: [String: Int]
    let contributions: [String: Int]

    init(root: PostView, summary: ForumSummary<ThreadView>) {
        self.init(posts: [root] + summary.newestFirst.reversed().compactMap(\.post))
    }

    init(posts: [PostView]) {
        self.posts = posts
        positions = Dictionary(uniqueKeysWithValues: posts.enumerated().map { ($1.uri, $0) })
        contributions = posts.reduce(into: [:]) { $0[$1.author.did, default: 0] += 1 }
    }

    func quotedParent(of post: PostView) -> PostView? {
        guard let parent = post.record?.reply?.parent.uri, let index = positions[parent],
              index > 0, parent != post.uri else { return nil }
        return posts[index]
    }
}

/// The viewport starts below the floating navigation controls. Only the
/// message body supplies travel space, never the action row.
enum ForumAuthorLayout {
    static func offset(top: CGFloat, body: CGFloat, author: CGFloat) -> CGFloat {
        min(max(0, -top), max(0, body - author))
    }
}

struct ForumDiscussion: View {
    let uri: String
    @Environment(SessionStore.self) private var session

    var body: some View {
        Group {
            if session.isLoggedIn, let watch = session.forum {
                ForumReader(uri: uri, watch: watch).id(ObjectIdentifier(watch))
            } else {
                SignInPrompt(feature: "Forum")
            }
        }
        // Retain the system back gesture and the watch button, with no
        // persistent title, toolbar material or scroll-edge fade over posts.
        .navigationTitle("")
        .toolbarBackground(.hidden, for: .navigationBar)
        .navigationBarTitleDisplayMode(.inline)
    }
}

private struct ForumReader: View {
    let uri: String
    let watch: ForumWatch
    @Environment(SessionStore.self) private var session
    @Environment(Router.self) private var router
    @Environment(AppSettings.self) private var settings
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var topic: ForumTranscript?
    @State private var previewing = false
    @Environment(\.scenePhase) private var phase
    @State private var newPosts: [String] = []
    @State private var jumpTo: String?
    @State private var visibility = ForumVisibility([])
    @State private var mode: NsfwPreference?
    @State private var error: String?
    @State private var request = UUID()
    @State private var lightbox: LightboxSelection?
    @State private var showingCollection = false
    @State private var contributions: [ThreadContribution] = []
    @State private var selectedKind: ThreadContributionKind?
    @State private var overview = false
    @State private var draft: String?
    @State private var destination: String?

    var body: some View {
        Group {
            if let topic, mode == settings.nsfw, let root = visible(topic.posts.first) {
                GeometryReader { geometry in
                    let rail: CGFloat = typeSize.isAccessibilitySize || geometry.size.width < 360
                        ? 0 : min(140, floor(geometry.size.width * 0.23))
                    ScrollViewReader { proxy in
                        ScrollView {
                            LazyVStack(alignment: .leading, spacing: 10) {
                                heading(root, topic: topic, proxy: proxy)
                                if let error {
                                    Button(error + " Retry") { Task { await load() } }
                                }
                                ForEach(topic.posts) { snapshot in
                                    if let post = visible(snapshot) {
                                        ForumMessage(post: post, root: root, topic: topic,
                                                     parent: visible(topic.quotedParent(of: post)), rail: rail,
                                                     jump: { proxy.scrollTo($0, anchor: .top) },
                                                     show: { media, index in lightbox = LightboxSelection(media, start: index, post: post) })
                                            .id(post.uri)
                                    }
                                }
                                if root.viewer?.replyDisabled != true {
                                    QuickReplyBar(post: root, isForum: true)
                                        .id(root.uri + "-topic-reply")
                                        .padding(.horizontal, 6)
                                        .padding(.top, 4)
                                        .accessibilityIdentifier("forum-topic-reply")
                                }
                                Button("Back to topic", systemImage: "arrow.up") {
                                    proxy.scrollTo("forum-heading", anchor: .top)
                                }
                                .frame(maxWidth: .infinity, minHeight: 44)
                            }
                            .padding(.horizontal, 8).padding(.bottom, 16)
                            .frame(maxWidth: 880)
                            .frame(maxWidth: .infinity)
                        }
                        .scrollDismissesKeyboard(.interactively)
                        .scrollEdgeEffectHidden(true, for: .top)
                        .background(Color(uiColor: .systemGroupedBackground))
                        .refreshable { await load() }
                        .overlay(alignment: .top) {
                            if let first = newPosts.first {
                                ReplyUpdatesButton(count: newPosts.count) {
                                    Task {
                                        await load()
                                        if self.topic?.positions[first] != nil { jumpTo = first }
                                    }
                                }
                            }
                        }
                        .task(id: jumpTo) {
                            guard let target = jumpTo else { return }
                            await Task.yield()
                            guard !Task.isCancelled else { return }
                            withAnimation(.snappy) { proxy.scrollTo(target, anchor: .center) }
                            jumpTo = nil
                        }
                        .sheet(isPresented: $showingCollection, onDismiss: {
                            defer { draft = nil; destination = nil }
                            guard session.forum === watch, let current = visible(root) else { return }
                            if let draft, current.viewer?.replyDisabled != true {
                                router.compose(replyingTo: current, text: draft, forum: true)
                            } else if let destination {
                                proxy.scrollTo(destination, anchor: .top)
                            }
                        }) {
                            NavigationStack {
                                LivingThread(root: root, entries: visibleContributions,
                                             jump: { destination = $0; showingCollection = false },
                                             add: root.viewer?.replyDisabled == true ? nil : { text in draft = text; showingCollection = false }, kind: selectedKind)
                                    .toolbar {
                                        ToolbarItem(placement: .confirmationAction) {
                                            Button("Done") { showingCollection = false }
                                        }
                                    }
                            }
                        }
                    }
                }
                .coordinateSpace(name: "forum-viewport")
            } else if let error {
                ErrorRetryView(message: error) { await load() }
            } else if topic != nil && mode == settings.nsfw {
                ContentUnavailableView("Topic unavailable", systemImage: "bubble.left")
            } else {
                ProgressView("Loading topic")
            }
        }
        .task(id: "\(uri)-\(settings.nsfw.rawValue)-\(watch.revision)") { await load(useCache: true) }
        .onChange(of: session.liveReplies.published?.uri) {
            guard let reply = session.liveReplies.published, reply.forumRoot == uri,
                  let topic, topic.positions[reply.uri] == nil, visible(reply) != nil else { return }
            self.topic = ForumTranscript(posts: topic.posts + [reply])
            jumpTo = reply.uri
        }
        .task(id: phase) {
            guard phase == .active else { return }
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(25)) } catch { return }
                guard !Task.isCancelled, session.forum === watch else { return }
                if !previewing && topic != nil && NetworkMonitor.shared.isOnline { await load(poll: true) }
            }
        }
        .fullScreenCover(item: $lightbox) { MediaLightbox($0) }
    }

    private func visible(_ snapshot: PostView?) -> PostView? {
        guard let snapshot else { return nil }
        let post = InteractionStore.shared.currentVersion(of: snapshot)
        return visibility.allows(post, settings: settings) ? post : nil
    }

    private var visibleContributions: [ThreadContribution] {
        contributions.filter { entry in
            visible(entry.post) != nil && (entry.highlighted == nil || visible(entry.highlighted) != nil)
        }
    }

    private func heading(_ root: PostView, topic: ForumTranscript, proxy: ScrollViewProxy) -> some View {
        let count = topic.posts.count - 1
        let people = topic.contributions.count
        let buttons = typeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading)) : AnyLayout(HStackLayout())
        return VStack(alignment: .leading, spacing: 8) {
            if PostMedia.source(root.embed) == nil || !root.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                Text(verbatim: root.forumSubject)
                    .font(.title3.bold()).lineLimit(3)
                    .accessibilityAddTraits(.isHeader)
            }
            if previewing {
                if error == nil { ProgressView("Loading replies").controlSize(.small) }
            } else {
                Text(people == 1 ? "1 participant" : "\(people) participants")
                    .font(.subheadline).foregroundStyle(.secondary)
            }
            buttons {
                Button("Reply to topic", systemImage: "arrowshape.turn.up.left.fill") {
                    router.compose(replyingTo: root, forum: true)
                }
                .buttonStyle(.borderedProminent)
                .disabled(root.viewer?.replyDisabled == true)
                if !typeSize.isAccessibilitySize { Spacer(minLength: 4) }
                if count > 0, let last = topic.posts.last {
                    Button("Last post", systemImage: "arrow.down.to.line") {
                        proxy.scrollTo(last.uri, anchor: .top)
                    }
                }
            }
            .font(.subheadline.weight(.semibold))
            let highlights = visibleContributions
            if watch.contains(uri) {
                Picker("Watch", selection: Binding(get: { watch.preference(for: uri) },
                    set: { watch.setPreference($0, for: uri) })) {
                    ForEach(ForumWatch.WatchPreference.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }.pickerStyle(.menu).font(.subheadline)
            }
            if !highlights.isEmpty {
                DisclosureGroup("Overview", isExpanded: $overview) {
                    ForEach(highlights.suffix(4).reversed()) { item in
                        Button { proxy.scrollTo(item.id, anchor: .center) } label: {
                            VStack(alignment: .leading, spacing: 3) {
                                Label("\(item.kind.rawValue) · @\(item.post.author.handle)", systemImage: item.kind.icon)
                                    .font(.caption.bold())
                                if !ContentLabels.isNsfw(item.post) {
                                    Text(item.text).lineLimit(2).foregroundStyle(.primary)
                                }
                            }.frame(maxWidth: .infinity, alignment: .leading).padding(.vertical, 4)
                        }
                    }
                }
            }
            ScrollView(.horizontal) {
                HStack {
                    ForEach(ThreadContributionKind.allCases, id: \.self) { kind in
                        let total = highlights.count { $0.categories.contains(kind) }
                        if total > 0 {
                            Button("\(total) \(total == 1 ? kind.rawValue : kind.title)", systemImage: kind.icon) {
                                selectedKind = kind
                                showingCollection = true
                            }
                        }
                    }
                    Button(highlights.isEmpty ? "Add a resource or solution" : "All highlights", systemImage: "books.vertical") {
                        selectedKind = nil
                        showingCollection = true
                    }
                }.buttonStyle(.bordered).buttonBorderShape(.capsule).font(.subheadline)
            }.scrollIndicators(.hidden)
            .accessibilityIdentifier("forum-living-thread")
        }
        .padding(.horizontal, 6).padding(.vertical, 10)
        .id("forum-heading")
    }

    private func load(useCache: Bool = false, poll: Bool = false) async {
        let token = UUID(), preference = settings.nsfw, ticket = watch.ticket(uri)
        if !poll { request = token; error = nil }
        let expected = request
        func current() -> Bool {
            request == expected && !Task.isCancelled && session.forum === watch &&
                preference == settings.nsfw && watch.current(ticket)
        }
        if useCache, current(), let prefs = watch.preferences,
           let conversation = watch.conversation(ticket, mode: preference.rawValue),
           let root = conversation.tree.post {
            let policy = ForumVisibility(prefs)
            guard policy.allows(root, settings: settings) else {
                topic = nil
                error = "Topic unavailable."
                return
            }
            let summary = policy.summary(session.liveReplies.merging(into: conversation.tree, serverSnapshot: false), root: uri, hidden: conversation.hidden, settings: settings)
            display(root, summary: summary, policy: policy, preference: preference, ticket: ticket)
            return
        }
        if useCache, current(), topic == nil, let prefs = watch.preferences,
           let selected = watch.selected(uri, mode: preference.rawValue) {
            let policy = ForumVisibility(prefs)
            if policy.allows(selected, settings: settings) {
                visibility = policy
                mode = preference
                previewing = true
                topic = ForumTranscript(posts: [selected])
            }
        }
        do {
            let fetched = try await session.forumRead(for: watch) { [uri] t in
                try await BskyAPI.thread(t, uri: uri, depth: 100, parentHeight: 0)
            }
            if poll, let topic, let replies = fetched.replies {
                let ids = LiveReplies.ids(fetched)
                if replies.isEmpty || ids.isSubset(of: Set(topic.positions.keys)) {
                    if current() { newPosts = [] }
                    return
                }
            }
            guard current() else { return }
            async let gate = hiddenReplies(in: fetched)
            let prefs = try await session.forumPreferences(for: watch)
            guard current() else { return }
            let policy = ForumVisibility(prefs)
            let tree = session.liveReplies.merging(into: fetched, serverSnapshot: !poll)
            guard let root = tree.post, root.uri == uri, policy.allows(root, settings: settings) else {
                guard !poll else { return }
                watch.remember(nil, for: ticket, mode: preference.rawValue, tree: tree, hidden: [])
                topic = nil
                error = "Topic unavailable."
                return
            }
            let hidden = try await gate
            guard current() else { return }
            let summary = policy.summary(tree, root: uri, hidden: Set(hidden), settings: settings)
            if poll {
                let ids = summary.newestFirst.reversed().compactMap { $0.post?.uri }
                newPosts = ids.filter { topic?.positions[$0] == nil }
                return
            }
            InteractionStore.shared.reconcile(with: [root])
            InteractionStore.shared.reconcileReplies(in: tree)
            watch.receive(summary.activity, for: ticket)
            watch.remember(SavedThread(root: root, summary: summary), for: ticket,
                           mode: preference.rawValue, tree: tree, hidden: Set(hidden))
            display(root, summary: summary, policy: policy, preference: preference, ticket: ticket)
        } catch {
            if !poll, current() { self.error = friendlyError(error) }
        }
    }

    private func hiddenReplies(in tree: ThreadView) async throws -> [String] {
        guard let post = tree.post, post.uri == uri, tree.replies?.isEmpty == false else { return [] }
        return try await session.forumRead(for: watch) { [uri] t in
            await BskyAPI.threadgateRecord(t, did: post.author.did, postUri: uri).hiddenReplies
        }
    }

    private func display(_ root: PostView, summary: ForumSummary<ThreadView>,
                         policy: ForumVisibility, preference: NsfwPreference, ticket: ForumWatch.Ticket) {
        newPosts = []
        let wasPreview = previewing
        previewing = false
        let next = ForumTranscript(root: root, summary: summary)
        visibility = policy
        mode = preference
        if wasPreview || topic != next {
            contributions = ThreadContribution.collect(root: root.uri, posts: next.posts)
            topic = next
        }
        if let snapshot = watch.snapshot(ticket), snapshot.activity == summary.activity {
            watch.markSeen([snapshot])
        }
    }
}

private struct ForumMessage: View {
    let post: PostView
    let root: PostView
    let topic: ForumTranscript
    let parent: PostView?
    let rail: CGFloat
    let jump: (String) -> Void
    let show: (PostMedia, Int) -> Void
    @Environment(Router.self) private var router

    @State private var bodyHeight: CGFloat = 0

    private var repliesClosed: Bool { post.viewer?.replyDisabled == true }
    private var starter: Bool { post.author.did == root.author.did }
    @Environment(AppSettings.self) private var settings
    private var videoJump: ((Double) -> Void)? {
        guard post.uri != root.uri, !settings.textOnly,
              !(settings.nsfw == .blurred && ContentLabels.isNsfw(root)),
              PostMedia.source(root.embed)?.playlistURL != nil else { return nil }
        return { seconds in
            ActiveVideo.shared.jump(to: seconds, uri: root.uri, onNextLoad: true)
            router.open(root)
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Button {
                    router.open(post)
                } label: {
                    Text("#\((topic.positions[post.uri] ?? 0) + 1)").fontWeight(.bold)
                        .frame(minWidth: 34, minHeight: 36)
                }
                .accessibilityHint("Open original post and thread controls")
                .accessibilityIdentifier("forum-open-post")
                if let date = parseISODate(post.record?.createdAt ?? post.indexedAt ?? "") {
                    Text(date, format: .dateTime.month(.abbreviated).day().year().hour().minute())
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
                EditedIndicator(post: post)
                if post.uri != root.uri && root.viewer?.replyDisabled != true {
                    Menu {
                        ForEach(ThreadContributionKind.allCases, id: \.self) { kind in
                            Button(kind.rawValue, systemImage: kind.icon) {
                                if let text = ThreadContribution.reference(post, kind: kind) {
                                    router.compose(replyingTo: root, text: text, forum: true)
                                }
                            }
                        }
                    } label: {
                        Image(systemName: "text.badge.plus").frame(width: 36, height: 36)
                    }.accessibilityLabel("Add to thread highlights")
                }
                WatchButton(post: post)
            }
            .font(.caption.monospacedDigit())
            .padding(.horizontal, 8)
            if rail > 0 {
                HStack(alignment: .top, spacing: 0) {
                    author.frame(width: rail)
                        .visualEffect { [bodyHeight] content, proxy in
                            content.offset(y: ForumAuthorLayout.offset(
                                top: proxy.frame(in: .named("forum-viewport")).minY,
                                body: bodyHeight, author: proxy.size.height))
                        }
                    contents
                }
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { bodyHeight = $0 }
            } else {
                author
                contents
            }
            PostActionCluster(post: post, onReply: { router.compose(replyingTo: post, forum: true) },
                              compact: true, comment: true, replyDisabled: repliesClosed)
                .padding(.leading, 6)
                .padding(.bottom, 4)
        }
        .background(Color(uiColor: .secondarySystemGroupedBackground))
        .clipShape(RoundedRectangle(cornerRadius: 9))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("forum-message")
    }

    private var author: some View {
        let count = topic.contributions[post.author.did] ?? 1
        let layout = rail > 0 ? AnyLayout(VStackLayout(spacing: 6)) : AnyLayout(HStackLayout(spacing: 10))
        return Button {
            router.push(.profile(actor: post.author.did))
        } label: {
            layout {
                AvatarView(url: post.author.avatar, size: rail > 0 ? 48 : 36)
                VStack(alignment: rail > 0 ? .center : .leading, spacing: 3) {
                    Text(verbatim: post.author.name).font(.caption.bold()).lineLimit(2)
                        .foregroundStyle(.primary)
                    if post.author.name != "@" + post.author.handle {
                        Text(verbatim: "@" + post.author.handle)
                            .font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                    }
                    if starter {
                        Text("Topic starter").font(.caption2.bold()).foregroundStyle(.secondary)
                    }
                    Text(count == 1 ? "1 post here" : "\(count) posts here")
                        .font(.caption2).foregroundStyle(.secondary)
                        .accessibilityLabel("\(count) posts in this topic")
                }
            }
            .multilineTextAlignment(rail > 0 ? .center : .leading)
            .padding(.horizontal, 6).padding(.vertical, 12)
            .frame(maxWidth: .infinity, alignment: rail > 0 ? .center : .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityHint("Open profile")
    }

    private var contents: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let parent {
                Button {
                    jump(parent.uri)
                } label: {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("\(parent.author.name) wrote").fontWeight(.semibold).lineLimit(1)
                        Text(verbatim: parent.forumSubject).lineLimit(3).foregroundStyle(.secondary)
                    }
                    .font(.footnote)
                    .multilineTextAlignment(.leading)
                    .padding(.leading, 8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .buttonStyle(.plain)
                .accessibilityHint("Jump to the quoted reply")
                .accessibilityIdentifier("forum-quote")
            }
            PostContents(post: post, inForum: true, jump: videoJump, openLightbox: show)
            MediaCreditPill(post: post, compact: post.uri != root.uri)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
