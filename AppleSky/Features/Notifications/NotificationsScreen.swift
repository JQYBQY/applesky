import SwiftUI

/// Full notifications list: like / repost / follow / mention / reply / quote (artsky panel parity).
/// Reached from "See all" in the account panel.
struct NotificationsScreen: View {
    @Environment(SessionStore.self) private var session
    @Environment(Router.self) private var router
    @State private var notifications: [NotificationView] = []
    @State private var cursor: String?
    @State private var loading = false
    @State private var error: String?
    @State private var displayedAccount: String?
    @State private var requestID = UUID()
    @State private var subjects: [String: PostView] = [:]
    /// Which kinds to ask the server for. Empty means everything.
    @State private var filter: NotificationFilter = .all

    var body: some View {
        Group {
            if !session.isLoggedIn {
                SignInPrompt(feature: "Notifications")
            } else if let error, notifications.isEmpty {
                ErrorRetryView(message: error) { await load(reset: true) }
            } else if notifications.isEmpty && loading {
                ProgressView()
            } else if notifications.isEmpty {
                ContentUnavailableView("No notifications", systemImage: "bell")
                    .scrollablePlaceholder()
            } else {
                list
            }
        }
        .safeAreaInset(edge: .top, spacing: 0) {
            if session.isLoggedIn { filterBar }
        }
        .navigationTitle("Notifications")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if session.isLoggedIn {
                ToolbarItem(placement: .primaryAction) {
                    NavigationLink(value: Destination.notificationSettings) {
                        Image(systemName: "gearshape")
                    }
                    .accessibilityLabel("Notification settings")
                }
            }
        }
        .task(id: session.activeDid) {
            if displayedAccount != session.activeDid {
                clearPage()
                displayedAccount = session.activeDid
                filter = router.notificationFilter.flatMap(NotificationFilter.init(rawValue:)) ?? .all
            }
            guard let did = session.activeDid else { return }
            await load(reset: true)
            guard !Task.isCancelled, session.activeDid == did else { return }
            if error == nil {
                ActivityAlerts.shared.clearNotification()
                try? await session.withAuthRetry { t in try await BskyAPI.updateSeenNotifications(t) }
            }
        }
    }

    /// Filtering happens server-side via `reasons`, so a quiet type doesn't burn a page of
    /// results before the interesting ones show up.
    private var filterBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(NotificationFilter.allCases, id: \.self) { option in
                    Button {
                        guard filter != option else { return }
                        clearPage()
                        filter = option
                        router.notificationFilter = option.rawValue
                        Task { await load(reset: true) }
                    } label: {
                        Text(option.label)
                            .font(.caption.weight(filter == option ? .semibold : .regular))
                            .padding(.horizontal, 11)
                            .padding(.vertical, 6)
                            .background(filter == option ? AnyShapeStyle(Color.accentColor.opacity(0.18))
                                                         : AnyShapeStyle(.background.secondary),
                                        in: Capsule())
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
        }
        .background(.bar)
    }

    private var list: some View {
        List {
            NotificationRows(notifications: notifications, subjects: subjects) { router.push($0) }
            if let cursor {
                ProgressView()
                    .id(cursor)
                    .frame(maxWidth: .infinity)
                    .onAppear { Task { await load(reset: false) } }
            }
        }
        .listStyle(.plain)
        .refreshable { await load(reset: true) }
    }

    private func clearPage() {
        requestID = UUID()
        notifications = []
        subjects = [:]
        error = nil
        cursor = nil
        loading = false
    }

    private func load(reset: Bool) async {
        guard let did = session.activeDid, reset || (!loading && cursor != nil) else { return }
        let id = UUID()
        requestID = id
        loading = true
        defer { if requestID == id { loading = false } }
        let next = reset ? nil : cursor
        do {
            let page = try await session.withAuthRetry { [reasons = filter.reasons] t in
                try await BskyAPI.notifications(t, reasons: reasons, cursor: next)
            }
            guard requestID == id, !Task.isCancelled, session.activeDid == did else { return }
            var existing = reset ? [] : Set(notifications.map(\.id))
            let fresh = page.notifications.filter { existing.insert($0.id).inserted }
            if reset {
                notifications = fresh
                let current = Set(fresh.compactMap(\.postURI))
                subjects = subjects.filter { current.contains($0.key) }
            } else {
                notifications += fresh
            }
            error = nil
            let posts = await session.notificationPreviews(for: fresh, excluding: Set(subjects.keys))
            guard requestID == id, !Task.isCancelled, session.activeDid == did else { return }
            for post in posts { subjects[post.uri] = post }
            cursor = page.notifications.isEmpty || page.cursor == next ? nil : page.cursor
        } catch {
            guard requestID == id, !Task.isCancelled, session.activeDid == did else { return }
            if reset { self.error = friendlyError(error) }
        }
    }
}

extension SessionStore {
    /// Fetch each distinct post once per page. Text and navigation remain available
    /// even when a post has disappeared or the preview request fails.
    func notificationPreviews(for items: [NotificationView], excluding known: Set<String> = []) async -> [PostView] {
        let wanted = NotificationView.previewURIs(items, excluding: known)
        guard !wanted.isEmpty, !Task.isCancelled else { return [] }
        return (try? await withAuthRetry { t in try await BskyAPI.posts(t, uris: wanted) }) ?? []
    }
}

/// The chips above the notifications list. Each maps to the `reasons` the server filters by.
enum NotificationFilter: String, CaseIterable {
    case all, replies, mentions, likes, reposts, follows, subscribed

    var label: String {
        switch self {
        case .all: "All"
        case .replies: "Replies"
        case .mentions: "Mentions & quotes"
        case .likes: "Likes"
        case .reposts: "Reposts"
        case .follows: "Follows"
        case .subscribed: "Subscribed"
        }
    }

    var reasons: [String] {
        switch self {
        case .all: []
        case .replies: ["reply"]
        case .mentions: ["mention", "quote"]
        case .likes: ["like", "like-via-repost"]
        case .reposts: ["repost", "repost-via-repost"]
        case .follows: ["follow"]
        case .subscribed: ["subscribed-post"]
        }
    }
}
