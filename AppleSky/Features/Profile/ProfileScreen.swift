import SwiftUI
import PhotosUI

/// Follows the route that opened a video. Its feed or profile owns pagination.
struct ProfileVideoSource: Hashable, Sendable {
    private let id: UUID
    let next: @MainActor @Sendable (String) async -> PostView?

    init(id: UUID = UUID(), next: @escaping @MainActor @Sendable (String) async -> PostView?) {
        self.id = id
        self.next = next
    }

    static func == (lhs: Self, rhs: Self) -> Bool { lhs.id == rhs.id }
    func hash(into hasher: inout Hasher) { hasher.combine(id) }
}

extension EnvironmentValues {
    @Entry var profileVideos: ProfileVideoSource? = nil
}

/// Keep the compact avatar stack separate from the two names in the caption.
struct ProfileMutuals {
    let avatars: [ProfileViewBasic]
    let label: AttributedString

    init?(_ followers: [ProfileViewBasic], total: Int?) {
        var seen = Set<String>()
        let unique = followers.filter { seen.insert($0.did).inserted }
        guard !unique.isEmpty, (total ?? unique.count) > 0 else { return nil }
        avatars = Array(unique.prefix(3))
        let names = avatars.prefix(2).map(\.name)
        func bold(_ value: String) -> AttributedString {
            var part = AttributedString(value)
            part.inlinePresentationIntent = .stronglyEmphasized
            return part
        }
        var text = AttributedString("Followed by ")
        let remaining = total.map { max(0, $0 - names.count) }
        for (index, name) in names.enumerated() {
            if index > 0 { text += AttributedString(remaining == 0 ? " and " : ", ") }
            text += bold(name)
        }
        if remaining != 0 {
            text += AttributedString(" and ")
            // A paged fallback response cannot tell us the full count.
            text += bold(remaining.map { $0 == 1 ? "1 other" : "\($0) others" } ?? "others")
        }
        label = text
    }
}

/// Depth is measured below the pinned strip, not from the top of the profile.
enum ProfileSectionLayout {
    /// Match the visible part of the shared header. Once pinned, each page
    /// retains its own depth even when its neighbor is many screens down.
    static func aligned(current: CGFloat, previous: CGFloat, header: CGFloat,
                        height: CGFloat, viewport: CGFloat) -> CGFloat {
        let desired = current < header - 0.5 ? current : header + depth(offset: previous, header: header)
        return restored(desired, height: height, viewport: viewport)
    }

    static func depth(offset: CGFloat, header: CGFloat) -> CGFloat {
        max(0, offset - header)
    }

    static func restored(_ saved: CGFloat, height: CGFloat, viewport: CGFloat) -> CGFloat {
        min(max(0, saved), max(0, height - viewport))
    }
}

/// Requests are shared only when the server filters match.
/// Only the first page of each filter is retained, for this screen and refresh cycle.
@MainActor
final class ProfileFirstPages {
    struct Scope: Equatable {
        let actor: String
        let viewer: String?
    }

    private var scope: Scope?
    private var requests: [String?: Task<BskyAPI.FeedPage, Error>] = [:]

    func reset() {
        for request in requests.values { request.cancel() }
        requests.removeAll()
    }

    func request(for subject: Scope, filter: String?,
                 fetch: @escaping @MainActor () async throws -> BskyAPI.FeedPage) -> Task<BskyAPI.FeedPage, Error> {
        if scope != subject {
            reset()
            scope = subject
        }
        if let existing = requests[filter] { return existing }
        let request = Task { @MainActor [weak self] in
            do {
                try Task.checkCancellation()
                let result = try await fetch()
                try Task.checkCancellation()
                return result
            } catch {
                if !Task.isCancelled { self?.requests[filter] = nil }
                throw error
            }
        }
        requests[filter] = request
        return request
    }

    deinit { for request in requests.values { request.cancel() } }
}

/// Precompute profile filter flags once per slot and keep stable row identity
/// across section changes and SwiftUI diffs.
final class ProfileRowData: Identifiable, Hashable, Sendable {
    let item: FeedViewPost
    let id: String
    let sensitive: Bool
    let hasMedia: Bool
    let video: Bool
    init(_ item: FeedViewPost) {
        self.item = item
        id = item.id
        sensitive = ContentLabels.isNsfw(item.post)
        let media = PostMedia.source(item.post.embed)
        hasMedia = media != nil
        video = media?.isVideo == true
    }

    static func == (lhs: ProfileRowData, rhs: ProfileRowData) -> Bool { lhs === rhs }
    func hash(into hasher: inout Hasher) { hasher.combine(ObjectIdentifier(self)) }

    func visible(mode: MediaMode, safeOnly: Bool, followsMode: Bool) -> Bool {
        if safeOnly && sensitive { return false }
        return !followsMode || !mode.isMediaOnly || (mode == .video ? video : hasMedia)
    }
}

/// A section only appends within a videoID. Revisit earlier rows only when
/// the source or a filter changes, and collect thread roots in the same pass.
@MainActor
final class ProfileVisibleRows {
    nonisolated init() {}

    private struct Filter: Equatable {
        let source: UUID
        let mode: MediaMode
        let safeOnly: Bool
        let followsMode: Bool
        let hidden: Set<String>
    }

    private var filter: Filter?
    private var inspected = 0
    private(set) var rows: [ProfileRowData] = []
    private(set) var roots: Set<String> = []
    private(set) var scope = UUID()

    func update(_ items: [ProfileRowData], source: UUID, mode: MediaMode, safeOnly: Bool,
                followsMode: Bool, hidden: Set<String>) -> [ProfileRowData] {
        let current = Filter(source: source, mode: mode, safeOnly: safeOnly,
                             followsMode: followsMode, hidden: hidden)
        if filter != current || items.count < inspected {
            filter = current
            scope = UUID()
            rows = []
            roots = []
            inspected = 0
        }
        for row in items.dropFirst(inspected) {
            guard row.visible(mode: mode, safeOnly: safeOnly, followsMode: followsMode),
                  !hidden.contains(row.item.post.uri) else { continue }
            rows.append(row)
            if let root = row.item.threadRootURI { roots.insert(root) }
        }
        inspected = items.count
        return rows
    }
}

enum ProfilePaging {
    /// Scale the moving page's displacement into one tab slot.
    static func highlightOffset(origin: CGFloat, width: CGFloat, index: Int, count: Int, rtl: Bool) -> CGFloat {
        guard count > 0, width > 0, width.isFinite, origin.isFinite else { return 0 }
        let direction: CGFloat = rtl ? -1 : 1
        let position = CGFloat(index) - direction * origin / width
        return direction * min(CGFloat(count - 1), max(0, position)) * width / CGFloat(count)
    }

    /// The system chooses the resting position, including interrupted
    /// flicks and cancelled drags. Commit only after it settles.
    static func landing(offset: CGFloat, width: CGFloat, count: Int) -> Int? {
        guard count > 0, width > 0, width.isFinite, offset.isFinite else { return nil }
        return Int(min(CGFloat(count - 1), max(0, (offset / width).rounded())))
    }

    /// Page according to the actual vertical viewport, even in a short section.
    static func nearEnd(bottom: CGFloat, height: CGFloat, viewport: CGFloat) -> Bool {
        viewport > 0 && height.isFinite && height > 0 && height - bottom <= viewport * 2
    }
}

enum ProfileSection: String, CaseIterable, Sendable {
    case posts, text, replies, reposts, boards, likes

    var label: String {
        switch self {
        case .posts: "Posts"
        case .text: "Text"
        case .replies: "Replies"
        case .reposts: "Reposts"
        case .boards: "Boards"
        case .likes: "Likes"
        }
    }

    var icon: String {
        switch self {
        case .posts: "photo.on.rectangle"
        case .text: "text.alignleft"
        case .replies: "bubble.left"
        case .reposts: "arrow.2.squarepath"
        case .boards: "rectangle.stack"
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
        case .boards: "No boards yet"
        case .likes: "No likes yet"
        }
    }

    /// Whether the eye button's post-type choice narrows this section. Posts, Reposts and
    /// Likes are mixes of every kind of post, so it applies there. Text and Replies are the
    /// kind of post already — opening one always shows it, whatever the setting.
    var followsPostTypeSetting: Bool {
        switch self {
        case .posts, .reposts, .likes: true
        case .text, .replies, .boards: false
        }
    }

    /// Text and Replies read as a list, one post per row the way X shows them. The rest lead
    /// with pictures and stay in the grid.
    var isSingleColumn: Bool { self == .text || self == .replies }

    /// Use a cursor only with the same server filter that issued it.
    func filter(mode: MediaMode) -> String? {
        switch self {
        case .posts where mode == .media: "posts_with_media"
        case .posts where mode == .video: "posts_with_video"
        case .posts, .text: "posts_no_replies"
        case .replies: "posts_and_replies_only"
        case .reposts, .likes, .boards: nil
        }
    }

    func includes(_ item: FeedViewPost) -> Bool {
        switch self {
        case .posts, .text:
            (item.reason == nil || item.reason?.isPin == true) && item.post.record?.reply == nil
        case .replies: item.reason == nil && item.post.record?.reply != nil
        case .reposts: item.reason?.isRepost == true && item.reason?.isPin != true
        case .likes: true
        case .boards: false
        }
    }

    func row(_ item: FeedViewPost, mode: MediaMode, safeOnly: Bool) -> ProfileRowData? {
        guard includes(item) else { return nil }
        let row = ProfileRowData(item)
        guard self != .text || !row.hasMedia,
              row.visible(mode: mode, safeOnly: safeOnly, followsMode: followsPostTypeSetting) else { return nil }
        return row
    }

    @concurrent
    func prepare(_ feed: [FeedViewPost], mode: MediaMode, safeOnly: Bool) async throws -> [ProfileRowData] {
        var result: [ProfileRowData] = []
        for item in feed {
            try Task.checkCancellation()
            if let match = row(item, mode: mode, safeOnly: safeOnly) { result.append(match) }
        }
        return result
    }
}

/// Pagination follows the server cursor even when an entire page is filtered
/// out. Stop on exhaustion or a cursor cycle, never on unchanged view height.
struct ProfileContinuation: Sendable {
    private(set) var cursor: String?
    private(set) var skipped = 0
    private var visited = Set<String>()

    mutating func advance(to next: String?, added: Int) {
        cursor = next.flatMap { !$0.isEmpty && visited.insert($0).inserted ? $0 : nil }
        skipped = added == 0 ? min(skipped + 1, 5) : 0
    }

    var delay: Duration { .milliseconds(80 << skipped) }

    func demand(active: Bool, nearEnd: Bool, empty: Bool, failed: Bool) -> String? {
        active && !failed && (empty || nearEnd) ? cursor : nil
    }
}

/// Any user's profile: header, stats, and section tabs (Posts / Text / Replies / Reposts / Boards / Likes).
struct ProfileScreen: View {
    let actor: String
    var arrival: ProfileArrival? = nil
    var previewBarHeight: CGFloat? = nil
    @Environment(\.profileSlide) private var slide

    @Environment(SessionStore.self) private var session
    @Environment(AppSettings.self) private var settings
    @Environment(Router.self) private var router
    /// True when pushed (or in a sheet) — there's somewhere for a right swipe to go back to.
    @Environment(\.isPresented) private var isPresented
    @Environment(\.dismiss) private var dismiss
    @State private var profile: ProfileViewDetailed?
    @State private var error: String?
    @State private var tab: ProfileTab = .posts
    /// Store pages independently of the currently mounted views.
    @State private var sections: [ProfileTab: SectionFeed] = [:]
    @State private var nearBottom: Set<ProfileTab> = []
    @Environment(\.scenePhase) private var scenePhase
    /// Bumped by pull to refresh, so a load that was already running can't pour stale posts
    /// into the fresh sections.
    @State private var feedGeneration = 0
    @State private var refreshRequest: ProfileTab?
    @State private var firstPages = ProfileFirstPages()
    @State private var loadedScope: ProfileFirstPages.Scope?
    @State private var loadedAt: Date?
    private var scope: ProfileFirstPages.Scope { .init(actor: actor, viewer: session.active?.did) }
    @State private var pageID: ProfileTab? = .posts
    @State private var pages = ProfilePages()
    @State private var headerHeight: CGFloat = 0
    @State private var headerMotion = ProfileHeaderMotion()
    @State private var stripHeight: CGFloat = 44
    @State private var visibleHeight: CGFloat = 0
    @State private var showingViewSettings = false
    @State private var interactions = InteractionStore.shared
    @State private var showingEdit = false
    @State private var profileShare: URLShareSheet?
    @State private var unfollow: InteractionStore.UnfollowRequest?
    @State private var showingGoLive = false
    @State private var addingToList = false
    @State private var liveBusy = false
    @State private var profileViewer: String?
    @State private var fallbackMutuals: (viewer: String, subject: String, row: ProfileMutuals)?
    @State private var pinnedPost: PostView?
    @State private var boards: [Artboard] = []
    @State private var boardCovers: [String: URL] = [:]
    @State private var boardsLoading = false
    @State private var boardsLoaded = false
    @State private var boardsError: String?

    typealias ProfileTab = ProfileSection

    /// One section's posts.
    struct SectionFeed: Sendable {
        var videoID = UUID()
        let packing = MasonryDistributeCache<ProfileRowData>()
        let visibleRows = ProfileVisibleRows()
        var items: [ProfileRowData] = []
        var continuation = ProfileContinuation()
        var cursor: String? { continuation.cursor }
        var seen = Set<String>()
        var firstByURI: [String: Int] = [:]
        var requestID: UUID?
        var failure: String?
        var failedReset = false
        var loading = false
        /// At least one load has finished — tells "nothing yet" apart from "nothing".
        var loaded = false
    }

    // A stable placeholder keeps the offscreen shells equal while other feeds load.
    @State private var waitingFeed = SectionFeed(loading: true)
    @State private var openingFeed = true

    private var opening: ProfileArrival? {
        guard let arrival, arrival.viewer == session.active?.did, arrival.author.did == actor else { return nil }
        return arrival
    }

    private var displayedProfile: ProfileViewDetailed? {
        if loadedScope == scope, let profile { return profile }
        // The post already carries a verified author identity. Mount the pager,
        // including its back and section gestures, before the network responds.
        return opening?.details ?? opening?.author
    }

    private func feed(for tab: ProfileTab) -> SectionFeed {
        if tab == .posts, openingFeed, let opening, sections[tab]?.loaded != true {
            if displayedProfile?.viewer?.blockedBy == true || displayedProfile?.viewer?.blocking != nil {
                return SectionFeed(loading: true)
            }
            guard opening.mode == settings.mediaMode, opening.safeOnly == (settings.nsfw == .sfw) else {
                return waitingFeed
            }
            var seen = Set<String>()
            var feed = SectionFeed(loading: true)
            feed.videoID = opening.openingID
            // Enough for the first viewport. Full pagination takes over in loadFeed.
            for row in opening.rows where row.item.post.author.did == actor {
                guard seen.insert(row.id).inserted, !interactions.isHidden(row.item.post.uri) else { continue }
                feed.items.append(row)
                if feed.items.count == 6 { break }
            }
            return feed
        }
        return sections[tab] ?? waitingFeed
    }

    private var isMe: Bool { session.isLoggedIn && displayedProfile?.did == session.activeDid }

    var body: some View {
        GeometryReader { geometry in
            let top = max(geometry.safeAreaInsets.top, geometry.frame(in: .global).minY)
            if let previewBarHeight {
                if let p = displayedProfile {
                    preview(p, barHeight: previewBarHeight, width: geometry.size.width, top: top + previewBarHeight)
                } else {
                    ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            } else {
                destination(width: geometry.size.width, top: top)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }

    private func preview(_ p: ProfileViewDetailed, barHeight: CGFloat, width: CGFloat, top: CGFloat) -> some View {
        // A read-only first viewport. No nested stack, toolbar registration,
        // paging recognizers or second profile task while the finger is down.
        VStack(spacing: 0) {
            Color.clear.frame(height: barHeight)
                .overlay {
                    HStack {
                        Image(systemName: "chevron.left").font(.headline)
                            .frame(width: 42, height: 42).background(.black.opacity(0.48), in: Circle())
                        Spacer()
                        Image(systemName: "ellipsis").font(.headline)
                            .frame(width: 35, height: 35).background(.black.opacity(0.48), in: Circle())
                    }
                    .foregroundStyle(.white).padding(.horizontal, 16)
                }
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    header(p, width: width)
                    tabBar(followsPager: false)
                    feedGrid(width: width, tab: .posts)
                }
            }
            .scrollDisabled(true)
        }
        .background(alignment: .top) {
            ProfileBanner(url: p.banner.flatMap(URL.init(string:)), layout: .init(width: width),
                          top: top, motion: headerMotion)
                .offset(y: barHeight - top)
        }
    }

    private var quickFollowTarget: ProfileViewBasic? {
        guard let viewer = session.active?.did, viewer == profileViewer,
              let author = profile?.basic, interactions.canQuickFollow(author, viewer: viewer) else { return nil }
        return author
    }

    private func destination(width: CGFloat, top: CGFloat) -> some View {
        Group {
            if let p = displayedProfile, profile != nil || error == nil {
                content(p, width: width)
                    .clipped()
                    .background(alignment: .top) {
                        ProfileBanner(url: p.banner.flatMap(URL.init(string:)), layout: .init(width: width),
                                      top: top, motion: headerMotion, refreshing: refreshRequest != nil)
                            .offset(y: -top)
                    }
            } else if let error {
                ErrorRetryView(message: error) { await reload() }
            } else {
                ProgressView()
            }
        }
        .navigationTitle("")
        .toolbarBackground(.hidden, for: .navigationBar)
        .toolbarColorScheme(.dark, for: .navigationBar)
        .onChange(of: profile?.did, initial: true) {
            if let profile, !isMe { ReadingLog.shared.profile(profile.basic) }
        }
        .onGeometryChange(for: Bool.self) { geometry in
            geometry.size.width > 0 && geometry.size.height > 0
        } action: { ready in
            // Drop the opaque overlay only after the real page has its first layout.
            if ready, let opening { slide?.appeared(opening) }
        }
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if let p = displayedProfile {
                ToolbarItem(placement: .topBarLeading) {
                    ProfileBarTitle(profile: p, motion: headerMotion,
                                    width: max(60, min(300, width - (quickFollowTarget == nil ? 160 : 246))))
                }
                .sharedBackgroundVisibility(.hidden)
            }
            if let profile {
                ToolbarItem(placement: .topBarTrailing) {
                    let target = quickFollowTarget
                    let viewer = profileViewer
                    ProfileBarActions(motion: headerMotion, canFollow: target != nil) {
                        guard let target, let viewer else { return }
                        Task { @MainActor in
                            // A stale tap must never toggle an existing follow off.
                            guard session.activeDid == viewer, quickFollowTarget?.did == target.did else { return }
                            await interactions.follow(profile: target, viewer: viewer, session: session)
                        }
                    } options: {
                        profileMenu(profile)
                    }
                }
                .sharedBackgroundVisibility(.hidden)
            }
        }
        .modifier(UnfollowConfirmation(request: $unfollow))
        .sheet(item: $profileShare) { $0 }
        .sheet(isPresented: $showingEdit) {
            if let profile {
                EditProfileSheet(profile: profile) { updated in
                    opening?.invalidateReuse()
                    self.profile = updated
                }
            }
        }
        .sheet(isPresented: $showingGoLive) {
            GoLiveSheet(initialURL: profile?.status?.liveURL?.absoluteString) {
                Task { await loadProfile() }
            }
        }
        .sheet(isPresented: $addingToList) {
            if let profile { AddToListSheet(actor: profile.basic) }
        }
        .onChange(of: settings.mediaMode.postFilter) { resetSections(all: false) }
        .onChange(of: settings.nsfw == .sfw) { resetSections(all: true) }
        .task(id: (profile ?? opening?.details)?.did) {
            // Some servers omit the inline summary. Start the fallback alongside
            // the feed, never inside the swipe preview or after feed pagination.
            let limit = 6
            guard let p = profile ?? opening?.details, p.viewer?.knownFollowers == nil,
                  let viewer = session.active?.did, viewer != p.did,
                  viewer == (profile == nil ? opening?.viewer : profileViewer),
                  let page = try? await session.withAuthRetry({ t in
                      try await BskyAPI.knownFollowers(t, actor: p.did, limit: limit)
                  }), !Task.isCancelled, session.active?.did == viewer,
                  page.subject == nil || page.subject?.did == p.did else { return }
            let total = page.cursor == nil && page.followers.count < limit
                ? Set(page.followers.map(\.did)).count : nil
            fallbackMutuals = ProfileMutuals(page.followers, total: total).map { (viewer, p.did, $0) }
        }
        .task(id: scope) {
            if loadedScope != scope {
                loadedScope = scope
                headerMotion = ProfileHeaderMotion()
                refreshRequest = nil
                loadedAt = nil
                profile = nil
                error = nil
                fallbackMutuals = nil
                openingFeed = true
                sections = [:]
                tab = .posts
                pageID = .posts
            }
            if let saved = router.pendingProfileSection, saved.actor == actor {
                router.pendingProfileSection = nil
                if let restored = ProfileTab(rawValue: saved.section),
                   restored != .likes || actor == session.activeDid {
                    pageID = restored
                    tab = restored
                }
            }
            router.profileSection = .init(actor: actor, section: tab.rawValue)
            // Returning from a post should not blank a page or throw away its cursor.
            if let loadedAt, Date.now.timeIntervalSince(loadedAt) < 60, profile != nil,
               tab == .boards ? boardsLoaded : sections[tab]?.loaded == true { return }
            boards = []
            boardCovers = [:]
            boardsLoaded = false
            boardsError = nil
            await reload(initial: profile == nil && openingFeed ? opening : nil)
        }
    }

    private func resetSections(all: Bool) {
        for key in Array(sections.keys) where all || key.followsPostTypeSetting {
            sections[key] = nil
        }
        let selected = tab
        guard selected != .boards, all || selected.followsPostTypeSetting else { return }
        Task { await loadFeed(selected, reset: true) }
    }

    private func openingPage(_ section: ProfileTab, initial: ProfileArrival? = nil) -> Task<BskyAPI.FeedPage, Error> {
        let subject = scope
        let filter = section.filter(mode: settings.mediaMode)
        return firstPages.request(for: subject, filter: filter) { [session] in
            guard session.active?.did == subject.viewer else { throw CancellationError() }
            if section == .posts, let initial, initial.requestedFilter == filter {
                return try await initial.posts()
            }
            return try await session.withAuthRetry { t in
                try await BskyAPI.authorFeed(t, actor: subject.actor, filter: filter)
            }
        }
    }

    private func reload(initial: ProfileArrival? = nil, refreshing: ProfileTab? = nil) async {
        let target = refreshing ?? tab
        feedGeneration += 1
        let generation = feedGeneration
        firstPages.reset()
        // A previous generation can no longer clear its own loading flags.
        for key in Array(sections.keys) where sections[key]?.loading == true {
            if sections[key]?.loaded == true { sections[key]?.loading = false }
            else { sections[key] = nil }
        }
        // Start the feed alongside the header, including for ordinary avatar taps.
        if target != .boards && target != .likes { _ = openingPage(target, initial: initial) }
        await loadProfile(initial: initial)
        guard !Task.isCancelled, generation == feedGeneration, loadedScope == scope, profile != nil else { return }
        let section = refreshing ?? tab
        if section == .boards {
            boardsLoaded = false
            await loadBoards(force: true)
        } else {
            await loadFeed(section, reset: true, initial: initial)
        }
        if !Task.isCancelled, generation == feedGeneration, error == nil { loadedAt = .now }
    }

    private func content(_ p: ProfileViewDetailed, width: CGFloat) -> some View {
        let tabs = availableTabs
        return ScrollView(.horizontal) {
            // Home's paging, with a real viewport for each vertical lazy stack.
            // Keep visited pages in place. Neither drag samples nor the landing
            // replace a feed or ask a horizontal stack for its full height.
            HStack(spacing: 0) {
                ForEach(tabs, id: \.self) { section in
                    verticalPage(p, width: width, section: section)
                        .containerRelativeFrame(.horizontal)
                        .zIndex(section == tab ? 1 : 0)
                        .accessibilityHidden(section != tab)
                        .id(section)
                }
            }
            .scrollTargetLayout()
            .background {
                ProfilePagerGate(pages: pages, section: tab, header: headerHeight,
                                 strip: stripHeight, origin: returnPost, prime: { next in
                    // Start just the shared first request, with no card mutations
                    // during the gesture. A cancelled swipe can reuse this page.
                    guard loadedScope == scope, profile != nil, sections[next] == nil,
                          next != .boards, next != .likes else { return }
                    _ = openingPage(next)
                }) { uri in
                    if tab == .posts, returnPost == uri { dismiss() }
                }
            }
        }
        .coordinateSpace(name: "profile-pager")
        .scrollTargetBehavior(.paging)
        .scrollPosition(id: $pageID, anchor: .center)
        .scrollIndicators(.hidden)
        .onScrollPhaseChange { previous, phase, context in
            pages.paging = phase == .interacting || phase == .decelerating || phase == .animating
            // A new touch can interrupt a coast without ever reaching idle.
            // Route the next gesture from the page actually under the finger.
            guard phase == .idle || (phase == .tracking && (previous == .decelerating || previous == .animating))
            else { return }
            let geo = context.geometry
            guard let index = ProfilePaging.landing(offset: geo.contentOffset.x + geo.contentInsets.leading,
                                                   width: geo.containerSize.width, count: tabs.count) else { return }
            tab = tabs[index]
        }
        .accessibilityIdentifier("profile-section-pager")
        .onDisappear { pages.paging = false }
        .onChange(of: scenePhase) { if scenePhase != .active { pages.paging = false } }
        .task(id: refreshRequest) {
            guard let section = refreshRequest else { return }
            defer { refreshRequest = nil }
            // Keep the visible cards and their scroll extent until the new page is ready.
            sections = sections.filter { $0.key == section }
            await reload(refreshing: section)
        }
        .task(id: continuationKey) {
            guard let key = continuationKey, let feed = sections[key.section] else { return }
            // Give the just-inserted cards a layout pass. A full viewport,
            // navigation, a new filter or another page cancels this task.
            do {
                try await Task.sleep(for: feed.continuation.delay)
                try await pages.waitForIdle()
            } catch { return }
            guard !Task.isCancelled, continuationKey == key else { return }
            await loadFeed(key.section, reset: false)
        }
        .onChange(of: tab) {
            showingViewSettings = false
            router.profileSection = .init(actor: actor, section: tab.rawValue)
            if tab == .boards {
                if !boardsLoaded { Task { await loadBoards() } }
            } else if sections[tab] == nil {
                let selected = tab
                Task { await loadFeed(selected, reset: true) }
            }
        }
        .overlay(alignment: .bottomTrailing) {
            QuickSettingsPanel(isOpen: showingViewSettings) {
                withAnimation(.snappy(duration: 0.18)) { showingViewSettings.toggle() }
            }
            .padding(.bottom, 8)
        }
    }

    private func verticalPage(_ p: ProfileViewDetailed, width: CGFloat, section: ProfileTab) -> some View {
        let active = section == tab
        let measuredHeight = headerHeight
        return ScrollView(.vertical) {
            LazyVStack(alignment: .leading, spacing: 0, pinnedViews: [.sectionHeaders]) {
                ZStack {
                    if active {
                        header(p, width: width)
                            .fixedProfileChrome()
                            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { headerHeight = $0 }
                    } else {
                        Color.clear.frame(height: headerHeight)
                    }
                }
                .frame(maxWidth: .infinity)
                Section {
                    sectionPage(width: width, section: section)
                        .environment(\.feedPlaybackActive, active)
                } header: {
                    ZStack {
                        if active {
                            tabBar(followsPager: true)
                                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { stripHeight = $0 }
                        } else {
                            Color.clear.frame(height: stripHeight)
                        }
                    }
                    .frame(maxWidth: .infinity)
                }
            }
            .background(ProfilePageLink(pages: pages, section: section))
            .dismissViewSettingsOnTap($showingViewSettings)
        }
        .scrollClipDisabled()
        .scrollEdgeEffectHidden(true, for: .top)
        .onScrollGeometryChange(for: ProfileHeaderSample?.self) { geo in
            guard active else { return nil }
            return ProfileHeaderSample(width: width, height: measuredHeight,
                                       offset: geo.contentOffset.y + geo.contentInsets.top)
        } action: { _, sample in
            guard let sample, section == tab else { return }
            headerMotion.update(offset: sample.offset, layout: sample.layout, height: sample.height)
        }
        .scrollDismissesKeyboard(.interactively)
        .onScrollGeometryChange(for: CGFloat.self) { geo in
            geo.containerSize.height - geo.contentInsets.top - geo.contentInsets.bottom
        } action: { _, height in if active { visibleHeight = height } }
        .onScrollGeometryChange(for: Bool.self) { geo in
            ProfilePaging.nearEnd(bottom: geo.visibleRect.maxY, height: geo.contentSize.height,
                                  viewport: geo.visibleRect.height)
        } action: { _, close in
            if close { nearBottom.insert(section) } else { nearBottom.remove(section) }
        }
        .onScrollPhaseChange { previous, phase, context in
            guard section == tab else { return }
            if phase == .interacting { showingViewSettings = false }
            let geo = context.geometry
            if refreshRequest == nil, ProfileHeaderLayout.releasedForRefresh(
                from: previous, to: phase, offset: geo.contentOffset.y + geo.contentInsets.top
            ) {
                refreshRequest = section
            }
        }
        .accessibilityAction(named: "Refresh profile") {
            if section == tab, refreshRequest == nil { refreshRequest = section }
        }
    }

    private var minimumBodyHeight: CGFloat { max(0, visibleHeight - stripHeight) }

    private func selectSection(_ target: ProfileTab) {
        guard target != tab, availableTabs.contains(target) else { return }
        pages.align(target, from: tab, header: headerHeight)
        pageID = target
        tab = target
    }

    /// Keep the existing post (and its scroll position) underneath the profile.
    /// A Flow post lives at the Home root rather than on its own pushed route.
    private var returnPost: String? {
        let path: [Destination] = switch router.tab {
        case .home, .compose, .messages: router.homePath
        case .profile: router.profilePath
        case .search: router.searchPath
        case .notifications: router.notificationsPath
        }
        guard case let .profile(current, entry)? = path.last, current == actor,
              entry === arrival, entry == nil || opening != nil else { return nil }
        if case let .post(uri, _)? = path.dropLast().last { return uri }
        guard path.count == 1, router.tab == .home, router.homePane == .immersive else { return nil }
        return opening?.post.uri ?? router.flowItem
    }

    @ViewBuilder
    private func sectionPage(width: CGFloat, section: ProfileTab) -> some View {
        if section == .boards {
            boardsSection
        } else {
            feedGrid(width: width, tab: section)
        }
    }

    private var availableTabs: [ProfileTab] {
        // Likes are only visible to their owner.
        ProfileTab.allCases.filter { $0 != .likes || isMe }
    }

    // Fixed equal slots keep every label visible, even with the owner's sixth tab.
    @Environment(\.layoutDirection) private var tabDirection
    private func tabBar(followsPager: Bool) -> some View {
        let tabs = availableTabs
        let index = tabs.firstIndex(of: tab) ?? 0
        let count = tabs.count
        let rtl = tabDirection == .rightToLeft
        return HStack(spacing: 0) {
            ForEach(tabs, id: \.self) { t in
                let selected = t == tab
                Button {
                    selectSection(t)
                } label: {
                    VStack(spacing: 4) {
                        Image(systemName: t.icon).font(.subheadline.weight(.semibold))
                        Text(t.label).font(.caption.weight(selected ? .bold : .medium))
                            .lineLimit(1).minimumScaleFactor(0.72)
                    }
                    .foregroundStyle(selected ? Color.primary : Color.secondary)
                    .frame(maxWidth: .infinity, minHeight: 52)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(t.label)
                .accessibilityIdentifier("profile-tab-\(t.label.lowercased())")
                .accessibilityAddTraits(t == tab ? [.isSelected] : [])
            }
        }
        .frame(maxWidth: .infinity)
        .dynamicTypeSize(...DynamicTypeSize.xLarge)
        .overlay(alignment: .bottom) { Divider() }
        .fixedProfileChrome(inPager: followsPager)
        .background {
            // Read the page origin independently from the fixed labels.
            // Only this layer moves. No drag samples enter profile state.
            GeometryReader { strip in
                Color.accentColor.opacity(0.13)
                    .overlay(alignment: .bottom) {
                        Capsule().fill(Color.accentColor).frame(height: 3).padding(.horizontal, 5)
                    }
                    .frame(width: strip.size.width / CGFloat(count))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .visualEffect { content, proxy in
                        let x = followsPager ? proxy.frame(in: .named("profile-pager")).minX : 0
                        let shift = ProfilePaging.highlightOffset(origin: x, width: proxy.size.width,
                                                                  index: index, count: count, rtl: rtl)
                        return content.offset(x: shift - x)
                    }
            }
            .allowsHitTesting(false)
        }
        .background { Color.canvas.fixedProfileChrome(inPager: followsPager) }
        .id("profile-tabs")
    }

    private func header(_ p: ProfileViewDetailed, width: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: ProfileHeaderLayout.spacing) {
            Color.clear.frame(height: ProfileHeaderLayout(width: width).banner)
                .overlay(alignment: .bottomLeading) {
                    AvatarView(url: p.avatar, size: 76)
                        .overlay(Circle().strokeBorder(.background, lineWidth: 3))
                        .offset(x: 14, y: ProfileHeaderLayout.avatarLift)
                }
                .padding(.bottom, ProfileHeaderLayout.avatarLift)

            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 5) {
                            Text(p.name).font(.title3.weight(.bold))
                            VerifiedBadge(verification: p.verification, size: 17)
                            if p.status?.isLive == true { LiveBadge() }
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
                    PostTextView(text: desc, facets: RichText.localFacets(in: desc), font: .subheadline)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }

                ProfileLinkRow(profile: p)

                if p.status?.isLive == true, let liveURL = p.status?.liveURL {
                    Link(destination: liveURL) {
                        Label(liveURL.host() ?? "Watch live", systemImage: "dot.radiowaves.left.and.right")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.red)
                            .lineLimit(1)
                    }
                }

                if let row = mutuals(for: p) {
                    knownFollowersRow(row, subject: p.did)
                }

                if session.isLoggedIn, !isMe, p.viewer?.blockedBy != true, p.viewer?.blocking == nil {
                    profileActions(p)
                        .padding(.top, 6)
                        .padding(.bottom, ProfileHeaderLayout.spacing)
                }
            }
            .padding(.horizontal, 14)
        }
    }

    private func statText(_ n: Int?, _ label: String) -> some View {
        HStack(spacing: 4) {
            Text(n.map { compactCount($0) } ?? "–").font(.subheadline.weight(.semibold))
            Text(label).foregroundStyle(.secondary)
        }
    }

    private func profileActions(_ p: ProfileViewDetailed) -> some View {
        HStack(spacing: 10) {
            let policy = p.associated?.chat?.allowIncoming
            if policy != "none" && (policy != "following" || p.viewer?.followedBy != nil) {
                Button {
                    Task { await openChat(p) }
                } label: {
                    Text("Message")
                        .frame(maxWidth: .infinity, minHeight: 42)
                        .overlay(Capsule().strokeBorder(.secondary.opacity(0.45), lineWidth: 1))
                        .contentShape(Capsule())
                }
            }
            ProfileFollowButton(profile: p.basic, unfollow: $unfollow) { following in
                Text(following ? "Following" : "Follow")
                    .foregroundStyle(following ? Color.primary : Color.canvas)
                    .frame(maxWidth: .infinity, minHeight: 42)
                    .background(following ? Color.clear : Color.primary, in: Capsule())
                    .overlay(Capsule().strokeBorder(.secondary.opacity(following ? 0.45 : 0), lineWidth: 1))
                    .contentShape(Capsule())
            }
            .accessibilityIdentifier("profile-header-follow")
        }
        .buttonStyle(.plain)
        .font(.subheadline.weight(.semibold))
    }

    @ViewBuilder
    private func profileMenu(_ p: ProfileViewDetailed) -> some View {
        if isMe {
            Button("Private library", systemImage: "books.vertical") { router.push(.library(.home)) }
            Divider()
        }
        if session.isLoggedIn && !isMe {
            ProfileFollowButton(profile: p.basic, unfollow: $unfollow) { following in
                Label(following ? "Unfollow" : "Follow",
                      systemImage: following ? "person.fill.checkmark" : "person.badge.plus")
            }
            Divider()
        }
        if let url = bskyAppUrl(forProfile: p.handle) {
            Button { profileShare = URLShareSheet(url: url) } label: { Label("Share profile", image: "SharePlane") }
            Button { UIPasteboard.general.url = url } label: { Label("Copy link", systemImage: "link") }
            Link(destination: url) { Label("Open in Bluesky", systemImage: "safari") }
        }
        if isMe {
            Divider()
            if p.status?.isLive == true {
                Button(role: .destructive) {
                    Task { await endLive() }
                } label: {
                    Label(liveBusy ? "Ending…" : "End live", systemImage: "dot.radiowaves.left.and.right")
                }
                .disabled(liveBusy)
                Button {
                    showingGoLive = true
                } label: {
                    Label("Update live link", systemImage: "pencil")
                }
            } else {
                Button {
                    showingGoLive = true
                } label: {
                    Label("Go live…", systemImage: "dot.radiowaves.left.and.right")
                }
            }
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
            Button { router.push(.lists(actor: p.did)) } label: {
                Label("Lists", systemImage: "list.bullet.rectangle")
            }
            Button { router.push(.starterPacks(actor: p.did)) } label: {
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
                    opening?.invalidateReuse()
                    if p.viewer?.muted == true {
                        try? await session.withAuthRetry { t in try await BskyAPI.unmuteActor(t, actor: p.did) }
                    } else {
                        InteractionStore.shared.matches.exclude(author: p.did)
                        try? await session.withAuthRetry { t in try await BskyAPI.muteActor(t, actor: p.did) }
                    }
                    session.friendActivity.clear()
                    await loadProfile()
                }
            } label: {
                Label(p.viewer?.muted == true ? "Unmute account" : "Mute account", systemImage: "speaker.slash")
            }
            Button(role: .destructive) {
                Task {
                    opening?.invalidateReuse()
                    if let blockUri = p.viewer?.blocking {
                        try? await session.withAuthRetry { t in try await BskyAPI.deleteRecord(t, atUri: blockUri) }
                    } else if let did = session.activeDid {
                        InteractionStore.shared.matches.exclude(author: p.did)
                        _ = try? await session.withAuthRetry { t in try await BskyAPI.block(t, did: did, subject: p.did) }
                    }
                    session.friendActivity.clear()
                    await loadProfile()
                }
            } label: {
                Label(p.viewer?.blocking != nil ? "Unblock account" : "Block account", systemImage: "hand.raised")
            }
        }
    }

    private func endLive() async {
        guard let did = session.activeDid else { return }
        opening?.invalidateReuse()
        liveBusy = true
        defer { liveBusy = false }
        do {
            try await session.withAuthRetry { t in try await BskyAPI.clearLiveStatus(t, did: did) }
            if var p = profile {
                p.status = nil
                profile = p
            }
        } catch {
            // Menu has nowhere to show an error; refresh so the badge stays honest.
            await loadProfile()
        }
    }

    private func mutuals(for p: ProfileViewDetailed) -> ProfileMutuals? {
        guard let viewer = session.active?.did, viewer != p.did,
              viewer == (profile == nil ? opening?.viewer : profileViewer) else { return nil }
        // The prepared profile already has this summary during a swipe. Use the
        // very same data after arrival rather than inserting a second row later.
        if let summary = p.viewer?.knownFollowers {
            return ProfileMutuals(summary.followers, total: summary.count)
        }
        guard let fallbackMutuals, fallbackMutuals.viewer == viewer,
              fallbackMutuals.subject == p.did else { return nil }
        return fallbackMutuals.row
    }

    private func knownFollowersRow(_ row: ProfileMutuals, subject: String) -> some View {
        Button {
            router.push(.followers(actor: subject))
        } label: {
            HStack(spacing: 10) {
                HStack(spacing: -7) {
                    ForEach(row.avatars) { follower in
                        AvatarView(url: follower.avatar, size: 32)
                            .overlay(Circle().strokeBorder(.background, lineWidth: 1.5))
                    }
                }
                .accessibilityHidden(true)
                Text(row.label)
                    .font(.subheadline)
                    .foregroundStyle(.primary)
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("profile-known-followers")
    }

    private func openChat(_ p: ProfileViewDetailed) async {
        guard let convo = try? await session.withChatRetry({ t in
            try await BskyAPI.convoForMembers(t, members: [p.did])
        }) else { return }
        router.push(.convo(id: convo.id, title: p.name))
    }

    private struct ContinuationKey: Equatable {
        let section: ProfileTab
        let feedID: UUID
        let cursor: String
    }

    private var continuationKey: ContinuationKey? {
        guard refreshRequest != tab, let feed = sections[tab], feed.loaded,
              let cursor = feed.continuation.demand(active: scenePhase == .active && previewBarHeight == nil,
                                                     nearEnd: nearBottom.contains(tab), empty: feed.items.isEmpty,
                                                     failed: feed.failure != nil) else { return nil }
        return ContinuationKey(section: tab, feedID: feed.videoID, cursor: cursor)
    }

    private func feedGrid(width containerWidth: CGFloat, tab: ProfileTab) -> some View {
        let current = feed(for: tab)
        let preview = previewBarHeight != nil
        return VStack(spacing: 0) {
            ProfileCards(feed: current, section: tab, width: containerWidth, preview: preview) {
                sectionPlaceholder(tab: tab, current: current)
            }
            .equatable()
            if !preview {
                if let failure = current.failure {
                    VStack(spacing: 8) {
                        Text(failure).font(.footnote).foregroundStyle(.secondary)
                        Button("Retry") {
                            Task { await loadFeed(tab, reset: current.failedReset) }
                        }
                    }
                    .padding()
                } else if refreshRequest != tab && (current.loading || (current.cursor != nil && current.items.isEmpty)) {
                    ProgressView().frame(height: 44)
                }
            }
        }
        .environment(\.profileVideos, ProfileVideoSource(id: current.videoID) { [tab, viewer = session.activeDid] uri in
            await nextVideo(after: uri, in: tab, viewer: viewer)
        })
        // Never shorter than the screen below the strip: a short section can't drag a
        // scrolled-away header back into view when you switch to it.
        .frame(maxWidth: .infinity, minHeight: minimumBodyHeight, alignment: .top)
        .background(PostSurface.homeBackdrop, ignoresSafeAreaEdges: [])
    }

    private func nextVideo(after uri: String, in section: ProfileTab, viewer: String?) async -> PostView? {
        let generation = feedGeneration
        // Reuse the same filtered section, fetching at most one more page of
        // profile results per swipe. A long run of photos must not trigger a crawl.
        for pass in 0...1 {
            guard !Task.isCancelled, session.activeDid == viewer, generation == feedGeneration,
                  let state = sections[section],
                  let current = state.firstByURI[uri] else { return nil }
            if let post = ProfileVideoSelection.next(after: current, in: state.items.lazy.map(\.item),
                                                     firstByURI: state.firstByURI,
                                                     allowSensitive: settings.nsfw == .nsfw,
                                                     isHidden: { interactions.isHidden($0) }) {
                return post
            }
            guard pass == 0, state.cursor != nil, !state.loading else { return nil }
            await loadFeed(section, reset: false)
        }
        return nil
    }

    @ViewBuilder
    private func sectionPlaceholder(tab: ProfileTab, current: SectionFeed) -> some View {
        if current.loaded && current.cursor == nil && current.failure == nil && !current.loading {
            let empty = tab == .posts && !settings.mediaMode.isMediaOnly ? "No posts" : tab.emptyTitle
            ContentUnavailableView(empty, systemImage: tab.icon)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 48)
        } else if previewBarHeight != nil {
            ProgressView().frame(maxWidth: .infinity).padding(.vertical, 48)
        }
    }

    // MARK: Data

    private func loadProfile(initial: ProfileArrival? = nil) async {
        // Pull-to-refresh and account changes supersede the short return cache.
        if initial == nil { opening?.invalidateReuse() }
        let generation = feedGeneration
        let subject = scope
        do {
            let result: ProfileViewDetailed
            if let initial {
                result = try await initial.header()
                guard opening === initial else { return }
            } else {
                result = try await session.withAuthRetry { [actor] t in try await BskyAPI.profile(t, actor: actor) }
            }
            guard !Task.isCancelled, generation == feedGeneration, loadedScope == subject, scope == subject else { return }
            profileViewer = subject.viewer
            profile = result
            error = nil
        } catch {
            guard !Task.isCancelled, generation == feedGeneration, loadedScope == subject, scope == subject else { return }
            self.error = friendlyError(error)
        }
    }

    private func loadFeed(_ section: ProfileTab, reset: Bool, initial: ProfileArrival? = nil) async {
        guard section != .boards, loadedScope == scope, !Task.isCancelled,
              sections[section]?.loading != true else { return }
        let cursor = reset ? nil : sections[section]?.cursor
        guard reset || cursor != nil else { return }

        let subject = scope
        let generation = feedGeneration
        let request = UUID()
        let mode = settings.mediaMode
        let safeOnly = settings.nsfw == .sfw
        let filter = section.filter(mode: mode)
        var pending = sections[section] ?? SectionFeed()
        pending.requestID = request
        pending.failure = nil
        pending.loading = true
        sections[section] = pending

        // A stale response cannot publish into a replacement feed, even when
        // the viewer toggles a filter off and back on during the request.
        func current() -> Bool {
            generation == feedGeneration && loadedScope == subject && subject == scope &&
                sections[section]?.requestID == request
        }
        defer {
            if current() {
                sections[section]?.loading = false
                sections[section]?.requestID = nil
            }
        }
        do {
            let page: BskyAPI.FeedPage
            if section == .likes {
                page = try await session.withAuthRetry { [actor] t in
                    try await BskyAPI.actorLikes(t, actor: actor, cursor: cursor)
                }
            } else if let cursor {
                page = try await session.withAuthRetry { [actor] t in
                    try await BskyAPI.authorFeed(t, actor: actor, filter: filter, cursor: cursor)
                }
            } else {
                page = try await openingPage(section).value
            }
            guard current() else { return }
            let rows: [ProfileRowData]
            if section == .posts, reset, let initial, initial.page != nil,
               initial.mode == mode, initial.safeOnly == safeOnly, initial.requestedFilter == filter {
                rows = initial.rows
            } else {
                rows = try await section.prepare(page.feed, mode: mode, safeOnly: safeOnly)
            }
            try await pages.waitForIdle()
            guard !Task.isCancelled, current() else { return }
            // Apply the whole page in a single observable write. Copying the
            // dictionary and the accumulated feed for each row stalls long feeds.
            var result = reset ? SectionFeed() : pending
            let oldCount = result.items.count
            for row in rows where !interactions.isHidden(row.item.post.uri) && result.seen.insert(row.id).inserted {
                let uri = row.item.post.uri
                if result.firstByURI[uri] == nil { result.firstByURI[uri] = result.items.count }
                result.items.append(row)
            }
            result.continuation.advance(to: page.cursor, added: result.items.count - oldCount)
            result.loaded = true
            result.loading = false
            result.requestID = nil
            sections[section] = result
            if section == .posts { openingFeed = false }
        } catch {
            guard current(), !Task.isCancelled else { return }
            if section == .posts { openingFeed = false }
            sections[section]?.failedReset = reset
            sections[section]?.failure = friendlyError(error)
        }
    }

    private func loadBoards(force: Bool = false) async {
        if !force && boardsLoaded { return }
        guard !boardsLoading else { return }
        boardsLoading = true
        defer { boardsLoading = false }
        do {
            if isMe {
                let store = BoardsStore.shared
                if force { await store.load(session: session) } else { await store.loadIfNeeded(session: session) }
                boards = store.boards
                boardsError = store.error
            } else {
                let did: String
                if let known = profile?.did {
                    did = known
                } else if actor.hasPrefix("did:") {
                    did = actor
                } else {
                    did = try await BskyAPI.resolveHandle(session.transport, handle: actor)
                }
                boards = try await ArtboardAPI.list(forDid: did, viewerDid: session.activeDid)
                boardsError = nil
            }
            boardsLoaded = true
            await loadBoardCovers()
        } catch {
            boardsError = friendlyError(error)
            boardsLoaded = true
        }
    }

    /// First saved post's thumbnail as the board cover.
    private func loadBoardCovers() async {
        let request = BoardCoverRequest(boards, excluding: boardCovers)
        let loaded = await request.load(session.transport)
        guard !loaded.isEmpty else { return }
        boardCovers.merge(loaded) { current, _ in current }
    }

    @ViewBuilder
    private var boardsSection: some View {
        Group {
            if boards.isEmpty {
                boardsPlaceholder
            } else {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 160), spacing: 12)], spacing: 12) {
                    ForEach(boards) { board in
                        Button {
                            router.push(.board(did: board.did, rkey: board.rkey))
                        } label: {
                            VStack(alignment: .leading, spacing: 6) {
                                ZStack {
                                    if let cover = boardCovers[board.uri] {
                                        CachedImage(url: cover, targetWidth: 200)
                                    } else {
                                        Rectangle().fill(.quaternary)
                                            .overlay(Image(systemName: "rectangle.stack")
                                                .font(.title2).foregroundStyle(.secondary))
                                    }
                                }
                                .frame(height: 120)
                                .clipShape(RoundedRectangle(cornerRadius: 12))
                                HStack(spacing: 4) {
                                    if board.isPrivate { Image(systemName: "lock.fill").font(.caption2) }
                                    Text(board.title).font(.subheadline.weight(.medium)).lineLimit(1)
                                }
                                Text("\(board.items.count) posts")
                                    .font(.caption2).foregroundStyle(.secondary)
                            }
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
            }
        }
        .frame(maxWidth: .infinity, minHeight: minimumBodyHeight, alignment: .top)
    }

    @ViewBuilder
    private var boardsPlaceholder: some View {
        VStack(spacing: 14) {
            if boardsLoading || !boardsLoaded {
                ProgressView()
            } else if let boardsError {
                ContentUnavailableView("Couldn't load boards", systemImage: "exclamationmark.triangle",
                                       description: Text(boardsError))
            } else {
                ContentUnavailableView(ProfileTab.boards.emptyTitle, systemImage: ProfileTab.boards.icon,
                                       description: Text(isMe
                                        ? "Save a post from the feed to create your first board."
                                        : "This user has no public boards."))
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 48)
    }
}

private struct ProfileCards<Placeholder: View>: View, Equatable {
    typealias Tab = ProfileScreen.ProfileTab
    let feed: ProfileScreen.SectionFeed
    let section: Tab
    let width: CGFloat
    let preview: Bool
    var preload = MediaPreloader()
    @ViewBuilder let placeholder: () -> Placeholder
    @Environment(AppSettings.self) private var settings

    // Within a feed generation rows are immutable and append-only. A reset
    // replaces videoID even when refreshing the same number of posts.
    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.feed.videoID == rhs.feed.videoID &&
        lhs.feed.items.count == rhs.feed.items.count && lhs.section == rhs.section &&
        lhs.width == rhs.width && lhs.preview == rhs.preview &&
        (!lhs.feed.items.isEmpty || (lhs.feed.loading == rhs.feed.loading &&
            lhs.feed.loaded == rhs.feed.loaded && lhs.feed.failure == rhs.feed.failure &&
            lhs.feed.cursor == rhs.feed.cursor))
    }

    var body: some View {
        let mode = settings.mediaMode
        let safeOnly = settings.nsfw == .sfw
        let follows = section.followsPostTypeSetting
        let hidden = InteractionStore.shared.hiddenURIs
        let cache = feed.visibleRows
        let visible = cache.update(feed.items, source: feed.videoID, mode: mode, safeOnly: safeOnly,
                                   followsMode: follows, hidden: hidden)
        if visible.isEmpty {
            placeholder()
        } else {
            VStack(spacing: 0) {
                if section.isSingleColumn {
                    LazyVStack(spacing: 0) {
                        ForEach(visible.enumerated(), id: \.element.id) { index, row in
                            ProfilePostRow(item: row.item)
                                .environment(\.hasReplyBelow, index + 1 < visible.count &&
                                    row.item.hasDirectReply(visible[index + 1].item))
                                .onChange(of: preload.trigger(index: index, count: visible.count, width: 420,
                                                             layout: .profile, enabled: !preview), initial: true) { _, trigger in
                                    preload.update(trigger) { visible[$0].item.post }
                                }
                                .onAppear {
                                    if !preview {
                                        TranslationStore.shared.prefetch(visible.dropFirst(index + 1).lazy.map { $0.item.post },
                                                                         allowSensitive: settings.nsfw != .sfw)
                                    }
                                }
                                .background(PostSurface.homePreview, ignoresSafeAreaEdges: [])
                                .padding(.top, index == 0 || row.item.isConnected(to: visible[index - 1].item) ? 0 : 4)
                        }
                    }
                    .onDisappear { preload.stop() }
                    .environment(\.loadedThreadRoots, cache.roots)
                    .padding(.bottom, 8)
                } else {
                    MasonryColumns(items: visible, containerWidth: width,
                                   onReachEnd: nil, threadRoots: cache.roots,
                                   appendScope: cache.scope, trustedPrefix: true, packing: feed.packing,
                                   preloadEnabled: !preview) { row, w in
                        PostCardView(item: row.item, width: w, profilePreview: preview, profileCard: true)
                    }
                    .padding(.vertical, 8)
                }
            }
        }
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

/// Go Live: write `app.bsky.actor.status` with a duration and a stream link. Bluesky's app only
/// shows the LIVE badge when the link's host is on their allow-list, so we require one of those.
private struct GoLiveSheet: View {
    var initialURL: String? = nil
    var onDone: () -> Void

    @Environment(SessionStore.self) private var session
    @Environment(\.dismiss) private var dismiss

    @State private var urlText = ""
    @State private var durationMinutes = 60
    @State private var busy = false
    @State private var error: String?

    private static let durations: [(label: String, minutes: Int)] = [
        ("15 minutes", 15),
        ("30 minutes", 30),
        ("1 hour", 60),
        ("2 hours", 120),
        ("4 hours", 240),
    ]

    private var parsedURL: URL? {
        let trimmed = urlText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if let url = URL(string: trimmed), url.scheme != nil { return url }
        return URL(string: "https://\(trimmed)")
    }

    private var hostOK: Bool {
        guard let url = parsedURL else { return false }
        return BskyAPI.isAllowedLiveHost(url)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("https://twitch.tv/…", text: $urlText)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                } header: {
                    Text("Stream link")
                } footer: {
                    Text("Required so Bluesky and other clients show you as live. Twitch, YouTube, Streamplace, Bluecast, Substack, and Beehiiv work.")
                }

                Section("How long") {
                    Picker("Duration", selection: $durationMinutes) {
                        ForEach(Self.durations, id: \.minutes) { item in
                            Text(item.label).tag(item.minutes)
                        }
                    }
                    .pickerStyle(.inline)
                    .labelsHidden()
                }

                if let error {
                    Label(error, systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.red)
                }
            }
            .navigationTitle("Go live")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(busy ? "Starting…" : "Go live") { Task { await goLive() } }
                        .disabled(busy || !hostOK)
                }
            }
            .onAppear {
                if urlText.isEmpty, let initialURL { urlText = initialURL }
            }
        }
    }

    private func goLive() async {
        guard let did = session.activeDid, let url = parsedURL, hostOK else { return }
        busy = true
        defer { busy = false }
        error = nil
        do {
            let card = await LinkCardFetcher.card(for: url)
                ?? LinkCard(uri: url.absoluteString,
                            title: url.host() ?? "Live",
                            description: "")
            try await session.withAuthRetry { t in
                try await BskyAPI.setLiveStatus(
                    t, did: did, durationMinutes: durationMinutes,
                    linkURI: card.uri, linkTitle: card.title,
                    linkDescription: card.description, linkThumb: card.thumbData)
            }
            onDone()
            dismiss()
        } catch {
            self.error = friendlyError(error)
        }
    }
}

/// The screen owns the prompt so it survives the menu closing or a row recycling.
private struct UnfollowConfirmation: ViewModifier {
    @Binding var request: InteractionStore.UnfollowRequest?
    @Environment(SessionStore.self) private var session

    func body(content: Content) -> some View {
        content
            .alert(item: $request) { target in
                Alert(title: Text("Unfollow @\(target.profile.handle)?"),
                      primaryButton: .destructive(Text("Unfollow")) {
                          Task { await InteractionStore.shared.confirmUnfollow(target, session: session) }
                      },
                      secondaryButton: .cancel())
            }
            .onChange(of: session.activeDid) { request = nil }
    }
}

private struct ProfileFollowButton<Label: View>: View {
    let profile: ProfileViewBasic
    @Binding var unfollow: InteractionStore.UnfollowRequest?
    @ViewBuilder let label: (Bool) -> Label
    @Environment(SessionStore.self) private var session

    var body: some View {
        let store = InteractionStore.shared
        let viewer = session.activeDid
        let uri = store.followUri(for: profile)
        Button {
            guard let viewer, viewer == session.activeDid else { return }
            if let uri {
                guard let request = store.unfollowRequest(for: profile, viewer: viewer),
                      request.id == uri else { return }
                unfollow = request
            } else {
                Task { await store.follow(profile: profile, viewer: viewer, session: session) }
            }
        } label: {
            label(uri != nil)
        }
        .disabled(uri == "pending")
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
    @State private var unfollow: InteractionStore.UnfollowRequest?

    var body: some View {
        List {
            ForEach(users) { user in
                HStack(spacing: 10) {
                    Button {
                        router.push(.profile(actor: user.did))
                    } label: {
                        HStack(spacing: 10) {
                            AvatarView(url: user.avatar, size: 40)
                            VStack(alignment: .leading, spacing: 2) {
                                AuthorNameView(author: user, font: .subheadline.weight(.medium))
                                Text("@\(user.handle)").font(.caption).foregroundStyle(.secondary).lineLimit(1)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    if session.isLoggedIn && user.did != session.activeDid {
                        ProfileFollowButton(profile: user, unfollow: $unfollow) { following in
                            Text(following ? "Following" : "Follow")
                        }
                        .buttonStyle(.bordered)
                        .font(.caption)
                    }
                }
            }
            if cursor != nil || users.isEmpty {
                ProgressView()
                    .frame(maxWidth: .infinity)
                    .onAppear { Task { await load() } }
            }
        }
        .listStyle(.plain)
        .modifier(UnfollowConfirmation(request: $unfollow))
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

/// Capture eligibility on touch down, before any scroll-position callbacks.
struct ProfileReturn {
    let eligible: Bool

    init<ID: Hashable>(start: ID, first: ID?, album: Bool, fromPost: Bool) {
        eligible = start == first && !album && fromPost
    }

    func accepts(_ delta: CGSize, velocity: CGFloat = 0) -> Bool {
        guard eligible, velocity >= -100, delta.width > 1.5 * abs(delta.height) else { return false }
        return delta.width >= 80 || (delta.width >= 24 && velocity > 560)
    }
}

// Cancel horizontal displacement in the render layer only. The active
// header and pinned strip stay stationary while both feeds move underneath.
private extension View {
    func fixedProfileChrome(inPager: Bool = true) -> some View {
        visualEffect { content, proxy in
            content.offset(x: inPager ? -proxy.frame(in: .named("profile-pager")).minX : 0)
        }
    }
}

@MainActor
private final class ProfilePages {
    typealias Tab = ProfileScreen.ProfileTab
    private let views = NSMapTable<NSString, UIScrollView>.strongToWeakObjects()

    func register(_ scroll: UIScrollView, for tab: Tab) {
        scroll.delaysContentTouches = false
        views.setObject(scroll, forKey: tab.rawValue as NSString)
    }

    func view(_ tab: Tab) -> UIScrollView? { views.object(forKey: tab.rawValue as NSString) }

    private var waiting: [CheckedContinuation<Void, Never>] = []
    var paging = false {
        didSet {
            guard !paging else { return }
            let ready = waiting
            waiting.removeAll()
            for continuation in ready { continuation.resume() }
        }
    }

    func waitForIdle() async throws {
        while paging {
            try Task.checkCancellation()
            await withCheckedContinuation { waiting.append($0) }
        }
        try Task.checkCancellation()
    }

    // Do this once at gesture start. No scroll-offset binding writes on each frame.
    func align(_ target: Tab, from source: Tab, header: CGFloat) {
        guard let current = view(source), let next = view(target), next !== current else { return }
        let inset = next.adjustedContentInset
        let y = ProfileSectionLayout.aligned(current: current.bounds.minY + current.adjustedContentInset.top,
                                             previous: next.bounds.minY + inset.top, header: header,
                                             height: next.contentSize.height,
                                             viewport: next.bounds.height - inset.top - inset.bottom)
        if abs(next.bounds.minY + inset.top - y) > 0.5 {
            next.setContentOffset(CGPoint(x: next.contentOffset.x, y: y - inset.top), animated: false)
        }
    }
}

private struct ProfilePageLink: UIViewRepresentable {
    let pages: ProfilePages
    let section: ProfileScreen.ProfileTab

    final class Probe: UIView {
        var attach: ((UIScrollView) -> Void)?
        override func didMoveToWindow() {
            super.didMoveToWindow()
            guard window != nil else { return }
            var node = superview
            while let view = node, !(view is UIScrollView) { node = view.superview }
            if let scroll = node as? UIScrollView { attach?(scroll) }
        }
    }

    func makeUIView(context: Context) -> Probe {
        let probe = Probe()
        probe.isUserInteractionEnabled = false
        probe.attach = { [weak pages, section] scroll in pages?.register(scroll, for: section) }
        return probe
    }

    func updateUIView(_ view: Probe, context: Context) {}
}

/// The native pager owns the entire drag and deceleration. This recognizer
/// only reserves non-page gestures and the first page's return to a post.
private struct ProfilePagerGate: UIViewRepresentable {
    let pages: ProfilePages
    let section: ProfileScreen.ProfileTab
    let header: CGFloat
    let strip: CGFloat
    let origin: String?
    let prime: (ProfileScreen.ProfileTab) -> Void
    let pop: (String) -> Void

    func makeUIView(context: Context) -> ProfilePageLink.Probe {
        let probe = ProfilePageLink.Probe()
        probe.isUserInteractionEnabled = false
        probe.attach = { [weak coordinator = context.coordinator] in coordinator?.install($0) }
        return probe
    }

    func updateUIView(_ view: ProfilePageLink.Probe, context: Context) {
        context.coordinator.config = self
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }
    static func dismantleUIView(_ view: ProfilePageLink.Probe, coordinator: Coordinator) { coordinator.remove() }

    @MainActor final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        var config: ProfilePagerGate
        private weak var scroll: UIScrollView?
        private weak var pan: UIPanGestureRecognizer?
        private weak var album: UIScrollView?
        private var reserved = false
        private var returning: String?

        init(_ config: ProfilePagerGate) { self.config = config }

        func install(_ owner: UIScrollView) {
            if owner === scroll, pan != nil { return }
            remove()
            owner.bounces = false
            owner.delaysContentTouches = false
            let recognizer = UIPanGestureRecognizer(target: self, action: #selector(handle(_:)))
            recognizer.maximumNumberOfTouches = 1
            recognizer.allowedScrollTypesMask = .continuous
            recognizer.delegate = self
            recognizer.cancelsTouchesInView = false
            recognizer.delaysTouchesBegan = false
            recognizer.delaysTouchesEnded = false
            owner.addGestureRecognizer(recognizer)
            scroll = owner
            pan = recognizer
        }

        func remove() {
            if let pan { pan.view?.removeGestureRecognizer(pan) }
            pan = nil
            scroll = nil
        }

        func gestureRecognizer(_ gesture: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
            returning = nil
            album = nil
            reserved = true
            guard let scroll, let page = config.pages.view(config.section) else { return true }
            let point = touch.location(in: page)
            guard point.y >= max(config.header, page.bounds.minY + page.adjustedContentInset.top) + config.strip,
                  touch.location(in: scroll).x - scroll.bounds.minX > 24,
                  !SwipeToPopExemptions.shared.contains(touch.location(in: nil)) else { return true }
            var node = touch.view
            while let view = node, view !== page, view !== scroll {
                if view is UISlider { return true }
                if let inner = view as? UIScrollView,
                   inner.contentSize.width > inner.bounds.width + 1 || inner.alwaysBounceHorizontal {
                    album = inner
                    break
                }
                node = view.superview
            }
            reserved = false
            return true
        }

        func gestureRecognizerShouldBegin(_ gesture: UIGestureRecognizer) -> Bool {
            guard let scroll, let pan else { return false }
            let v = pan.velocity(in: scroll)
            if reserved || abs(v.x) <= abs(v.y) { return true }
            if let album {
                let left = -album.adjustedContentInset.left
                let right = max(left, album.contentSize.width - album.bounds.width + album.adjustedContentInset.right)
                if album.isDecelerating || (v.x > 0 ? album.contentOffset.x > left + 2 : album.contentOffset.x < right - 2) {
                    return true
                }
            }
            if v.x > 0 && config.section == .posts {
                if album == nil { returning = config.origin }
                return true
            }
            let tabs = ProfileScreen.ProfileTab.allCases
            if let index = tabs.firstIndex(of: config.section) {
                let destination = index + (v.x < 0 ? 1 : -1)
                if tabs.indices.contains(destination) {
                    let target = tabs[destination]
                    config.pages.align(target, from: config.section, header: config.header)
                    config.prime(target)
                }
            }
            return false
        }

        func gestureRecognizer(_ gesture: UIGestureRecognizer,
                               shouldBeRequiredToFailBy other: UIGestureRecognizer) -> Bool {
            other === scroll?.panGestureRecognizer
        }

        func gestureRecognizer(_ gesture: UIGestureRecognizer,
                               shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
            other !== scroll?.panGestureRecognizer
        }

        @objc private func handle(_ gesture: UIPanGestureRecognizer) {
            // The system's interactive pop already tracks the finger. Never
            // race it with a second dismiss, even when the user reverses it.
            guard gesture.state == .ended, let returning, returning == config.origin,
                  let scroll, let controller = scroll.pushedController,
                  let nav = controller.navigationController, nav.topViewController === controller,
                  nav.transitionCoordinator == nil else { return }
            let velocity = gesture.velocity(in: scroll.window).x
            let delta = gesture.translation(in: scroll.window)
            if ProfileReturn(start: config.section, first: .posts, album: album != nil, fromPost: true)
                .accepts(CGSize(width: delta.x, height: delta.y), velocity: velocity) {
                config.pop(returning)
            }
        }
    }
}
