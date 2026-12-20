import SwiftUI

/// Any paginated post source rendered as the same masonry grid the home feed uses —
/// a feed generator, a list feed, a starter pack's feed. One screen, three entry points.
struct PostFeedScreen: View {
    let title: String
    /// Returns a page of posts for a cursor. Nil cursor means "from the top".
    let page: @Sendable (XRPCTransport, String?) async throws -> BskyAPI.FeedPage

    var header: AnyView? = nil

    @Environment(SessionStore.self) private var session
    @Environment(AppSettings.self) private var settings
    @State private var posts: [FeedViewPost] = []
    @State private var cursor: String?
    @State private var loading = false
    @State private var reachedEnd = false
    @State private var error: String?

    var body: some View {
        Group {
            if let error, posts.isEmpty {
                ErrorRetryView(message: error) { await reload() }
            } else if posts.isEmpty && loading {
                ProgressView()
            } else if posts.isEmpty {
                ContentUnavailableView("Nothing here yet", systemImage: "square.stack.3d.up.slash",
                                       description: Text("No posts to show."))
                    .refreshableIfPossible { await reload() }
            } else {
                MasonryGrid(items: posts,
                            estimatedHeight: { item, w in
                                PostCardView.estimatedHeight(item: item, width: w, cardView: settings.cardView, textOnly: settings.textOnly)
                            },
                            onReachEnd: { Task { await loadMore() } }) { item, width in
                    PostCardView(item: item, width: width)
                }
                .refreshable { await reload() }
            }
        }
        .safeAreaInset(edge: .top, spacing: 0) { header }
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .task { if posts.isEmpty { await reload() } }
    }

    private func reload() async {
        loading = true
        defer { loading = false }
        error = nil
        reachedEnd = false
        do {
            let result = try await session.withAuthRetry { t in try await page(t, nil) }
            posts = result.feed
            cursor = result.cursor
        } catch {
            self.error = friendlyError(error)
        }
    }

    private func loadMore() async {
        guard !loading, !reachedEnd, let cursor else { return }
        loading = true
        defer { loading = false }
        guard let result = try? await session.withAuthRetry({ t in try await page(t, cursor) }) else { return }
        let known = Set(posts.map(\.id))
        posts += result.feed.filter { !known.contains($0.id) }
        self.cursor = result.cursor
        reachedEnd = result.cursor == nil || result.feed.isEmpty
    }
}

private extension View {
    /// `refreshable` on an empty ContentUnavailableView needs something scrollable behind it.
    func refreshableIfPossible(_ action: @escaping @Sendable () async -> Void) -> some View {
        ScrollView { self.frame(maxWidth: .infinity).padding(.top, 60) }
            .refreshable { await action() }
    }
}

// MARK: - A single feed generator

struct FeedTimelineScreen: View {
    let uri: String

    @Environment(SessionStore.self) private var session
    @State private var generator: GeneratorView?
    @State private var likeUri: String?
    @State private var likeCount = 0

    var body: some View {
        PostFeedScreen(title: FeedSource.cleanLabel(generator?.displayName),
                       page: { [uri] t, cursor in try await BskyAPI.feed(t, uri: uri, cursor: cursor) },
                       header: generator.map { AnyView(headerBar($0)) })
            .task { await load() }
    }

    private func headerBar(_ feed: GeneratorView) -> some View {
        HStack(spacing: 10) {
            if let avatar = feed.avatar {
                CachedImage(url: URL(string: avatar), targetWidth: 32)
                    .frame(width: 32, height: 32)
                    .clipShape(RoundedRectangle(cornerRadius: 7))
            }
            VStack(alignment: .leading, spacing: 1) {
                Text(FeedSource.cleanLabel(feed.displayName)).font(.subheadline.bold()).lineLimit(1)
                if let by = feed.creator {
                    Text("by @\(by.handle)").font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                }
            }
            Spacer()
            if session.isLoggedIn {
                Button {
                    Task { await toggleLike(feed) }
                } label: {
                    Label(compactCount(likeCount),
                          systemImage: likeUri != nil ? "heart.fill" : "heart")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(likeUri != nil ? .pink : .secondary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(likeUri != nil ? "Unlike this feed" : "Like this feed")
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(.bar)
    }

    private func load() async {
        generator = try? await session.withAuthRetry { [uri] t in
            try await BskyAPI.feedGenerator(t, uri: uri)
        }
        likeUri = generator?.viewer?.like
        likeCount = generator?.likeCount ?? 0
    }

    private func toggleLike(_ feed: GeneratorView) async {
        guard let did = session.activeDid, let cid = feed.cid else { return }
        let existing = likeUri
        // Optimistic: the feed header shouldn't sit there doing nothing while this round-trips.
        likeUri = existing == nil ? "pending" : nil
        likeCount += existing == nil ? 1 : -1
        do {
            if let existing, existing != "pending" {
                try await session.withAuthRetry { t in try await BskyAPI.deleteRecord(t, atUri: existing) }
            } else {
                let created = try await session.withAuthRetry { [uri] t in
                    try await BskyAPI.like(t, did: did, uri: uri, cid: cid)
                }
                likeUri = created
            }
        } catch {
            likeUri = existing
            likeCount += existing == nil ? -1 : 1
        }
    }
}

// MARK: - Lists

/// One list: its posts if it's a curate list, its members if it's a moderation list.
struct ListScreen: View {
    let uri: String

    @Environment(SessionStore.self) private var session
    @State private var list: ListView?
    @State private var items: [ListItemView] = []
    @State private var cursor: String?
    @State private var loading = false
    @State private var error: String?
    @State private var showingPosts = true

    private var isModList: Bool { list?.isModList == true }

    var body: some View {
        Group {
            if let list {
                if list.isCurateList && showingPosts {
                    PostFeedScreen(title: list.name,
                                   page: { [uri] t, cursor in try await BskyAPI.listFeed(t, uri: uri, cursor: cursor) },
                                   header: AnyView(headerBar(list)))
                } else {
                    membersList(list)
                }
            } else if let error {
                ErrorRetryView(message: error) { await load() }
            } else {
                ProgressView()
            }
        }
        .task { if list == nil { await load() } }
    }

    private func headerBar(_ list: ListView) -> some View {
        HStack(spacing: 10) {
            listAvatar(list, size: 32)
            VStack(alignment: .leading, spacing: 1) {
                Text(list.name).font(.subheadline.bold()).lineLimit(1)
                if let count = list.listItemCount {
                    Text("\(count) \(count == 1 ? "member" : "members")")
                        .font(.caption2).foregroundStyle(.secondary)
                }
            }
            Spacer()
            Button("Members") { showingPosts = false }
                .font(.caption.bold())
            listMenu(list)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(.bar)
    }

    private func membersList(_ list: ListView) -> some View {
        List {
            Section {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 10) {
                        listAvatar(list, size: 48)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(list.name).font(.headline)
                            if let creator = list.creator {
                                Text("by @\(creator.handle)").font(.caption).foregroundStyle(.secondary)
                            }
                            Text(isModList ? "Moderation list" : "User list")
                                .font(.caption2).foregroundStyle(.secondary)
                        }
                    }
                    if let description = list.description, !description.isEmpty {
                        Text(description).font(.subheadline)
                    }
                    if isModList { modListActions(list) }
                    if list.isCurateList {
                        Button("Show posts") { showingPosts = true }
                            .font(.subheadline.bold())
                    }
                }
                .padding(.vertical, 4)
            }
            Section("Members") {
                ForEach(items) { item in
                    NavigationLink(value: Destination.profile(actor: item.subject.did)) {
                        HStack(spacing: 10) {
                            AvatarView(url: item.subject.avatar, size: 36)
                            VStack(alignment: .leading, spacing: 1) {
                                Text(item.subject.name).font(.subheadline).lineLimit(1)
                                Text("@\(item.subject.handle)").font(.caption).foregroundStyle(.secondary).lineLimit(1)
                            }
                        }
                    }
                    .swipeActions {
                        if list.creator?.did == session.activeDid {
                            Button("Remove", role: .destructive) {
                                Task { await remove(item) }
                            }
                        }
                    }
                }
                if cursor != nil {
                    ProgressView().frame(maxWidth: .infinity)
                        .task { await loadMore() }
                }
            }
        }
        .navigationTitle(list.name)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { ToolbarItem(placement: .primaryAction) { listMenu(list) } }
        .refreshable { await load() }
    }

    @ViewBuilder
    private func modListActions(_ list: ListView) -> some View {
        HStack(spacing: 10) {
            Button(list.viewer?.muted == true ? "Unmute list" : "Mute list") {
                Task { await toggleMute(list) }
            }
            .buttonStyle(.bordered)
            Button(list.viewer?.blocked != nil ? "Unblock list" : "Block list", role: .destructive) {
                Task { await toggleBlock(list) }
            }
            .buttonStyle(.bordered)
        }
        .font(.caption)
    }

    @ViewBuilder
    private func listMenu(_ list: ListView) -> some View {
        Menu {
            if list.isModList {
                Button(list.viewer?.muted == true ? "Unmute list" : "Mute list", systemImage: "speaker.slash") {
                    Task { await toggleMute(list) }
                }
                Button(list.viewer?.blocked != nil ? "Unblock list" : "Block list",
                       systemImage: "hand.raised", role: .destructive) {
                    Task { await toggleBlock(list) }
                }
            }
            if let url = bskyAppUrl(forList: list.uri, creatorHandle: list.creator?.handle) {
                ShareLink(item: url) { Label("Share list", image: "SharePlane") }
            }
        } label: {
            Image(systemName: "ellipsis.circle").rotationEffect(.degrees(90))
        }
    }

    private func listAvatar(_ list: ListView, size: CGFloat) -> some View {
        Group {
            if let avatar = list.avatar {
                CachedImage(url: URL(string: avatar), targetWidth: size)
            } else {
                RoundedRectangle(cornerRadius: size / 5).fill(.quaternary)
                    .overlay(Image(systemName: list.isModList ? "shield" : "list.bullet")
                        .foregroundStyle(.secondary))
            }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: size / 5))
    }

    private func load() async {
        loading = true
        defer { loading = false }
        do {
            let r = try await session.withAuthRetry { [uri] t in try await BskyAPI.list(t, uri: uri) }
            list = r.list
            items = r.items
            cursor = r.cursor
            // A moderation list has no feed to show.
            if r.list.isModList { showingPosts = false }
        } catch {
            self.error = friendlyError(error)
        }
    }

    private func loadMore() async {
        guard let cursor else { return }
        guard let r = try? await session.withAuthRetry({ [uri] t in
            try await BskyAPI.list(t, uri: uri, cursor: cursor)
        }) else { self.cursor = nil; return }
        let known = Set(items.map(\.id))
        items += r.items.filter { !known.contains($0.id) }
        self.cursor = r.cursor
    }

    private func remove(_ item: ListItemView) async {
        try? await session.withAuthRetry { t in try await BskyAPI.deleteRecord(t, atUri: item.uri) }
        items.removeAll { $0.id == item.id }
    }

    private func toggleMute(_ list: ListView) async {
        let muted = list.viewer?.muted == true
        try? await session.withAuthRetry { [uri] t in
            muted ? try await BskyAPI.unmuteList(t, uri: uri) : try await BskyAPI.muteList(t, uri: uri)
        }
        session.friendActivity.clear()
        await load()
    }

    private func toggleBlock(_ list: ListView) async {
        guard let did = session.activeDid else { return }
        if let existing = list.viewer?.blocked {
            try? await session.withAuthRetry { t in try await BskyAPI.deleteRecord(t, atUri: existing) }
        } else {
            _ = try? await session.withAuthRetry { [uri] t in
                try await BskyAPI.blockList(t, did: did, listUri: uri)
            }
        }
        session.friendActivity.clear()
        await load()
    }
}

/// Every list an account made, plus the lists you've muted or blocked when it's your own.
struct ListsScreen: View {
    let actor: String

    @Environment(SessionStore.self) private var session
    @State private var lists: [ListView] = []
    @State private var muted: [ListView] = []
    @State private var blocked: [ListView] = []
    @State private var loading = false
    @State private var error: String?
    @State private var creating = false

    private var isMe: Bool { actor == session.activeDid }

    var body: some View {
        List {
            Section(isMe ? "My lists" : "Lists") {
                if lists.isEmpty && !loading {
                    Text("No lists.").foregroundStyle(.secondary)
                }
                ForEach(lists) { row($0) }
            }
            if isMe && !muted.isEmpty {
                Section("Muted lists") { ForEach(muted) { row($0) } }
            }
            if isMe && !blocked.isEmpty {
                Section("Blocked lists") { ForEach(blocked) { row($0) } }
            }
        }
        .navigationTitle("Lists")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if isMe {
                ToolbarItem(placement: .primaryAction) {
                    Button("New", systemImage: "plus") { creating = true }
                }
            }
        }
        .sheet(isPresented: $creating) {
            NewListSheet { await load() }
        }
        .overlay { if let error, lists.isEmpty { ErrorRetryView(message: error) { await load() } } }
        .refreshable { await load() }
        .task { if lists.isEmpty { await load() } }
    }

    private func row(_ list: ListView) -> some View {
        NavigationLink(value: Destination.list(uri: list.uri)) {
            HStack(spacing: 10) {
                Group {
                    if let avatar = list.avatar {
                        CachedImage(url: URL(string: avatar), targetWidth: 40)
                    } else {
                        RoundedRectangle(cornerRadius: 8).fill(.quaternary)
                            .overlay(Image(systemName: list.isModList ? "shield" : "list.bullet")
                                .foregroundStyle(.secondary))
                    }
                }
                .frame(width: 40, height: 40)
                .clipShape(RoundedRectangle(cornerRadius: 8))
                VStack(alignment: .leading, spacing: 2) {
                    Text(list.name).font(.subheadline).lineLimit(1)
                    Text(list.isModList ? "Moderation list" : "\(list.listItemCount ?? 0) members")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
        }
    }

    private func load() async {
        loading = true
        defer { loading = false }
        do {
            lists = try await session.withAuthRetry { [actor] t in
                try await BskyAPI.lists(t, actor: actor).lists
            }
            if isMe {
                muted = (try? await session.withAuthRetry { t in try await BskyAPI.listMutes(t).lists }) ?? []
                blocked = (try? await session.withAuthRetry { t in try await BskyAPI.listBlocks(t).lists }) ?? []
            }
        } catch {
            self.error = friendlyError(error)
        }
    }
}

private struct NewListSheet: View {
    var onDone: () async -> Void

    @Environment(SessionStore.self) private var session
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var details = ""
    @State private var isModList = false
    @State private var busy = false
    @State private var error: String?

    var body: some View {
        NavigationStack {
            Form {
                TextField("List name", text: $name)
                TextField("Description", text: $details, axis: .vertical).lineLimit(2...5)
                Picker("Kind", selection: $isModList) {
                    Text("Feed of people").tag(false)
                    Text("Moderation list").tag(true)
                }
                .pickerStyle(.segmented)
                if let error { Text(error).font(.caption).foregroundStyle(.red) }
            }
            .navigationTitle("New list")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button(busy ? "Creating…" : "Create") { Task { await create() } }
                        .disabled(busy || name.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
        }
    }

    private func create() async {
        guard let did = session.activeDid else { return }
        busy = true
        defer { busy = false }
        do {
            _ = try await session.withAuthRetry { [name, details, isModList] t in
                try await BskyAPI.createList(
                    t, did: did, name: name.trimmingCharacters(in: .whitespaces),
                    purpose: isModList ? "app.bsky.graph.defs#modlist" : "app.bsky.graph.defs#curatelist",
                    description: details.isEmpty ? nil : details)
            }
            await onDone()
            dismiss()
        } catch {
            self.error = friendlyError(error)
        }
    }
}

// MARK: - Starter packs

struct StarterPackScreen: View {
    let uri: String

    @Environment(SessionStore.self) private var session
    @State private var pack: StarterPackView?
    @State private var members: [ListItemView] = []
    @State private var followingAll = false
    @State private var followedCount: Int?
    @State private var error: String?

    var body: some View {
        List {
            if let pack {
                Section {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(pack.name).font(.title3.bold())
                        if let creator = pack.creator {
                            Text("by @\(creator.handle)").font(.caption).foregroundStyle(.secondary)
                        }
                        if let details = pack.details, !details.isEmpty {
                            Text(details).font(.subheadline)
                        }
                        if let joined = pack.joinedAllTimeCount, joined > 0 {
                            Text("\(joined) people joined with this pack")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        if session.isLoggedIn {
                            Button {
                                Task { await followEveryone() }
                            } label: {
                                if followingAll {
                                    ProgressView()
                                } else if let followedCount {
                                    Label("Followed \(followedCount)", systemImage: "checkmark")
                                } else {
                                    Label("Follow all", systemImage: "person.2.badge.plus")
                                }
                            }
                            .buttonStyle(.borderedProminent)
                            .disabled(followingAll || followedCount != nil || members.isEmpty)
                        }
                    }
                    .padding(.vertical, 4)
                }
                if let feeds = pack.feeds, !feeds.isEmpty {
                    Section("Feeds") {
                        ForEach(feeds) { feed in
                            NavigationLink(value: Destination.feed(uri: feed.uri)) {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(FeedSource.cleanLabel(feed.displayName)).font(.subheadline)
                                    if let by = feed.creator {
                                        Text("by @\(by.handle)").font(.caption).foregroundStyle(.secondary)
                                    }
                                }
                            }
                        }
                    }
                }
                Section("People") {
                    ForEach(members) { item in
                        NavigationLink(value: Destination.profile(actor: item.subject.did)) {
                            HStack(spacing: 10) {
                                AvatarView(url: item.subject.avatar, size: 36)
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(item.subject.name).font(.subheadline).lineLimit(1)
                                    Text("@\(item.subject.handle)").font(.caption)
                                        .foregroundStyle(.secondary).lineLimit(1)
                                }
                            }
                        }
                    }
                }
            }
        }
        .navigationTitle("Starter pack")
        .navigationBarTitleDisplayMode(.inline)
        .overlay {
            if pack == nil {
                if let error { ErrorRetryView(message: error) { await load() } } else { ProgressView() }
            }
        }
        .task { if pack == nil { await load() } }
    }

    private func load() async {
        do {
            let p = try await session.withAuthRetry { [uri] t in try await BskyAPI.starterPack(t, uri: uri) }
            pack = p
            // The sample is only a handful of people — the list itself has everyone.
            if let listUri = p.list?.uri,
               let full = try? await session.withAuthRetry({ t in try await BskyAPI.list(t, uri: listUri) }) {
                members = full.items
            } else {
                members = p.listItemsSample ?? []
            }
        } catch {
            self.error = friendlyError(error)
        }
    }

    private func followEveryone() async {
        guard let did = session.activeDid else { return }
        followingAll = true
        defer { followingAll = false }
        let transport = session.transport
        followedCount = await BskyAPI.followAll(transport, did: did, items: members)
        await load()
    }
}

/// https://bsky.app URL for a list, for sharing out of the app.
func bskyAppUrl(forList uri: String, creatorHandle: String?) -> URL? {
    guard let at = ATUri(uri) else { return nil }
    return URL(string: "https://bsky.app/profile/\(creatorHandle ?? at.did)/lists/\(at.rkey)")
}

/// Starter packs an account has published.
struct StarterPacksScreen: View {
    let actor: String

    @Environment(SessionStore.self) private var session
    @State private var packs: [StarterPackView] = []
    @State private var loading = false
    @State private var error: String?

    var body: some View {
        List {
            ForEach(packs) { pack in
                NavigationLink(value: Destination.starterPack(uri: pack.uri)) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(pack.name).font(.subheadline)
                        Text("\(pack.list?.listItemCount ?? pack.listItemsSample?.count ?? 0) people")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
        }
        .navigationTitle("Starter packs")
        .navigationBarTitleDisplayMode(.inline)
        .overlay {
            if packs.isEmpty && !loading {
                ContentUnavailableView("No starter packs", systemImage: "person.2.badge.plus")
            }
        }
        .refreshable { await load() }
        .task { if packs.isEmpty { await load() } }
    }

    private func load() async {
        loading = true
        defer { loading = false }
        do {
            packs = try await session.withAuthRetry { [actor] t in
                try await BskyAPI.actorStarterPacks(t, actor: actor).starterPacks
            }
        } catch {
            self.error = friendlyError(error)
        }
    }
}

/// Add someone to one of your lists. Membership isn't shown as a checklist — the API to ask
/// "which of my lists is this person already on" needs a call per list — so this adds, and
/// removing happens from the list's own member view.
struct AddToListSheet: View {
    let actor: ProfileViewBasic

    @Environment(SessionStore.self) private var session
    @Environment(\.dismiss) private var dismiss
    @State private var lists: [ListView] = []
    @State private var loading = true
    @State private var added: Set<String> = []
    @State private var error: String?

    var body: some View {
        NavigationStack {
            List {
                if lists.isEmpty && !loading {
                    ContentUnavailableView("No lists yet", systemImage: "list.bullet.rectangle",
                                           description: Text("Make a list first, then add people to it."))
                }
                ForEach(lists) { list in
                    Button {
                        Task { await add(to: list) }
                    } label: {
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(list.name).foregroundStyle(.primary)
                                Text(list.isModList ? "Moderation list" : "\(list.listItemCount ?? 0) members")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer()
                            if added.contains(list.uri) {
                                Image(systemName: "checkmark").foregroundStyle(.green)
                            }
                        }
                    }
                    .disabled(added.contains(list.uri))
                }
                if let error {
                    Text(error).font(.caption).foregroundStyle(.red)
                }
            }
            .navigationTitle("Add @\(actor.handle)")
            .navigationBarTitleDisplayMode(.inline)
            .overlay { if loading { ProgressView() } }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Done") { dismiss() } }
            }
            .task { await load() }
        }
    }

    private func load() async {
        defer { loading = false }
        guard let did = session.activeDid else { return }
        lists = (try? await session.withAuthRetry { t in try await BskyAPI.lists(t, actor: did).lists }) ?? []
    }

    private func add(to list: ListView) async {
        guard let did = session.activeDid else { return }
        do {
            _ = try await session.withAuthRetry { [uri = list.uri] t in
                try await BskyAPI.addToList(t, did: did, listUri: uri, subjectDid: actor.did)
            }
            added.insert(list.uri)
        } catch {
            self.error = friendlyError(error)
        }
    }
}
