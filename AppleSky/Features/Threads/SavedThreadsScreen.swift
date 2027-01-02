import SwiftUI

enum ForumFilter: String, CaseIterable {
    case all = "Discover", watched = "Watching", upvoted = "Upvoted", unread = "Unread", pinned = "Pinned"
}

struct ForumFilterPicker: View {
    @Binding var filter: ForumFilter
    var discover = true

    var body: some View {
        Picker("Show threads", selection: $filter) {
            ForEach(discover ? ForumFilter.allCases : [.all, .unread, .pinned], id: \.self) { option in
                Text(!discover && option == .all ? "All" : option.rawValue).tag(option)
            }
        }
    }
}

/// Home includes public discovery. The standalone route stays watch-only.
struct SavedThreadsScreen: View {
    var embedded = false
    var isActive = true
    var paneFilter: Binding<ForumFilter>? = nil
    @State private var standaloneFilter: ForumFilter = .all
    @Environment(SessionStore.self) private var session

    var body: some View {
        Group {
            if embedded {
                content
            } else {
                content.navigationTitle("Watched Threads").navigationBarTitleDisplayMode(.inline)
            }
        }
        .threadPostSurface()
    }

    @ViewBuilder private var content: some View {
        if session.isLoggedIn, let watch = session.forum {
            ForumPane(watch: watch, isActive: isActive, embedded: embedded, filter: paneFilter ?? $standaloneFilter)
                .id(ObjectIdentifier(watch))
        } else {
            VStack {
                SignInPrompt(feature: embedded ? "Forum" : "Watched Threads")
            }.frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}

/// Split the original post once so the preview never repeats its title.
struct ForumPreview {
    let title: String
    let excerpt: String

    let items: [PostMedia.Item]

    init(_ post: PostView, textOnly: Bool = false) {
        // ForumVisibility has already checked the post. A viewable embed
        // doesn't need to qualify for export or have a video poster.
        items = textOnly ? [] : (PostMedia.from(post)?.items ?? []).filter {
            $0.thumbURL != nil || $0.fullURL != nil || $0.playlistURL != nil
        }
        let text = PostImagePolicy.text(post.text).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else {
            if !items.isEmpty || post.embed?.quotedRecord != nil {
                title = ""
            } else if textOnly, let media = PostMedia.source(post.embed) {
                title = media.textAlternative(sensitive: ContentLabels.isNsfw(post))
            } else {
                title = post.forumSubject
            }
            excerpt = ""
            return
        }
        // Prefer a written heading. A long single paragraph can lead with a sentence.
        let end = text.firstIndex(where: \.isNewline) ?? text.endIndex
        var split = end
        if text[..<end].count > 90 {
            for i in text[..<end].indices where ".?!。！？".contains(text[i]) {
                let after = text.index(after: i)
                if after < end, text[after].isWhitespace, text[..<i].count >= 12 {
                    split = after
                    break
                }
            }
        }
        title = String(text[..<split])
        excerpt = text[split...].trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

extension View {
    /// Resolve a tap on the topic itself exactly once. Menu, vote and reply
    /// buttons are siblings and keep their normal immediate response.
    func forumTopicTaps(open: @escaping () -> Void, upvote: @escaping () -> Void) -> some View {
        contentShape(Rectangle())
            .gesture(TapGesture(count: 2).exclusively(before: TapGesture()).onEnded { result in
                switch result {
                case .first: upvote()
                case .second: open()
                }
            })
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.isButton)
            .accessibilityAction { open() }
            .accessibilityAction(named: "Upvote") { upvote() }
    }
}

struct ForumCount: View {
    let count: Int
    var body: some View {
        Text(count > 0 ? compactCount(count) : "0")
            .font(.footnote.monospacedDigit()).lineLimit(1).minimumScaleFactor(0.75)
    }
}

struct SavedThreadRow<Options: View>: View {
    let thread: SavedThread
    let unread: Bool
    let pinned: Bool
    let watch: ForumWatch
    let ballot: ForumBallot
    let discover: Bool
    let tag: String?
    let browse: (String) -> Void
    let beforeVote: () -> Void
    let openTopic: () -> Void
    let openAuthor: () -> Void
    let reply: () -> Void
    var communityLabel: String? = nil
    var shareRequest: ((GridShareRequest) -> Void)? = nil
    @ViewBuilder let options: () -> Options
    @State private var upvoteRequest = 0
    @State private var revealedCID: String?
    @Environment(SessionStore.self) private var session
    @Environment(AppSettings.self) private var settings
    @Environment(\.colorScheme) private var scheme
    @State private var albumPage: Int?
    private var post: PostView { thread.root }
    private var interactions: InteractionStore { .shared }
    private var liked: Bool { interactions.likeUri(for: post) != nil }

    var body: some View {
        let preview = ForumPreview(post, textOnly: settings.textOnly)
        let hasContext = discover && (tag != nil || communityLabel != nil)
        let blurred = !preview.items.isEmpty && settings.nsfw == .blurred
            && ContentLabels.isNsfw(post) && revealedCID != post.cid
        VStack(alignment: .leading, spacing: 0) {
            authorHeader
                .padding(.leading, 16)
                .padding(.trailing, 56)
                .padding(.vertical, 6)
            if hasContext {
                HStack(spacing: 10) {
                    if let communityLabel {
                        Text(verbatim: communityLabel).lineLimit(1).foregroundStyle(.tint)
                    }
                    if let tag {
                        Button { browse(tag) } label: { Text(verbatim: "#" + tag).lineLimit(1) }
                            .buttonStyle(.borderless)
                    }
                }
                .font(.subheadline.weight(.medium)).padding(.horizontal, 16).frame(minHeight: 44)
            }
            VStack(alignment: .leading, spacing: 14) {
                if !preview.title.isEmpty || pinned || unread {
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        if pinned {
                            Image(systemName: "pin.fill").font(.footnote).foregroundStyle(.tint)
                                .accessibilityLabel("Pinned")
                        }
                        if unread {
                            Circle().fill(.tint).frame(width: 7, height: 7)
                                .alignmentGuide(.firstTextBaseline) { _ in 9 }
                                .accessibilityLabel("Unread")
                        }
                        if !preview.title.isEmpty {
                            Text(verbatim: preview.title).font(.body.weight(unread ? .semibold : .regular))
                                .foregroundStyle(Color.primary.opacity(unread || scheme == .light ? 1 : 0.84))
                                .lineLimit(3).fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .padding(.horizontal, 16)
                }
                if !preview.excerpt.isEmpty {
                    Text(verbatim: preview.excerpt)
                        .font(.subheadline).foregroundStyle(.secondary)
                        .lineLimit(3).fixedSize(horizontal: false, vertical: true)
                        .padding(.horizontal, 16)
                }
                if !preview.items.isEmpty {
                    ForumMedia(items: preview.items, blurred: blurred, page: $albumPage)
                        .id(post.cid)
                } else if !settings.textOnly {
                    linkPreview
                }
                if let quoted = post.embed?.quotedRecord {
                    QuotedPostCard(record: quoted)
                        .padding(.horizontal, 16)
                }
            }
            .padding(.bottom, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .multilineTextAlignment(.leading)
            .forumTopicTaps(open: {
                if blurred { revealedCID = post.cid } else { openTopic() }
            }, upvote: upvote)
            .accessibilityIdentifier("forum-thread")
            if !blurred && !preview.items.isEmpty {
                MediaCreditPill(post: post, slot: albumPage ?? 0, compact: true)
                    .padding(.horizontal, 16)
            }
            HStack(spacing: 0) {
                Spacer(minLength: 0)
                if discover {
                    ForumVotes(post: post, watch: watch, ballot: ballot, beforeVote: beforeVote,
                               upvoteRequest: upvoteRequest)
                } else {
                    Button {
                        Task { await interactions.toggleLike(post: post, session: session) }
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: liked ? "heart.fill" : "heart")
                            ForumCount(count: interactions.likeCount(for: post))
                        }
                        .foregroundStyle(liked ? Color.pink : Color.secondary)
                        .padding(.horizontal, 6).frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
                    }
                    .accessibilityLabel(liked ? "Unlike" : "Like")
                }
                Button(action: reply) {
                    HStack(spacing: 4) {
                        Image(systemName: "arrowshape.turn.up.left")
                        ForumCount(count: thread.replyCount)
                    }
                    .padding(.horizontal, 6).frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
                }
                .foregroundStyle(Color.accentColor)
                .disabled(post.viewer?.replyDisabled == true)
                .accessibilityLabel("Reply")
                .accessibilityValue("\(thread.replyCount) replies")
                .accessibilityHint("Reply to the original post")
                .accessibilityIdentifier("forum-reply")
                SaveToBoardButton(post: post)
                PostShareButton(post: post, onRequest: shareRequest) {
                    InlineActionLabel(system: "SharePlane", count: nil)
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .foregroundStyle(.secondary)
                options()
            }
            .font(.system(size: 17))
            .buttonStyle(.plain)
            .padding(.leading, 16).padding(.trailing, 9).padding(.bottom, 10)
            Rectangle().fill(Color(white: scheme == .dark ? 0.105 : 0.94)).frame(height: 8)
        }
        .overlay(alignment: .topTrailing) {
            WatchButton(post: post)
                .padding(.trailing, 6).padding(.top, 6)
        }
        .onChange(of: settings.nsfw) { revealedCID = nil }
    }

    private func upvote() {
        guard !liked else { return }
        if discover {
            upvoteRequest += 1
        } else {
            Task {
                guard !liked else { return }
                await interactions.toggleLike(post: post, session: session)
            }
        }
    }

    private var authorHeader: some View {
        let author = post.author
        let handle = "@" + author.handle
        let timestamp = relativeTime(post.record?.createdAt ?? post.indexedAt)
        return HStack(alignment: .top, spacing: 8) {
            Button(action: openAuthor) {
                HStack(spacing: 8) {
                    AvatarView(url: author.avatar, size: 32)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(verbatim: author.name).font(.subheadline.weight(.semibold))
                            .foregroundStyle(.primary)
                        if handle != author.name {
                            Text(verbatim: handle).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityHint("Open profile")
            if !timestamp.isEmpty {
                Text(timestamp)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .fixedSize()
                    .frame(minHeight: 44)
                    .accessibilityLabel("Posted \(timestamp)")
            }
        }
    }

    @ViewBuilder private var linkPreview: some View {
        if let link = PostImagePolicy.link(post), let thumb = link.thumb, let url = URL(string: thumb),
           PostImagePolicy.allows(post), !ContentLabels.isNsfw(post) {
            Color.secondary.opacity(0.07).aspectRatio(1.91, contentMode: .fit)
                .overlay { CachedImage(url: url, targetWidth: 800) }.clipped()
                .clipShape(RoundedRectangle(cornerRadius: 10))
                .padding(.horizontal, 16)
        }
    }
}

private struct ForumMedia: View {
    let items: [PostMedia.Item]
    let blurred: Bool

    @Binding var page: Int?

    var body: some View {
        Group {
            if let first = items.first {
                if items.count == 1 {
                    tile(first)
                } else {
                    album(first: first)
                }
            }
        }
        .blur(radius: blurred ? 26 : 0).clipped()
        .allowsHitTesting(!blurred)
        .accessibilityHidden(blurred)
        .overlay { if blurred { BlurRevealLabel(prominent: true) } }
    }

    private func album(first: PostMedia.Item) -> some View {
        let index = ArtFeedLayout.page(page ?? 0, count: items.count)
        // Reserve the same space for every slide so the list never jumps as
        // a portrait gives way to a landscape. Fit the whole photo inside it.
        return Color.clear
            .aspectRatio(ForumAlbumLayout.aspect(first: first.aspect), contentMode: .fit)
            .overlay {
                GeometryReader { proxy in
                    let width = ForumAlbumLayout.slideWidth(proxy.size.width)
                    ScrollView(.horizontal) {
                        LazyHStack(spacing: 6) {
                            ForEach(items.enumerated(), id: \.offset) { position, item in
                                CachedImage(url: item.thumbURL ?? item.fullURL, targetWidth: width, contentMode: .fit)
                                    .frame(width: width, height: proxy.size.height)
                                    .background(.secondary.opacity(0.08))
                                    .clipShape(RoundedRectangle(cornerRadius: 10))
                                    .feedPinch(item, blurred: blurred, fit: true)
                                    .id(position)
                            }
                        }
                        .scrollTargetLayout()
                        .background(CarouselEdgeHandoff(index: index, count: items.count))
                    }
                    .scrollTargetBehavior(.viewAligned(limitBehavior: .alwaysByOne, anchor: .center))
                    .scrollPosition(id: $page, anchor: .center)
                    .scrollIndicators(.hidden)
                }
            }
            .overlay(alignment: .bottom) {
                HStack(spacing: 5) {
                    ForEach(ArtFeedLayout.dots(page: index, count: items.count), id: \.self) { dot in
                        Circle().fill(.white.opacity(dot == index ? 1 : 0.4))
                            .frame(width: 6, height: 6)
                    }
                    Text("\(index + 1)/\(items.count)")
                        .font(.caption2.weight(.semibold).monospacedDigit())
                        .foregroundStyle(.white).padding(.leading, 3)
                }
                .padding(.horizontal, 10).padding(.vertical, 5)
                .background(.black.opacity(0.62), in: Capsule())
                .padding(.bottom, 10).allowsHitTesting(false)
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(Text(verbatim: PostCardView.imageLabel(items[index].alt, index: index, of: items.count)))
            .accessibilityAdjustableAction { direction in
                switch direction {
                case .increment: page = min(index + 1, items.count - 1)
                case .decrement: page = max(0, index - 1)
                @unknown default: break
                }
            }
    }

    private func tile(_ item: PostMedia.Item) -> some View {
        Color.secondary.opacity(0.07)
            .aspectRatio(CGFloat(min(max(item.aspect, 0.5), 2.5)), contentMode: .fit)
            .overlay {
                GeometryReader { proxy in
                    Group {
                        if item.isVideo {
                            FeedVideoView(item: item, width: proxy.size.width, blurred: blurred)
                        } else {
                            PostThumbnail(item: item, width: proxy.size.width, blurred: blurred, mode: .fit)
                        }
                    }
                    .frame(width: proxy.size.width, height: proxy.size.height)
                    .feedPinch(item, blurred: blurred, fit: true)
                }
            }
            .clipped()
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(Text(verbatim: item.alt.flatMap { $0.isEmpty ? nil : $0 } ?? (item.isVideo ? "Video" : "Image")))
    }
}

/// Private, account-local membership. Saving to a board is deliberately independent.
struct WatchButton: View {
    nonisolated static func symbol(watched: Bool) -> String {
        watched ? "bell.fill" : "bell"
    }

    let post: PostView
    var overMedia = false
    var timeline = false
    var floating = false
    var beforeLogin: () -> Void = {}
    @Environment(SessionStore.self) private var session
    @Environment(Router.self) private var router

    var body: some View {
        let root = post.forumRoot
        let watched = session.forum?.contains(root) == true
        Button {
            guard session.isLoggedIn, let watch = session.forum else {
                beforeLogin(); router.showingLogin = true; return
            }
            watch.setWatched(!watch.contains(root), for: watch.ticket(root),
                             baseline: ForumActivity(reply: root, at: Date()))
        } label: {
            Image(systemName: Self.symbol(watched: watched))
                .font(.system(size: 17, weight: .medium))
                .overlay(alignment: .topTrailing) {
                    if !watched {
                        Image(systemName: "plus")
                            .font(.system(size: 8, weight: .bold))
                            .offset(x: 5, y: -2)
                            .accessibilityHidden(true)
                            .allowsHitTesting(false)
                    }
                }
                // Center the combined bell and plus within the glass circle.
                .offset(x: floating && !watched ? -2.5 : 0, y: floating && !watched ? 1 : 0)
                .foregroundStyle(overMedia ? Color.white : (watched ? Color.accentColor : (floating ? .primary : .secondary)))
                .frame(width: timeline ? 36 : 44, height: timeline ? 30 : 44)
                .contentShape(Rectangle())
                .padding(.vertical, timeline ? -3 : 0)
        }
        .buttonStyle(.plain)
        .help(watched ? "Unwatch thread" : "Watch thread in Forum")
        .accessibilityLabel(watched ? "Unwatch thread" : "Watch thread")
        .accessibilityHint(watched ? "Stop tracking replies without changing board saves" : "Follow replies in Forum")
    }
}

enum ForumPaging {
    static func nearEnd(top: CGFloat, bottom: CGFloat, height: CGFloat) -> Bool {
        top > 0 && height > 0 && height - bottom <= max(420, (bottom - top) * 1.5)
    }
}

private struct ForumTopic: Identifiable, Equatable {
    let thread: SavedThread
    let snapshot: ForumWatch.Snapshot
    var id: String { thread.id }
    var rank: ForumRank {
        let stamp = thread.lastActivity.timeIntervalSince1970
        return ForumRank(id: id, reply: thread.latestReply == nil ? nil : stamp, created: stamp, count: thread.replyCount)
    }
}

private struct ForumPane: View {
    let watch: ForumWatch
    let isActive: Bool
    let embedded: Bool
    @Environment(SessionStore.self) private var session
    @Environment(Router.self) private var router
    @Environment(AppSettings.self) private var settings
    @Environment(\.scenePhase) private var phase
    @State private var topics: [String: ForumTopic] = [:]
    var preload = MediaPreloader()
    @State private var listWidth: CGFloat = 0
    @State private var unavailable = Set<String>()
    @State private var loading = false
    @State private var failed = false
    @State private var generation = UUID()
    @Binding var filter: ForumFilter
    @State private var most = false
    @State private var discovery = ForumDiscovery()
    @State private var ballot = ForumBallot()
    @State private var community: String?
    private var sort: ForumOrder { router.forumOrder }
    @State private var submitted = ""
    @State private var communitiesOpen = false
    @State private var communityAction: CommunityAction?
    @State private var explain = false
    // Keep the tapped row under the user's finger so a vote can be undone.
    @State private var heldOrder: [String] = []
    private struct Request: Equatable {
        let scope: ForumScope?
        let mode: NsfwPreference
    }
    @State private var searching = false
    @State private var query = ""
    @State private var visibility = ForumVisibility([])
    @State private var loadedMode: NsfwPreference?
    @FocusState private var typing: Bool

    private var active: Bool { isActive && phase == .active && session.forum === watch && (!embedded || router.tab == .home) }
    private var displayed: [ForumTopic] {
        guard loadedMode == settings.nsfw else { return [] }
        return topics.values.filter { item in
            watch.current(item.snapshot.ticket) && watch.contains(item.id) && allowed(item.thread.root)
                && (item.thread.latestReply.map(allowed) ?? true)
        }
    }
    private var exploring: Bool { embedded && (filter == .all || filter == .upvoted) }
    private var scope: ForumScope {
        if filter == .upvoted { return ForumScope(favoritesOnly: true) }
        return ForumScope(tag: community, search: submitted, joined: community == nil ? watch.interests.joined : [])
    }
    private var remote: [SavedThread] {
        guard exploring, discovery.scope == scope else { return [] }
        return discovery.threads.filter { discovery.policy.allows($0.root, settings: settings) }
    }

    /// Search the visible, in-memory conversation as well as the latest reply.
    /// A new comment should never bury an older solution in watched search.
    private func matches(_ topic: ForumTopic, _ needle: String) -> Bool {
        if topic.thread.matches(needle) { return true }
        guard let tree = watch.conversation(topic.snapshot.ticket, mode: settings.nsfw.rawValue) else { return false }
        var remaining = tree.tree.replies ?? []
        var seen = Set<String>()
        while let node = remaining.popLast() {
            guard let snapshot = node.post, snapshot.forumRoot == topic.id,
                  !tree.hidden.contains(snapshot.uri), seen.insert(snapshot.uri).inserted else { continue }
            let post = InteractionStore.shared.currentVersion(of: snapshot)
            guard allowed(post) else { continue }
            if post.text.localizedCaseInsensitiveContains(needle) ||
                ("@" + post.author.handle).localizedCaseInsensitiveContains(needle) ||
                PostLinks.urls(in: post).contains(where: { $0.absoluteString.localizedCaseInsensitiveContains(needle) }) { return true }
            remaining.append(contentsOf: node.replies ?? [])
        }
        return false
    }

    private var filtered: [SavedThread] {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if !embedded {
            return displayed.filter { topic in
                if filter == .unread && !watch.isUnread(topic.id) { return false }
                if filter == .pinned && !watch.isPinned(topic.id) { return false }
                return self.matches(topic, needle)
            }.sorted { most ? ForumRank.most($0.rank, $1.rank) : ForumRank.latest($0.rank, $1.rank) }.map(\.thread)
        }
        let joined = Set(watch.interests.joined)
        var threads: [String: SavedThread] = [:]
        let matches = remote
        let remoteIDs = community != nil || !submitted.isEmpty ? Set(matches.lazy.map(\.id)) : []
        let interests = watch.interests
        for item in displayed {
            if filter == .unread && !watch.isUnread(item.id) { continue }
            if filter == .pinned && !watch.isPinned(item.id) { continue }
            if filter == .upvoted && (interests.votes[item.id] != 1 || InteractionStore.shared.likeUri(for: item.thread.root) == nil) { continue }
            if let community, filter == .all, !item.thread.tags.contains(community), !remoteIDs.contains(item.id) { continue }
            if self.matches(item, needle) || (!submitted.isEmpty && submitted == needle && remoteIDs.contains(item.id)) {
                threads[item.id] = item.thread
            }
        }
        for thread in matches where threads[thread.id] == nil {
            let post = thread.root
            if filter == .upvoted && (interests.votes[post.uri] != 1 || InteractionStore.shared.likeUri(for: post) == nil) { continue }
            if watch.contains(post.uri) && unavailable.contains(post.uri) { continue }
            if thread.matches(needle) || (!submitted.isEmpty && submitted == needle && filter != .upvoted) {
                threads[thread.id] = thread
            }
        }
        if !heldOrder.isEmpty && Set(heldOrder) == Set(threads.keys) {
            return heldOrder.compactMap { threads[$0] }
        }
        let candidates = threads.values.map { thread in
            let post = thread.root
            return ForumCandidate(id: thread.id,
                created: thread.created,
                activity: thread.lastActivity, likes: InteractionStore.shared.likeCount(for: post),
                replies: thread.replyCount, watched: watch.contains(thread.id),
                joined: !joined.isEmpty && thread.tags.contains(where: joined.contains),
                vote: InteractionStore.shared.likeUri(for: post) == nil && !ballot.mine.contains(thread.id)
                    ? interests.votes[thread.id] ?? 0 : 0,
                downvotes: ballot.count(thread.id))
        }
        let ordered = ForumCandidate.ordered(candidates, by: sort)
        if sort == .mix && !heldOrder.isEmpty {
            let previous = Set(heldOrder)
            return (heldOrder + ordered.filter { !previous.contains($0) }).compactMap { threads[$0] }
        }
        return ordered.compactMap { threads[$0] }
    }

    private func browse(_ tag: String?) {
        filter = .all
        community = tag
        query = ""
        submitted = ""
        searching = false
    }

    private var suggestionTags: [String] {
        var groups: [String: Int] = [:]
        for thread in remote { for tag in thread.tags { groups[tag, default: 0] += 1 } }
        for topic in displayed { for tag in topic.thread.tags { groups[tag, default: 0] += 1 } }
        return groups.keys.sorted { a, b in
            let left = groups[a] ?? 0, right = groups[b] ?? 0
            return left == right ? a < b : left > right
        }
    }

    private var discoveryControls: some View {
        HStack(spacing: 10) {
            if let community, filter == .all {
                Button { communitiesOpen = true } label: {
                    Image(systemName: "person.3.fill").frame(width: 36, height: 40)
                }
                .accessibilityLabel("Browse communities")
                Button { browse(nil) } label: {
                    HStack(spacing: 5) {
                        Text(verbatim: "#" + community).lineLimit(1)
                        Image(systemName: "xmark.circle.fill").font(.caption)
                    }
                }.accessibilityHint("Return to all discussions")
                Spacer(minLength: 0)
                let member = watch.interests.joined.contains(community)
                Button(member ? "Following" : "Follow") { watch.toggleCommunity(community) }
                    .buttonStyle(.bordered).buttonBorderShape(.capsule)
                    .tint(member ? Color.secondary : .accentColor)
            } else {
                ScrollView(.horizontal) {
                    HStack(spacing: 8) {
                        ForEach([ForumFilter.all, .watched, .unread, .pinned, .upvoted], id: \.self) { choice in
                            Button(choice.rawValue) { filter = choice }
                                .buttonStyle(.bordered).buttonBorderShape(.capsule)
                                .tint(filter == choice ? Color.accentColor : Color.secondary)
                            if choice == .all {
                                Button("Communities") { communitiesOpen = true }
                                    .buttonStyle(.bordered).buttonBorderShape(.capsule).tint(Color.secondary)
                            }
                        }
                        ForEach(watch.interests.joined, id: \.self) { tag in
                            Button { browse(tag) } label: {
                                Text(verbatim: "#" + tag).padding(.horizontal, 11).padding(.vertical, 6)
                                    .background(.tint.opacity(0.10), in: Capsule())
                            }
                        }
                    }.frame(minHeight: 40)
                }
                .scrollIndicators(.hidden)
            }
            Button {
                let tag = filter == .all ? community : nil
                router.composeRequest = ComposeRequest(initialText: tag.map { "#\($0) " } ?? "", watchNewTopic: true)
            } label: {
                Image(systemName: "square.and.pencil").font(.body).frame(width: 36, height: 40)
            }
            .accessibilityLabel("Start a discussion")
            .accessibilityHint("Compose a public Bluesky post and watch its replies.")
        }
        .font(.subheadline.weight(.medium))
        .padding(.horizontal, 12)
    }

    private var header: some View {
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                Button {
                    searching.toggle(); typing = searching
                    if !searching { query = ""; submitted = "" }
                } label: {
                    Image(systemName: searching ? "xmark" : "magnifyingglass").frame(width: 44, height: 44)
                }.accessibilityLabel(searching ? "Close search" : "Search threads")
                if loading || (exploring && discovery.busy) { ProgressView().controlSize(.small) }
                Spacer()
                ScrollingMenu {
                    if embedded {
                        Button("How Forum works", systemImage: "info.circle") { explain = true }
                    } else {
                        Button("Latest replies", systemImage: most ? "clock" : "checkmark") { most = false }
                        Button("Most replies", systemImage: most ? "checkmark" : "trophy") { most = true }
                        Divider()
                    }
                    Button("Mark all read", systemImage: "checkmark.circle") {
                        watch.markSeen(displayed.map(\.snapshot))
                    }.disabled(loading || !displayed.contains { watch.isUnread($0.id) })
                } label: {
                    Image(systemName: "ellipsis").fontWeight(.semibold).frame(width: 44, height: 44)
                }.accessibilityLabel(embedded ? "Forum tools" : "Watch list tools")
            }
            .font(.system(size: 20))
            .overlay {
                if !embedded {
                    Menu {
                        ForumFilterPicker(filter: $filter, discover: false)
                    } label: {
                        HStack(spacing: 5) {
                            Text(filter == .all ? "All" : filter.rawValue).font(.headline).lineLimit(1).minimumScaleFactor(0.75)
                            Image(systemName: "chevron.down").font(.caption.bold()).foregroundStyle(.secondary)
                        }
                        .foregroundStyle(.primary).frame(minHeight: 44).contentShape(Rectangle())
                    }
                    .padding(.horizontal, 88)
                }
            }
            .padding(.horizontal, 8)
            .homeSideControls(enabled: embedded)
            if embedded { discoveryControls }
            if searching {
                TextField(embedded && filter == .all ? "Search discussions on Bluesky" : "Search posts or authors", text: $query)
                    .textFieldStyle(.roundedBorder).submitLabel(.search)
                    .onSubmit {
                        if embedded && filter == .all { submitted = query.trimmingCharacters(in: .whitespacesAndNewlines) }
                    }
                    .onChange(of: query) { _, text in if text.isEmpty { submitted = "" } }
                    .focused($typing).autocorrectionDisabled().textInputAutocapitalization(.never)
                    .padding(.horizontal, 16).padding(.bottom, 10)
            }
            Divider()
        }.threadPostSurface()
    }

    var body: some View {
        let rows = filtered
        let voteRoots = embedded && active ? rows.map(\.id) : []
        VStack(spacing: 0) {
            header
            List {
                if watch.storageError {
                    Text("Forum couldn’t read or save your watches, communities or votes.")
                } else if failed {
                    Button("Couldn’t refresh watched threads. Retry") { Task { await reload() } }
                }
                if embedded && (ballot.accountError || ballot.indexError) {
                    Button(ballot.accountError ? "Couldn’t sync your votes. Retry" : "Downvote counts may be out of date. Retry") {
                        Task { await ballot.refresh(voteRoots, watch: watch, session: session, force: true) }
                    }
                }
                if exploring {
                    if discovery.failed && !discovery.busy {
                        Button("Some discussions couldn’t load. Retry") { Task { await fetch(refresh: true) } }
                    } else if rows.isEmpty && !discovery.busy && !loading {
                        if filter == .upvoted && watch.interests.favorites.isEmpty {
                            ContentUnavailableView("No upvotes yet", systemImage: "arrow.up.circle",
                                description: Text("Threads you upvote in Forum on this device will appear here."))
                        } else {
                            ContentUnavailableView("No matching discussions", systemImage: "bubble.left.and.bubble.right",
                                description: Text("Try another search or start a discussion with the compose button."))
                        }
                    }
                } else if watch.isEmpty && !watch.storageError && !loading && !failed {
                    ContentUnavailableView("No watched threads", systemImage: WatchButton.symbol(watched: false),
                        description: Text("Tap the bell on a post to watch its thread. New replies move conversations to the top."))
                } else if rows.isEmpty && !loading && !failed && (unavailable.isEmpty || filter != .all || !query.isEmpty) && !watch.storageError {
                    Text(filter == .unread && query.isEmpty ? "You’re caught up" : "No matching threads").foregroundStyle(.secondary)
                }
                ForEach(rows.enumerated(), id: \.element.id) { index, topic in
                    row(topic, order: rows)
                        .onChange(of: preload.trigger(index: index, count: rows.count, width: listWidth,
                                                     layout: .forum, enabled: active && !communitiesOpen), initial: true) { _, trigger in
                            preload.update(trigger) { rows[$0].root }
                        }
                        .listRowInsets(EdgeInsets())
                        .listRowSeparator(.hidden)
                        .postListRow(endsGroup: false)
                }
                if exploring && discovery.hasMore {
                    Button("Load more discussions") { Task { await fetch(more: true) } }
                        .disabled(discovery.busy).frame(maxWidth: .infinity, minHeight: 44)
                }
                if (filter == .watched || (filter == .all && community == nil)) && query.isEmpty {
                    ForEach(unavailable.sorted().filter { watch.contains($0) }, id: \.self) { root in
                        HStack {
                            Text("Thread unavailable").foregroundStyle(.secondary)
                            Spacer()
                            Button("Unwatch") { watch.setWatched(false, for: watch.ticket(root)) }.buttonStyle(.borderless)
                        }.postListRow(endsGroup: false)
                    }
                }
            }
            .listStyle(.plain).forumListSurface().scrollDismissesKeyboard(.interactively)
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { listWidth = $0 }
            .onScrollGeometryChange(for: Bool.self) { geometry in
                ForumPaging.nearEnd(top: geometry.visibleRect.minY, bottom: geometry.visibleRect.maxY,
                                    height: geometry.contentSize.height)
            } action: { _, nearEnd in
                // Only crossing the threshold requests a page. A sparse or
                // duplicate response cannot start a loop. Keep the manual button.
                guard nearEnd, exploring, active, !communitiesOpen, discovery.hasMore,
                      !discovery.busy, !discovery.failed, query.isEmpty || query == submitted else { return }
                Task { await fetch(more: true) }
            }
            .onDisappear { preload.stop() }
            .id("\(filter.rawValue)-\(community ?? "")-\(sort.rawValue)-\(submitted)")
            .refreshable {
                async let publicTopics: Void = fetch(refresh: true)
                await reload()
                await publicTopics
                if embedded && active {
                    await ballot.refresh(filtered.map(\.id), watch: watch, session: session, force: true)
                }
            }
        }
        .environment(\.feedPlaybackActive, active && !communitiesOpen)
        .task(id: Set(voteRoots)) {
            guard !voteRoots.isEmpty else { return }
            do { try await Task.sleep(for: .milliseconds(140)) } catch { return }
            await ballot.refresh(voteRoots, watch: watch, session: session)
        }
        .onChange(of: router.showCommunities && embedded && isActive, initial: true) {
            if router.showCommunities && embedded && isActive {
                communitiesOpen = true
                router.showCommunities = false
            }
        }
        .sheet(isPresented: $communitiesOpen, onDismiss: {
            defer { communityAction = nil }
            guard session.forum === watch, let action = communityAction else { return }
            switch action {
            case .topic(let uri): router.push(.forumTopic(uri: uri))
            case .profile(let did): router.push(.profile(actor: did))
            case .share(let request): router.gridShareRequest = request
            case .reply(let post): router.compose(replyingTo: post, forum: true)
            case .compose(let group, let text):
                router.composeRequest = ComposeRequest(initialText: text, watchNewTopic: true, community: group)
            }
        }) {
            ForumCommunities(watch: watch, suggestions: suggestionTags, select: { browse($0) }) { action in
                communityAction = action
                communitiesOpen = false
            }
        }
        .alert("How Forum works", isPresented: $explain) { Button("OK") {} } message: {
            Text("Mixed rotates watched threads, popular posts, joined hashtags, recent activity and older ideas. Revisit shows the oldest results first. Score is Bluesky likes minus public Coves downvotes. A lock marks an old private downvote. Open a discussion’s category buttons to find past solutions and projects, or watch the discussion to follow new replies.")
        }
        .onChange(of: filter) { _, value in
            heldOrder = []
            if value != .all { community = nil; submitted = ""; query = "" }
        }
        .onChange(of: sort) { heldOrder = [] }
        .onChange(of: query) { heldOrder = [] }
        .onChange(of: scope) { heldOrder = [] }
        .task(id: Request(scope: active && exploring ? scope : nil, mode: settings.nsfw)) {
            guard active && exploring else { discovery.invalidate(); return }
            await fetch()
        }
        .task(id: "\(active)-\(watch.revision)-\(settings.nsfw.rawValue)") {
            guard active else { generation = UUID(); loading = false; typing = false; return }
            await reload(useCache: true)
        }
    }

    private func row(_ thread: SavedThread, order: [SavedThread]) -> some View {
        let post = thread.root
        let pinned = watch.isPinned(thread.id)
        let unread = watch.isUnread(thread.id)
        let watching = watch.contains(thread.id)
        let names = thread.tags
        let tag = names.first { watch.interests.joined.contains($0) } ?? names.first
        return SavedThreadRow(thread: thread, unread: unread, pinned: pinned, watch: watch, ballot: ballot,
                              discover: embedded, tag: tag, browse: { browse($0) },
                              beforeVote: { heldOrder = order.map(\.id) },
                              openTopic: {
                                  heldOrder = order.map(\.id)
                                  watch.select(post, mode: settings.nsfw.rawValue)
                                  router.push(.forumTopic(uri: post.uri))
                              },
                              openAuthor: { router.push(.profile(actor: post.author.did)) },
                              reply: { router.compose(replyingTo: post, forum: true) }) {
            ScrollingMenu {
                if embedded {
                    let likes = InteractionStore.shared.likeCount(for: post)
                    let downvotes = ballot.count(post.uri)
                    Text("\(likes) up · \(downvotes) down · \(likes - downvotes) score")
                    Divider()
                }
                if watching {
                    Button(pinned ? "Unpin thread" : "Pin thread", systemImage: pinned ? "pin.slash" : "pin") {
                        watch.setPinned(!pinned, for: thread.id)
                    }
                    if unread, let item = topics[thread.id] {
                        Button("Mark read", systemImage: "checkmark") { watch.markSeen([item.snapshot]) }
                    }
                } else {
                    Button("Pin and watch", systemImage: "pin") {
                        follow(thread)
                        watch.setPinned(true, for: thread.id)
                    }
                }
                if embedded && !names.isEmpty {
                    ActionSubmenu("Communities", systemImage: "person.3") {
                        ForEach(names, id: \.self) { tag in
                            Button("#" + tag) { browse(tag) }
                        }
                    }
                }
                Divider()
                PostContextMenu(post: post)
            } label: {
                Image(systemName: "ellipsis").font(.body.weight(.semibold)).foregroundStyle(.secondary)
                    .rotationEffect(.degrees(90))
                    .frame(width: 44, height: 44).contentShape(Rectangle())
            }
            .accessibilityLabel("Thread options")
        }
    }

    private func follow(_ thread: SavedThread) {
        watch.setWatched(true, for: watch.ticket(thread.id), baseline: ForumActivity(reply: thread.id, at: Date()))
    }

    private func fetch(refresh: Bool = false, more: Bool = false) async {
        guard active && exploring else { return }
        if refresh { heldOrder = [] }
        if more && sort == .mix { heldOrder = filtered.map(\.id) }
        await discovery.load(scope, session: session, watch: watch, settings: settings, more: more, refresh: refresh)
    }

    private func allowed(_ post: PostView) -> Bool {
        visibility.allows(post, settings: settings)
    }

    private func reload(useCache: Bool = false) async {
        guard active else { return }
        let request = UUID(), mode = settings.nsfw, revision = watch.revision
        generation = request
        let tickets = watch.roots.sorted().map { watch.ticket($0) }
        func valid() -> Bool {
            !Task.isCancelled && generation == request && active && watch.revision == revision && mode == settings.nsfw
        }
        // Returning from a thread or another Home pane should not restart
        // requests for every conversation. Settings and new replies invalidate
        // their own entries. An explicit pull always checks the server.
        let fresh = useCache && tickets.allSatisfy { watch.cached($0, mode: mode.rawValue) != nil }
        loading = (!fresh && !tickets.isEmpty) || watch.needsSavedImport
        failed = false
        defer { if generation == request { loading = false } }
        if watch.needsSavedImport, let owner = session.activeDid {
            do {
                // Use this account's successful read, never the shared board cache or a guest result.
                let boards = try await session.forumRead(for: watch) { transport in
                    try await ArtboardAPI.listMine(transport, did: owner)
                }
                guard valid(), session.activeDid == owner else { return }
                let candidates = ForumLegacy.candidates(boards.filter { $0.did == owner }.map(\.items))
                let uris = candidates.filter { uri in
                    guard let at = ATUri(uri) else { return false }
                    return at.collection == "app.bsky.feed.post" && at.uri == uri && !at.rkey.isEmpty
                }
                let posts = try await session.forumRead(for: watch) { transport in
                    try await BskyAPI.posts(transport, uris: uris)
                }
                guard valid(), session.activeDid == owner else { return }
                let requested = Set(uris)
                let roots = posts.compactMap { post -> String? in
                    guard requested.contains(post.uri), let at = ATUri(post.forumRoot),
                          at.collection == "app.bsky.feed.post", at.uri == post.forumRoot,
                          !at.did.isEmpty, !at.rkey.isEmpty else { return nil }
                    return post.forumRoot
                }
                watch.importSavedThreads(roots, expectedRevision: revision)
                // A new revision restarts this task against the merged set.
                if !valid() { return }
            } catch {
                guard valid() else { return }
                failed = true // keep existing watches usable; retry migration on next refresh
            }
        }
        guard !tickets.isEmpty else { topics = [:]; unavailable = []; return }
        let prefs: [JSONValue]
        if fresh, let saved = watch.preferences {
            prefs = saved
        } else {
            do {
                prefs = try await session.forumPreferences(for: watch)
                guard valid() else { return }
            } catch {
                if valid() { failed = true }
                return
            }
        }
        let policy = ForumVisibility(prefs)
        let pending = tickets.filter { !useCache || watch.cached($0, mode: mode.rawValue) == nil }
        // Stage responses as they arrive. Only publish one ordered list, never
        // insert and re-sort a row for each server response.
        var next: [String: ForumTopic] = [:]
        var missing = Set<String>()
        for ticket in tickets {
            guard let cached = watch.cached(ticket, mode: mode.rawValue) else { continue }
            if let thread = cached.thread {
                next[ticket.root] = ForumTopic(thread: thread, snapshot: cached.snapshot)
            } else {
                missing.insert(ticket.root)
            }
        }
        if useCache, topics.isEmpty, !next.isEmpty, !pending.isEmpty {
            visibility = policy
            loadedMode = mode
            topics = next
        }
        // Refill each slot immediately instead of waiting for the slowest
        // member of each four-request batch. Bound retained trees separately.
        typealias Result = (ForumWatch.Ticket, ThreadView?, Set<String>)
        var staged: [(ForumWatch.Update, SavedThread, ThreadView, Set<String>)] = []
        func publishBatch() {
            guard !staged.isEmpty else { return }
            watch.receive(staged.map { $0.0 })
            for (update, thread, tree, hidden) in staged {
                let ticket = update.ticket
                guard let snapshot = watch.snapshot(ticket) else { continue }
                watch.remember(thread, for: ticket, mode: mode.rawValue, tree: tree, hidden: hidden)
                next[ticket.root] = ForumTopic(thread: thread, snapshot: snapshot)
            }
            staged.removeAll(keepingCapacity: true)
        }
        let account = session
        await withTaskGroup(of: Result.self) { group in
            var remaining = pending.makeIterator()
            func enqueue(_ ticket: ForumWatch.Ticket) {
                group.addTask { [session = account, watch] in
                    let root = ticket.root
                    guard !Task.isCancelled else { return (ticket, nil, []) }
                    do {
                        return try await session.forumRead(for: watch) { t in
                            try Task.checkCancellation()
                            let tree = try await BskyAPI.thread(t, uri: root, depth: 100, parentHeight: 0)
                            guard let post = tree.post, post.uri == root,
                                  tree.replies?.isEmpty == false else { return (ticket, tree, []) }
                            try Task.checkCancellation()
                            let gate = await BskyAPI.threadgateRecord(t, did: post.author.did, postUri: root)
                            return (ticket, tree, Set(gate.hiddenReplies))
                        }
                    } catch { return (ticket, nil, []) }
                }
            }
            for _ in 0..<4 {
                if let ticket = remaining.next() { enqueue(ticket) }
            }
            while let (ticket, tree, hidden) = await group.next() {
                guard valid(), watch.current(ticket) else { group.cancelAll(); return }
                if let another = remaining.next() { enqueue(another) }
                let root = ticket.root
                guard let tree else {
                    failed = true
                    if loadedMode == mode, let previous = topics[root], watch.current(previous.snapshot.ticket),
                       policy.allows(previous.thread.root, settings: settings),
                       previous.thread.latestReply.map({ policy.allows($0, settings: settings) }) ?? true {
                        next[root] = previous
                    }
                    continue
                }
                guard let post = tree.post, post.uri == root, policy.allows(post, settings: settings) else {
                    next[root] = nil
                    missing.insert(root)
                    watch.remember(nil, for: ticket, mode: mode.rawValue, tree: tree, hidden: [])
                    continue
                }
                missing.remove(root)
                let summary = policy.summary(tree, root: root, hidden: hidden, settings: settings)
                let ownIDs = Set(summary.newestFirst.prefix(summary.activity.ids.count).compactMap { child -> String? in
                    guard let p = child.post, p.author.did == session.activeDid,
                          summary.activity.ids.contains(p.uri) else { return nil }
                    return p.uri
                })
                Notebook.shared.receivedReply(root: root, date: summary.activity.date, viewer: session.activeDid)
                let update = ForumWatch.Update(ticket: ticket, activity: summary.activity, ownIDs: ownIDs,
                    qualifying: watch.qualifyingReply(summary.newestFirst, root: post, viewer: session.activeDid) { $0.includes($1, root: post) })
                staged.append((update, SavedThread(root: post, summary: summary), tree, hidden))
                if staged.count >= 4 { publishBatch() }
            }
            if valid() { publishBatch() }
        }
        guard valid() else { return }
        if visibility != policy { visibility = policy }
        if loadedMode != mode { loadedMode = mode }
        if topics != next { topics = next }
        if unavailable != missing { unavailable = missing }
    }
}

/// Parse preferences once per refresh, but evaluate expiration at display time.
struct ForumMutedWord: Equatable {
    let value: String
    let excludeFollowing: Bool
    let expires: Date?

    init?(_ rule: JSONValue) {
        guard let word = rule["value"]?.stringValue, !word.isEmpty else { return nil }
        value = word
        excludeFollowing = rule["actorTarget"]?.stringValue == "exclude-following"
        expires = rule["expiresAt"]?.stringValue.flatMap(parseISODate)
    }

    func matches(_ text: String, following: Bool, now: Date) -> Bool {
        if excludeFollowing && following { return false }
        if let expires, expires < now { return false }
        return text.localizedCaseInsensitiveContains(value)
    }
}

/// Both the index and the topic must agree on which replies and authors are visible.
@MainActor
struct ForumVisibility: Equatable {
    private let rules: [ForumMutedWord]
    private let hiddenLabels: Set<String>

    init(_ prefs: [JSONValue]) {
        let words = prefs.first { $0["$type"]?.stringValue == "app.bsky.actor.defs#mutedWordsPref" }?["items"]?.arrayValue
        rules = words?.compactMap(ForumMutedWord.init) ?? []
        hiddenLabels = Set(["!hide", "!takedown"] + prefs.compactMap { p in
            guard p["$type"]?.stringValue == "app.bsky.actor.defs#contentLabelPref",
                  p["visibility"]?.stringValue == "hide" else { return nil }
            return p["label"]?.stringValue
        })
    }

    func allows(_ post: PostView, settings: AppSettings) -> Bool {
        let viewer = post.author.viewer
        guard viewer?.muted != true, viewer?.blockedBy != true, viewer?.blocking == nil,
              post.viewer?.threadMuted != true, !InteractionStore.shared.isHidden(post.uri),
              !settings.hidesAsNsfw(post) else { return false }
        guard post.labels?.contains(where: { hiddenLabels.contains($0.val) }) != true,
              post.author.labels?.contains(where: { hiddenLabels.contains($0.val) }) != true,
              post.record?.labels?.values?.contains(where: { hiddenLabels.contains($0.val) }) != true else { return false }
        guard !rules.isEmpty else { return true }
        let now = Date(), following = viewer?.following != nil, text = post.text
        return !rules.contains { $0.matches(text, following: following, now: now) }
    }

    func summary(_ tree: ThreadView, root: String, hidden: Set<String>,
                 settings: AppSettings) -> ForumSummary<ThreadView> {
        ForumSummary(root: root, replies: tree.replies ?? [], id: { child in
            guard let p = child.post, !hidden.contains(p.uri), p.forumRoot == root,
                  allows(p, settings: settings) else { return "" }
            return p.uri
        }, date: { child in
            parseISODate(child.post?.record?.createdAt ?? child.post?.indexedAt ?? "") ?? .distantPast
        }, children: { $0.replies ?? [] })
    }
}

extension PostView {
    var forumSubject: String {
        let post = self
        let text = PostImagePolicy.text(post.text).trimmingCharacters(in: .whitespacesAndNewlines)
        if let line = text.split(whereSeparator: \.isNewline).first { return String(line) }
        let media = PostMedia.source(post.embed)
        if !ContentLabels.isNsfw(post), let alt = media?.first?.alt, !alt.isEmpty { return alt }
        if media != nil { return "@" + post.author.handle }
        return post.embed?.external?.title ?? "Post"
    }
}
