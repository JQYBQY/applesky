import SwiftUI

struct NotificationsScreen: View {
    @Environment(SessionStore.self) private var session
    @Environment(Router.self) private var router
    @State private var motion = TwoPageMotion()
    @State private var pageID: NotificationPage?
    var pushed = false
    var active = true

    private var selection: Binding<NotificationPage> {
        Binding(get: { NotificationPage.restored(router.notificationFilter) },
                set: { router.notificationFilter = $0.rawValue })
    }

    var body: some View {
        Group {
            if session.isLoggedIn, router.viewer == session.activeDid {
                VStack(spacing: 0) {
                    if !pushed {
                        tabs
                            .frame(maxWidth: .infinity)
                            .padding(.horizontal, 52)
                            .overlay(alignment: .trailing) {
                                settingsLink
                                    .buttonStyle(.glass).buttonBorderShape(.circle)
                                    .frame(width: 44, height: 44)
                                    .padding(.trailing, 8)
                            }
                            .overlay(alignment: .bottom) { Divider() }
                    }
                    GeometryReader { proxy in
                        let page = selection.wrappedValue
                        ScrollView(.horizontal) {
                            HStack(spacing: 0) {
                                notificationPage(.all, stream: .all, selected: page)
                                notificationPage(.mentions, stream: .mentions, selected: page)
                            }
                            .scrollTargetLayout()
                            .background(NoEdgeBounce(reservesBack: pushed))
                        }
                        .scrollIndicators(.hidden, axes: .horizontal)
                        .scrollTargetBehavior(.paging)
                        .defaultScrollAnchor(page == .all ? .leading : .trailing, for: .initialOffset)
                        .scrollPosition(id: $pageID, anchor: .center)
                        .onChange(of: page, initial: true) {
                            if pageID != page { pageID = page }
                        }
                        .onScrollGeometryChange(for: CGFloat?.self) { geo in
                            NotificationPage.progress(offset: geo.contentOffset.x + geo.contentInsets.leading,
                                                      width: geo.containerSize.width)
                        } action: { _, progress in
                            motion.progress = progress
                        }
                        .onScrollPhaseChange { _, phase, context in
                            // Activate a list only after settling. A partial drag
                            // must not mark the other tab's notifications read.
                            guard phase == .idle else { return }
                            let geo = context.geometry
                            if let landed = NotificationPage.landing(offset: geo.contentOffset.x + geo.contentInsets.leading,
                                                                     width: geo.containerSize.width), landed != page {
                                selection.wrappedValue = landed
                            }
                        }
                        .contentMargins(.bottom, proxy.safeAreaInsets.bottom, for: .scrollContent)
                        .scrollEdgeEffectHidden(true, for: .bottom)
                        .ignoresSafeArea(.container, edges: .bottom)
                    }
                }
                .id(ObjectIdentifier(router.notificationCache))
                .toolbarBackground(.hidden, for: .tabBar)
                .toolbar(pushed ? .visible : .hidden, for: .navigationBar)
                .toolbar {
                    if pushed {
                        ToolbarItem(placement: .principal) { tabs }
                        ToolbarItem(placement: .primaryAction) { settingsLink }
                    }
                }
            } else {
                SignInPrompt(feature: "Notifications")
                    .navigationTitle("Notifications")
            }
        }
        .navigationBarTitleDisplayMode(.inline)
    }

    private func notificationPage(_ page: NotificationPage, stream: NotificationStream,
                                  selected: NotificationPage) -> some View {
        ZStack {
            NotificationList(stream: stream, active: active && page == selected, cache: router.notificationCache)
        }
        .containerRelativeFrame(.horizontal)
        .frame(maxHeight: .infinity)
        .accessibilityHidden(page != selected)
        .id(page)
    }

    private var settingsLink: some View {
        NavigationLink(value: Destination.notificationSettings) {
            Image(systemName: "gearshape").font(.title3)
        }
        .accessibilityLabel("Notification settings")
    }

    private var tabs: some View {
        HStack(spacing: 0) {
            ForEach(NotificationPage.allCases, id: \.self) { page in
                let selected = selection.wrappedValue == page
                Button {
                    withAnimation(.snappy(duration: 0.24)) {
                        pageID = page
                        selection.wrappedValue = page
                    }
                } label: {
                    HStack(spacing: 5) {
                        if page == .all { Image(systemName: "bell").accessibilityHidden(true) }
                        Text(page.title)
                    }
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
                    .foregroundStyle(selected ? .primary : .secondary)
                    .frame(maxWidth: .infinity, minHeight: 52)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(selected ? .isSelected : [])
                .accessibilityIdentifier("notifications-" + page.rawValue)
            }
        }
        .frame(maxWidth: 480)
        .overlay(alignment: .bottom) {
            TwoPageUnderline(motion: motion, secondSelected: selection.wrappedValue == .mentions, width: 52)
        }
    }
}

extension NotificationPage {
    static func progress(offset: CGFloat, width: CGFloat) -> CGFloat? {
        TwoPageMotion.fraction(offset: offset, width: width)
    }

    static func landing(offset: CGFloat, width: CGFloat) -> Self? {
        guard let fraction = progress(offset: offset, width: width) else { return nil }
        return fraction < 0.5 ? .all : .mentions
    }
}

struct NewPostNotificationsScreen: View {
    @Environment(Router.self) private var router
    @Environment(SessionStore.self) private var session

    var body: some View {
        Group {
            if session.isLoggedIn, router.viewer == session.activeDid {
                NotificationList(stream: .newPosts, active: true, cache: router.notificationCache).id(ObjectIdentifier(router.notificationCache))
            } else {
                SignInPrompt(feature: "New posts")
            }
        }
        .navigationTitle("New posts")
        .navigationBarTitleDisplayMode(.inline)
    }
}

/// Each page owns its cursor, previews and scroll position.
private struct NotificationList: View {
    @Environment(AppSettings.self) private var settings
    let stream: NotificationStream
    let active: Bool
    @Environment(\.feedPlaybackActive) private var playbackActive
    @Environment(SessionStore.self) private var session
    @Environment(Router.self) private var router
    let cache: NotificationCache
    @State private var data: NotificationSnapshot
    @State private var loading = false
    private var index: NotificationGroup.Index { data.index }
    private var cursor: String? { data.cursor }

    init(stream: NotificationStream, active: Bool, cache: NotificationCache) {
        self.stream = stream
        self.active = active
        self.cache = cache
        _data = State(initialValue: cache.snapshot(for: stream))
        _pendingSeenAt = State(initialValue: stream == .all ? cache.pendingSeenAt : nil)
    }
    @State private var error: String?
    @State private var retryFromStart = true
    @State private var requestID = UUID()
    @State private var olderRequest: String?
    @State private var needsFill = false
    @State private var activityFilter = ActivityFilter.everything
    @State private var pendingSeenAt: String?

    // Keep the original unread flags on pages that are part of the initial fill.
    private var seenAtToSend: String? {
        active && !loading && fillCursor == nil ? pendingSeenAt : nil
    }

    private var fillCursor: String? {
        guard active, error == nil, olderRequest == nil, needsFill || index.groups.isEmpty,
              activityFilter == .everything || index.groups.isEmpty else { return nil }
        return cursor
    }

    private var emptyTitle: String {
        switch stream {
        case .all: "No notifications"
        case .mentions: "No mentions yet"
        case .newPosts: "No new posts"
        }
    }

    var body: some View {
        Group {
            if index.groups.isEmpty, let error {
                ErrorRetryView(message: error) { await load(reset: true) }
            } else if index.groups.isEmpty, data.lastRefresh == nil || cursor != nil {
                ProgressView()
            } else if index.groups.isEmpty {
                RefreshablePlaceholder(refresh: { await load(reset: true) }) {
                    ContentUnavailableView(emptyTitle, systemImage: stream == .mentions ? "at" : "bell")
                }
            } else {
                List {
                    if stream == .all {
                        Picker("Activity", selection: $activityFilter) {
                            ForEach(ActivityFilter.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                        }
                        .pickerStyle(.menu)
                        .listRowInsets(EdgeInsets(top: 6, leading: 28, bottom: 6, trailing: 28))
                        if activityFilter == .watched {
                            Button("Open watched discussions") { router.openForum(.watched) }
                        }
                        ActivityBreakdown(groups: index.groups, subjects: data.subjects, filter: activityFilter)
                            .environment(\.feedPlaybackActive, active && playbackActive)
                        if activityFilter != .everything, cursor != nil, !loading {
                            Button("Load older activity") { Task { await load(reset: false) } }
                        }
                    } else {
                        NotificationRows(groups: index.groups, subjects: data.subjects,
                                         bundlePosts: false) { router.push($0) }
                            .environment(\.feedPlaybackActive, active && playbackActive)
                    }
                    if let error {
                        Button("Retry: \(error)") { Task { await load(reset: retryFromStart) } }
                    } else if loading, olderRequest != nil {
                        ProgressView().frame(maxWidth: .infinity).listRowSeparator(.hidden)
                    }
                }
                .listStyle(.plain)
                .scrollBounceBehavior(.always, axes: .vertical)
                .onScrollPhaseChange { _, phase in
                    if phase == .interacting { data.paging.beginScroll() }
                    if phase == .idle { data.paging.endScroll() }
                }
                .onScrollGeometryChange(for: NotificationPaging.Viewport.self) { geo in
                    NotificationPaging.Viewport(offset: geo.contentOffset.y + geo.contentInsets.top,
                                                remaining: geo.contentSize.height - geo.visibleRect.maxY,
                                                content: geo.contentSize.height,
                                                available: geo.containerSize.height - geo.contentInsets.top - geo.contentInsets.bottom)
                } action: { previous, next in
                    if needsFill != next.needsMore { needsFill = next.needsMore }
                    guard active, !loading, olderRequest == nil, error == nil, let cursor,
                          !next.needsMore, data.paging.advance(from: previous.position, to: next.position) else { return }
                    olderRequest = cursor
                }
                .task(id: olderRequest) {
                    guard let olderRequest else { return }
                    defer { self.olderRequest = nil }
                    if cursor == olderRequest { await load(reset: false) }
                }
                .postListCanvas()
                .refreshable { await load(reset: true) }
            }
        }
        .task(id: seenAtToSend) {
            guard let stamp = seenAtToSend else { return }
            do { try await Task.sleep(for: .milliseconds(150)) } catch { return }
            guard stamp == seenAtToSend, !Task.isCancelled else { return }
            try? await session.withAuthRetry { t in try await BskyAPI.updateSeenNotifications(t, seenAt: stamp) }
            if !Task.isCancelled, pendingSeenAt == stamp {
                pendingSeenAt = nil
                if cache.pendingSeenAt == stamp { cache.pendingSeenAt = nil }
            }
        }
        .task(id: fillCursor) {
            guard let requested = fillCursor else { return }
            // Wait for self-sizing rows to settle before fetching another page.
            do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
            guard requested == fillCursor, !loading, !Task.isCancelled else { return }
            await load(reset: false)
        }
        .task(id: active) {
            guard active, data.needsRefresh(version: cache.version) else { return }
            await load(reset: true, automatic: true)
        }
    }

    private func load(reset: Bool, automatic: Bool = false) async {
        guard active, let did = session.activeDid, reset || (!loading && cursor != nil) else { return }
        let id = UUID()
        requestID = id
        loading = true
        defer { if requestID == id { loading = false } }
        let next = reset ? nil : cursor
        let version = cache.version
        let reasons = stream.reasons
        do {
            let page = try await session.withAuthRetry { t in
                try await BskyAPI.notifications(t, reasons: reasons, cursor: next)
            }
            guard requestID == id, !Task.isCancelled, session.activeDid == did else { return }
            var existing = Set<String>()
            let fresh = page.notifications.filter {
                (reasons.isEmpty || reasons.contains($0.reason)) && (reset || !index.contains($0)) && existing.insert($0.id).inserted
            }
            let reuse = !reset || (automatic && data.canReusePreviews())
            let wanted = data.missing(fresh, stream: stream, reuse: reuse)
            let posts = await session.notificationPreviews(uris: wanted)
            guard requestID == id, !Task.isCancelled, session.activeDid == did,
                  cache === router.notificationCache else { return }
            session.notificationReads.rememberSubscriptions(fresh, alreadySeen: settings.hasSeen)
            data.apply(fresh, posts: posts, stream: stream, next: next, returned: page.cursor,
                       reuse: reuse, version: version)
            cache.remember(data, for: stream)
            error = nil
            loading = false
            if reset, stream == .all {
                session.notificationReads.clearBadge()
                ActivityAlerts.shared.clearNotification()
                pendingSeenAt = isoNow()
                cache.pendingSeenAt = pendingSeenAt
            }
        } catch {
            guard requestID == id, !Task.isCancelled, session.activeDid == did else { return }
            retryFromStart = reset
            self.error = friendlyError(error)
        }
    }
}

extension SessionStore {
    /// Fetch each distinct post once per page. Text and navigation remain available
    /// even when a post has disappeared or the preview request fails.
    func notificationPreviews(uris wanted: [String]) async -> [PostView] {
        guard !wanted.isEmpty, !Task.isCancelled else { return [] }
        return (try? await withAuthRetry { t in try await BskyAPI.posts(t, uris: wanted) }) ?? []
    }
}
