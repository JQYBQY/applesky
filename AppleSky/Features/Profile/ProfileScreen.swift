import SwiftUI
import PhotosUI

/// Any user's profile: header, stats, tabs (Posts / Media / Videos / Likes), boards link.
struct ProfileScreen: View {
    let actor: String

    @Environment(SessionStore.self) private var session
    @Environment(AppSettings.self) private var settings
    @Environment(Router.self) private var router
    /// True when pushed (or in a sheet) — there's somewhere for a right swipe to go back to.
    @Environment(\.isPresented) private var isPresented
    @Environment(\.dismiss) private var dismiss
    @State private var profile: ProfileViewDetailed?
    @State private var error: String?
    @State private var tab: ProfileTab = .posts
    /// Each section's posts, kept separately so returning to one is instant and a swipe usually
    /// lands on posts that were fetched in the background.
    @State private var sections: [ProfileTab: SectionFeed] = [:]
    /// Bumped by pull to refresh, so a load that was already running can't pour stale posts
    /// into the fresh sections.
    @State private var feedGeneration = 0
    /// Width of each section's name, for the wipe that reveals it.
    @State private var labelWidths: [ProfileTab: CGFloat] = [:]
    @State private var headerHeight: CGFloat = 0
    /// True once the header has scrolled away and the section strip is pinned.
    @State private var headerScrolledAway = false
    @State private var visibleHeight: CGFloat = 0
    @State private var showingViewSettings = false
    @State private var interactions = InteractionStore.shared
    @State private var showingEdit = false
    @State private var addingToList = false
    @State private var knownFollowers: BskyAPI.KnownFollowers?
    @State private var pinnedPost: PostView?
    @State private var containerWidth: CGFloat = 390
    @Namespace private var tabUnderline

    enum ProfileTab: Hashable, CaseIterable {
        case posts, text, replies, reposts, likes

        var label: String {
            switch self {
            case .posts: "Posts"
            case .text: "Text"
            case .replies: "Replies"
            case .reposts: "Reposts"
            case .likes: "Likes"
            }
        }

        var icon: String {
            switch self {
            case .posts: "photo.on.rectangle"
            case .text: "text.alignleft"
            case .replies: "bubble.left"
            case .reposts: "arrow.2.squarepath"
            case .likes: "heart"
            }
        }

        /// What an empty section says once there's genuinely nothing more to find.
        var emptyTitle: String {
            switch self {
            case .posts: "No image or video posts"
            case .text: "No text posts"
            case .replies: "No replies"
            case .reposts: "No reposts"
            case .likes: "No likes yet"
            }
        }

        /// Whether the eye button's post-type choice narrows this section. Posts, Reposts and
        /// Likes are mixes of every kind of post, so it applies there. Text and Replies are the
        /// kind of post already — opening one always shows it, whatever the setting.
        var followsPostTypeSetting: Bool {
            switch self {
            case .posts, .reposts, .likes: true
            case .text, .replies: false
            }
        }

        /// The author-feed filter each page is pulled with, before the section takes its own
        /// slice. Posts and Text start from `posts_no_replies`, which the AppView has already
        /// stripped of replies; Replies and Reposts need the whole mix.
        var filter: String? {
            switch self {
            case .posts, .text: "posts_no_replies"
            case .replies, .reposts, .likes: nil
            }
        }

        /// Posts is everything with a picture, a video or a GIF; Text is everything without.
        /// Between them that's all of someone's own posts, replies aside — which is why there's
        /// no separate Media or Videos section any more.
        func matches(_ item: FeedViewPost) -> Bool {
            // A pinned post is still their own post; a repost isn't.
            let ownPost = item.reason == nil || item.reason?.isPin == true
            let isReply = item.post.record?.reply != nil
            switch self {
            case .posts: return ownPost && !isReply && PostMedia.from(item.post) != nil
            case .text: return ownPost && !isReply && PostMedia.from(item.post) == nil
            case .replies: return item.reason == nil && isReply
            case .reposts: return item.reason?.isRepost == true && item.reason?.isPin != true
            case .likes: return true
            }
        }
    }

    /// One section's posts.
    struct SectionFeed {
        var items: [FeedViewPost] = []
        var cursor: String?
        var loading = false
        /// At least one load has finished — tells "nothing yet" apart from "nothing".
        var loaded = false
    }

    private var current: SectionFeed { sections[tab] ?? SectionFeed() }

    private var isMe: Bool { profile?.did == session.activeDid }

    var body: some View {
        Group {
            if let profile {
                content(profile)
            } else if let error {
                ErrorRetryView(message: error) { await loadProfile() }
            } else {
                ProgressView()
            }
        }
        .navigationTitle(profile?.name ?? "")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if let profile {
                ToolbarItem(placement: .primaryAction) {
                    Menu {
                        profileMenu(profile)
                    } label: {
                        Image(systemName: "ellipsis.circle")
                    }
                }
            }
        }
        .sheet(isPresented: $showingEdit) {
            if let profile { EditProfileSheet(profile: profile) { updated in self.profile = updated } }
        }
        .sheet(isPresented: $addingToList) {
            if let profile { AddToListSheet(actor: profile.basic) }
        }
        // Sideways swipes move between sections, one per swipe, the way X and Instagram
        // profiles page through their tabs. Right from the first section goes back.
        .pagerSwipe(reservingLeadingEdge: true, canStep: canStepSection, onStep: stepSection)
        .task(id: actor) {
            await loadProfile()
            await loadFeed(tab, reset: true)
            prefetchNeighbors()
            await loadKnownFollowers()
        }
    }

    private func content(_ p: ProfileViewDetailed) -> some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0, pinnedViews: [.sectionHeaders]) {
                    header(p)
                        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { headerHeight = $0 }
                    Section {
                        feedGrid
                    } header: {
                        tabBar
                    }
                }
            }
            .onScrollGeometryChange(for: CGFloat.self) { geo in
                geo.contentOffset.y + geo.contentInsets.top
            } action: { _, offset in
                headerScrolledAway = headerHeight > 0 && offset >= headerHeight - 1
            }
            .onScrollGeometryChange(for: CGFloat.self) { geo in
                geo.containerSize.height - geo.contentInsets.top - geo.contentInsets.bottom
            } action: { _, visible in
                visibleHeight = visible
            }
            .refreshable {
                await loadProfile()
                feedGeneration += 1
                sections = [:]
                await loadFeed(tab, reset: true)
                prefetchNeighbors()
            }
            .onChange(of: tab) {
                // Only once the header has scrolled away: then the new section starts at its top
                // with the strip still pinned. With the header on screen the page stays exactly
                // where it is — jumping it up and letting it fall back down was the flash.
                if headerScrolledAway {
                    var jump = Transaction()
                    jump.disablesAnimations = true
                    withTransaction(jump) { proxy.scrollTo("profile-tabs", anchor: .top) }
                }
                if sections[tab] == nil { Task { await loadFeed(tab, reset: true) } }
                prefetchNeighbors()
            }
            // The same eye button as Home, with the same choices.
            .overlay(alignment: .bottomLeading) {
                QuickSettingsPanel(isOpen: showingViewSettings) {
                    withAnimation(.spring(response: 0.4, dampingFraction: 0.8)) {
                        showingViewSettings.toggle()
                    }
                }
                .padding(.bottom, 8)
            }
        }
    }

    private var availableTabs: [ProfileTab] {
        // Likes are only visible to their owner.
        ProfileTab.allCases.filter { $0 != .likes || isMe }
    }

    /// Not a spring, same as the Home panes: the underline lands on its tab and stops.
    private static let sectionChange = Animation.easeOut(duration: 0.24)

    /// Whether a sideways swipe goes anywhere: the next section over, or — swiping right on
    /// the first section — back to wherever this profile was opened from.
    private func canStepSection(_ step: PagerStep) -> Bool {
        guard profile != nil, let index = availableTabs.firstIndex(of: tab) else { return false }
        switch step {
        case .next: return index + 1 < availableTabs.count
        case .previous: return index > 0 || isPresented
        }
    }

    private func stepSection(_ step: PagerStep) {
        guard let index = availableTabs.firstIndex(of: tab) else { return }
        switch step {
        case .next:
            guard index + 1 < availableTabs.count else { return }
            tab = availableTabs[index + 1]
        case .previous:
            if index > 0 {
                tab = availableTabs[index - 1]
            } else if isPresented {
                dismiss()
            }
        }
    }

    /// An icon per section in one compact, centred row, with the name of the one you're on
    /// wiping out of its icon. Names never wrap. Once the header has scrolled away the strip
    /// pins under the navigation bar on the page's own background, with a hairline between it
    /// and the grid sliding underneath.
    ///
    /// Only the strip animates when the section changes. The grid swaps in one go — animating
    /// it too is what made posts flash on every change.
    private var tabBar: some View {
        HStack(spacing: 18) {
            ForEach(availableTabs, id: \.self) { t in
                let selected = t == tab
                Button {
                    guard !selected else { return }
                    tab = t
                } label: {
                    HStack(spacing: 0) {
                        Image(systemName: t.icon)
                            .font(.subheadline.weight(.semibold))
                        Text(t.label)
                            .font(.footnote.weight(.semibold))
                            .lineLimit(1)
                            .fixedSize()
                            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { labelWidths[t] = $0 }
                            .frame(width: selected ? (labelWidths[t] ?? 0) : 0, alignment: .leading)
                            .clipped()
                            .padding(.leading, selected ? 5 : 0)
                    }
                    .foregroundStyle(selected ? .primary : .secondary)
                    .padding(.bottom, 10)
                    .overlay(alignment: .bottom) {
                        if selected {
                            Capsule()
                                .fill(Color.primary)
                                .frame(height: 3)
                                .matchedGeometryEffect(id: "profile-tab-underline", in: tabUnderline)
                        }
                    }
                    .padding(.horizontal, 8)
                    .padding(.top, 10)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(t.label)
                .accessibilityIdentifier("profile-tab-\(t.label.lowercased())")
                .accessibilityAddTraits(selected ? [.isSelected] : [])
            }
        }
        .frame(maxWidth: .infinity)
        .animation(Self.sectionChange, value: tab)
        // A strip this tight can't grow with the very largest text sizes without overlapping.
        .dynamicTypeSize(...DynamicTypeSize.xLarge)
        .background(.background)
        .overlay(alignment: .bottom) { Divider() }
        .id("profile-tabs")
    }

    private func header(_ p: ProfileViewDetailed) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            ZStack(alignment: .bottomLeading) {
                if let banner = p.banner.flatMap(URL.init(string:)) {
                    CachedImage(url: banner, targetWidth: 500)
                        .frame(height: 120)
                        .clipped()
                } else {
                    Rectangle().fill(.quaternary).frame(height: 120)
                }
                AvatarView(url: p.avatar, size: 76)
                    .overlay(Circle().strokeBorder(.background, lineWidth: 3))
                    .offset(x: 14, y: 38)
            }
            .padding(.bottom, 38)

            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 5) {
                            Text(p.name).font(.title3.weight(.bold))
                            VerifiedBadge(verification: p.verification, size: 17)
                        }
                        HStack(spacing: 6) {
                            Text("@\(p.handle)").font(.subheadline).foregroundStyle(.secondary)
                            if let pronouns = p.pronouns, !pronouns.isEmpty {
                                Text(pronouns)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 1)
                                    .background(.quaternary, in: Capsule())
                            }
                        }
                    }
                    Spacer()
                    if isMe {
                        Button("Edit") { showingEdit = true }
                            .buttonStyle(.glass)
                    } else if session.isLoggedIn {
                        followButton(p)
                    }
                }

                if p.viewer?.blockedBy == true {
                    Label("This account has blocked you", systemImage: "hand.raised")
                        .font(.caption).foregroundStyle(.secondary)
                }

                HStack(spacing: 16) {
                    Button { router.push(.followers(actor: p.did)) } label: {
                        statText(p.followersCount, "followers")
                    }
                    Button { router.push(.following(actor: p.did)) } label: {
                        statText(p.followsCount, "following")
                    }
                    statText(p.postsCount, "posts")
                }
                .buttonStyle(.plain)
                .font(.subheadline)

                if let desc = p.description, !desc.isEmpty {
                    PostTextView(text: desc, facets: nil, font: .subheadline)
                }

                if let website = p.website, let url = URL(string: website) {
                    Link(destination: url) {
                        Label(url.host() ?? website, systemImage: "link")
                            .font(.subheadline)
                            .lineLimit(1)
                    }
                }

                if let known = knownFollowers { knownFollowersRow(known) }

                Button {
                    router.push(.boardsOf(actor: p.did))
                } label: {
                    Label("View boards", systemImage: "rectangle.stack")
                        .font(.subheadline)
                }
                .buttonStyle(.glass)
            }
            .padding(.horizontal, 14)
        }
    }

    private func statText(_ n: Int?, _ label: String) -> some View {
        HStack(spacing: 4) {
            Text(compactCount(n ?? 0)).font(.subheadline.weight(.semibold))
            Text(label).foregroundStyle(.secondary)
        }
    }

    private func followButton(_ p: ProfileViewDetailed) -> some View {
        let following = interactions.followUri(for: p.basic) != nil
        return Button(following ? "Following" : "Follow") {
            Task { await interactions.toggleFollow(profile: p.basic, session: session) }
        }
        .buttonStyle(.glassProminent)
        .tint(following ? .secondary : .accentColor)
    }

    @ViewBuilder
    private func profileMenu(_ p: ProfileViewDetailed) -> some View {
        if let url = bskyAppUrl(forProfile: p.handle) {
            ShareLink(item: url) { Label("Share profile", systemImage: "square.and.arrow.up") }
            Button { UIPasteboard.general.url = url } label: { Label("Copy link", systemImage: "link") }
            Link(destination: url) { Label("Open in Bluesky", systemImage: "safari") }
        }
        if session.isLoggedIn && !isMe {
            Divider()
            if let profile, profile.associated?.chat != nil || true {
                Button {
                    Task { await openChat(p) }
                } label: {
                    Label("Message", systemImage: "bubble.left")
                }
            }
            NavigationLink(value: Destination.lists(actor: p.did)) {
                Label("Lists", systemImage: "list.bullet.rectangle")
            }
            NavigationLink(value: Destination.starterPacks(actor: p.did)) {
                Label("Starter packs", systemImage: "person.2.badge.plus")
            }
            if session.isLoggedIn {
                Button {
                    addingToList = true
                } label: {
                    Label("Add to list", systemImage: "text.badge.plus")
                }
            }
            Divider()
            Button {
                Task {
                    if p.viewer?.muted == true {
                        try? await session.withAuthRetry { t in try await BskyAPI.unmuteActor(t, actor: p.did) }
                    } else {
                        try? await session.withAuthRetry { t in try await BskyAPI.muteActor(t, actor: p.did) }
                    }
                    await loadProfile()
                }
            } label: {
                Label(p.viewer?.muted == true ? "Unmute account" : "Mute account", systemImage: "speaker.slash")
            }
            Button(role: .destructive) {
                Task {
                    if let blockUri = p.viewer?.blocking {
                        try? await session.withAuthRetry { t in try await BskyAPI.deleteRecord(t, atUri: blockUri) }
                    } else if let did = session.activeDid {
                        _ = try? await session.withAuthRetry { t in try await BskyAPI.block(t, did: did, subject: p.did) }
                    }
                    await loadProfile()
                }
            } label: {
                Label(p.viewer?.blocking != nil ? "Unblock account" : "Block account", systemImage: "hand.raised")
            }
        }
    }

    /// "Followed by …" — the strongest signal on a stranger's profile, and the reason
    /// Bluesky puts it directly under the bio.
    private func loadKnownFollowers() async {
        guard session.isLoggedIn, actor != session.activeDid else { knownFollowers = nil; return }
        knownFollowers = try? await session.withAuthRetry { [actor] t in
            try await BskyAPI.knownFollowers(t, actor: actor)
        }
    }

    @ViewBuilder
    private func knownFollowersRow(_ known: BskyAPI.KnownFollowers) -> some View {
        let shown = Array(known.followers.prefix(3))
        if !shown.isEmpty {
            Button {
                router.push(.followers(actor: actor))
            } label: {
                HStack(spacing: 6) {
                    HStack(spacing: -6) {
                        ForEach(shown) { follower in
                            AvatarView(url: follower.avatar, size: 20)
                                .overlay(Circle().stroke(.background, lineWidth: 1.5))
                        }
                    }
                    Text(knownFollowersText(known, shown: shown))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                }
            }
            .buttonStyle(.plain)
        }
    }

    private func knownFollowersText(_ known: BskyAPI.KnownFollowers, shown: [ProfileViewBasic]) -> String {
        let names = shown.map(\.name)
        // The API returns a page, not a total, so anything beyond the page is "others".
        let extra = max(0, known.followers.count - names.count)
        switch (names.count, extra) {
        case (1, 0): return "Followed by \(names[0])"
        case (2, 0): return "Followed by \(names[0]) and \(names[1])"
        case (_, 0): return "Followed by \(names[0]), \(names[1]) and \(names[2])"
        default: return "Followed by \(names.joined(separator: ", ")) and \(extra) \(extra == 1 ? "other" : "others")"
        }
    }

    private func openChat(_ p: ProfileViewDetailed) async {
        guard let convo = try? await session.withChatRetry({ t in
            try await BskyAPI.convoForMembers(t, members: [p.did])
        }) else { return }
        router.push(.convo(id: convo.id, title: p.name))
    }

    private var feedGrid: some View {
        let visible = current.items.filter { item in
            guard !interactions.isHidden(item.post.uri) else { return false }
            // SFW hides flagged posts in every section; the post-type choice only in the
            // sections it makes sense for.
            if settings.hidesAsNsfw(item.post) { return false }
            return !tab.followsPostTypeSetting || settings.showsPostType(item.post)
        }
        return Group {
            if visible.isEmpty {
                sectionPlaceholder
            } else {
                MasonryColumns(items: visible,
                               containerWidth: containerWidth,
                               estimatedHeight: { item, w in
                                   PostCardView.estimatedHeight(item: item, width: w, cardView: settings.cardView)
                               },
                               onReachEnd: {
                                   guard current.cursor != nil, !current.items.isEmpty else { return }
                                   Task { await loadFeed(tab, reset: false) }
                               }) { item, width in
                    PostCardView(item: item, width: width)
                }
                .padding(.vertical, 8)
            }
        }
        // Never shorter than the screen below the strip: a short section can't drag a
        // scrolled-away header back into view when you switch to it.
        .frame(maxWidth: .infinity, minHeight: max(visibleHeight - 44, 0), alignment: .top)
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { containerWidth = $0 }
    }

    /// An empty section is never just blank: it's still looking, it can look further back, or
    /// there's nothing there.
    @ViewBuilder
    private var sectionPlaceholder: some View {
        VStack(spacing: 14) {
            if current.loading || !current.loaded {
                ProgressView()
            } else if current.cursor == nil {
                ContentUnavailableView(tab.emptyTitle, systemImage: tab.icon)
            }
            if !current.loading, current.loaded, current.cursor != nil {
                Button("Look further back") {
                    Task { await loadFeed(tab, reset: false) }
                }
                .buttonStyle(.bordered)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 48)
    }

    // MARK: Data

    private func loadProfile() async {
        do {
            profile = try await session.withAuthRetry { [actor] t in try await BskyAPI.profile(t, actor: actor) }
            error = nil
        } catch {
            self.error = friendlyError(error)
        }
    }

    /// Loads the sections either side of this one in the background, so a swipe usually lands
    /// on posts that are already there.
    private func prefetchNeighbors() {
        guard let index = availableTabs.firstIndex(of: tab) else { return }
        for neighbor in [index - 1, index + 1] where availableTabs.indices.contains(neighbor) {
            let section = availableTabs[neighbor]
            if sections[section] == nil { Task { await loadFeed(section, reset: true) } }
        }
    }

    private func loadFeed(_ section: ProfileTab, reset: Bool) async {
        var state = sections[section] ?? SectionFeed()
        guard !state.loading else { return }
        if reset { state = SectionFeed() }
        state.loading = true
        sections[section] = state

        let generation = feedGeneration
        var seen = Set(state.items.map(\.id))
        var fresh: [FeedViewPost] = []
        var next = state.cursor
        var failed = false
        do {
            if section == .likes {
                let page: BskyAPI.FeedPage = try await session.withAuthRetry { [actor, next] t in
                    try await BskyAPI.actorLikes(t, actor: actor, cursor: next)
                }
                fresh = page.feed.filter { !seen.contains($0.id) }
                next = page.feed.isEmpty ? nil : page.cursor
            } else {
                // Every other section is a slice of the author feed, so one page rarely holds
                // enough of it — an artist's Text section can be a handful of posts in a
                // hundred. Keep pulling until it has a real page, or the feed runs out; a
                // section that has found nothing yet gets to look much further.
                let pageBudget = state.items.isEmpty ? 12 : 5
                for _ in 0..<pageBudget where fresh.count < 12 {
                    let page: BskyAPI.FeedPage = try await session.withAuthRetry { [actor, next] t in
                        try await BskyAPI.authorFeed(t, actor: actor, filter: section.filter, cursor: next)
                    }
                    let matching = page.feed.filter { section.matches($0) && !seen.contains($0.id) }
                    matching.forEach { seen.insert($0.id) }
                    fresh += matching
                    next = page.cursor
                    if page.feed.isEmpty || next == nil { break }
                }
            }
        } catch {
            failed = true
            if reset { self.error = friendlyError(error) }
        }

        // Pull to refresh started over while this was out; its sections aren't ours to fill.
        guard generation == feedGeneration else { return }
        var updated = sections[section] ?? SectionFeed()
        let known = Set(updated.items.map(\.id))
        updated.items += fresh.filter { !known.contains($0.id) }
        updated.cursor = failed ? nil : next
        updated.loading = false
        updated.loaded = true
        sections[section] = updated
    }
}

/// Edit display name / bio / avatar / banner (artsky EditProfileModal).
struct EditProfileSheet: View {
    let profile: ProfileViewDetailed
    let onSaved: (ProfileViewDetailed) -> Void

    @Environment(SessionStore.self) private var session
    @Environment(\.dismiss) private var dismiss
    @State private var displayName: String
    @State private var bio: String
    @State private var pronouns: String
    @State private var website: String
    @State private var avatarItem: PhotosPickerItem?
    @State private var bannerItem: PhotosPickerItem?
    @State private var busy = false
    @State private var error: String?

    init(profile: ProfileViewDetailed, onSaved: @escaping (ProfileViewDetailed) -> Void) {
        self.profile = profile
        self.onSaved = onSaved
        _displayName = State(initialValue: profile.displayName ?? "")
        _bio = State(initialValue: profile.description ?? "")
        _pronouns = State(initialValue: profile.pronouns ?? "")
        _website = State(initialValue: profile.website ?? "")
    }

    private var avatarLabel: String { avatarItem == nil ? "Change avatar" : "Avatar selected ✓" }
    private var bannerLabel: String { bannerItem == nil ? "Change banner" : "Banner selected ✓" }

    var body: some View {
        NavigationStack {
            Form {
                Section("Display name") {
                    TextField("Display name", text: $displayName)
                }
                Section("Bio") {
                    TextEditor(text: $bio).frame(minHeight: 90)
                }
                Section {
                    TextField("Pronouns", text: $pronouns)
                        .textInputAutocapitalization(.never)
                    TextField("Website", text: $website)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                } footer: {
                    Text("Both are shown under your handle and travel with your profile record.")
                }
                Section("Images") {
                    ImagePickerRow(title: avatarLabel, systemImage: "person.crop.circle",
                                   selection: $avatarItem)
                    ImagePickerRow(title: bannerLabel, systemImage: "photo.on.rectangle",
                                   selection: $bannerItem)
                }
                if let error {
                    Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(.red)
                }
            }
            .navigationTitle("Edit profile")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button(busy ? "Saving…" : "Save") { Task { await save() } }
                        .disabled(busy)
                }
            }
        }
    }

    private func save() async {
        guard let did = session.activeDid else { return }
        busy = true
        defer { busy = false }
        do {
            // Existing record (to preserve fields we don't edit).
            var record: [String: JSONValue] = [:]
            if let existing: BskyAPI.ListRecordsResponse = try? await session.withAuthRetry({ t in
                try await BskyAPI.listRecords(t, repo: did, collection: "app.bsky.actor.profile", limit: 1)
            }), let value = existing.records.first?.value.objectValue {
                record = value
            }
            record["$type"] = .string("app.bsky.actor.profile")
            record["displayName"] = .string(displayName)
            record["description"] = .string(bio)
            // Empty means "not set" — write nothing rather than an empty string.
            let trimmedPronouns = pronouns.trimmingCharacters(in: .whitespaces)
            if trimmedPronouns.isEmpty { record.removeValue(forKey: "pronouns") }
            else { record["pronouns"] = .string(trimmedPronouns) }
            let trimmedWebsite = website.trimmingCharacters(in: .whitespaces)
            if trimmedWebsite.isEmpty {
                record.removeValue(forKey: "website")
            } else {
                record["website"] = .string(trimmedWebsite.contains("://") ? trimmedWebsite
                                                                           : "https://\(trimmedWebsite)")
            }
            if let item = avatarItem, let blob = try await upload(item) { record["avatar"] = blob }
            if let item = bannerItem, let blob = try await upload(item) { record["banner"] = blob }
            _ = try await session.withAuthRetry { [record] t in
                try await BskyAPI.putRecord(t, repo: did, collection: "app.bsky.actor.profile", rkey: "self",
                                            record: .object(record))
            }
            var updated = profile
            updated.displayName = displayName
            updated.description = bio
            updated.pronouns = trimmedPronouns.isEmpty ? nil : trimmedPronouns
            updated.website = trimmedWebsite.isEmpty ? nil : trimmedWebsite
            onSaved(updated)
            dismiss()
        } catch {
            self.error = friendlyError(error)
        }
    }

    private func upload(_ item: PhotosPickerItem) async throws -> JSONValue? {
        guard let data = try await item.loadTransferable(type: Data.self) else { return nil }
        // Same encoder as post images: shrink until it genuinely fits the blob limit.
        let encoded = await UploadEncoder.encodedImage(from: data, maxSide: 1500)?.data ?? data
        return try await session.withAuthRetry { t in
            try await BskyAPI.uploadBlob(t, data: encoded, mimeType: "image/jpeg")
        }
    }
}

/// Followers / following list.
struct FollowListScreen: View {
    enum Mode { case followers, following }
    let actor: String
    let mode: Mode

    @Environment(SessionStore.self) private var session
    @Environment(Router.self) private var router
    @State private var users: [ProfileViewBasic] = []
    @State private var cursor: String?
    @State private var loading = false
    @State private var interactions = InteractionStore.shared

    var body: some View {
        List {
            ForEach(users) { user in
                Button {
                    router.push(.profile(actor: user.did))
                } label: {
                    HStack(spacing: 10) {
                        AvatarView(url: user.avatar, size: 40)
                        VStack(alignment: .leading, spacing: 2) {
                            AuthorNameView(author: user, font: .subheadline.weight(.medium))
                            Text("@\(user.handle)").font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        }
                        Spacer()
                        if session.isLoggedIn && user.did != session.activeDid {
                            let following = interactions.followUri(for: user) != nil
                            Button(following ? "Following" : "Follow") {
                                Task { await interactions.toggleFollow(profile: user, session: session) }
                            }
                            .buttonStyle(.bordered)
                            .font(.caption)
                        }
                    }
                }
                .buttonStyle(.plain)
            }
            if cursor != nil || users.isEmpty {
                ProgressView()
                    .frame(maxWidth: .infinity)
                    .onAppear { Task { await load() } }
            }
        }
        .listStyle(.plain)
        .navigationTitle(mode == .followers ? "Followers" : "Following")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func load() async {
        guard !loading else { return }
        loading = true
        defer { loading = false }
        do {
            let (page, next): ([ProfileViewBasic], String?) = try await session.withAuthRetry { [actor, mode, cursor] t in
                if mode == .followers {
                    let r = try await BskyAPI.followers(t, actor: actor, cursor: cursor)
                    return (r.followers, r.cursor)
                } else {
                    let r = try await BskyAPI.follows(t, actor: actor, cursor: cursor)
                    return (r.follows, r.cursor)
                }
            }
            let existing = Set(users.map(\.did))
            users += page.filter { !existing.contains($0.did) }
            cursor = page.isEmpty ? nil : next
        } catch {
            cursor = nil
        }
    }
}


/// PhotosPicker row. The label text is copied into a local before the picker's
/// `@Sendable` label closure captures it, keeping it off the main actor.
private struct ImagePickerRow: View {
    let title: String
    let systemImage: String
    @Binding var selection: PhotosPickerItem?

    var body: some View {
        let (title, systemImage) = (self.title, self.systemImage)
        return PhotosPicker(selection: $selection, matching: .images) {
            Label(title, systemImage: systemImage)
        }
    }
}
