import SwiftUI

/// Notifications list: like / repost / follow / mention / reply / quote (artsky panel parity).
struct NotificationsScreen: View {
    @Environment(SessionStore.self) private var session
    @Environment(Router.self) private var router
    @State private var notifications: [NotificationView] = []
    @State private var cursor: String?
    @State private var loading = false
    @State private var error: String?
    /// Subject posts for like/repost notifications (uri → post).
    @State private var subjects: [String: PostView] = [:]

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
            } else {
                list
            }
        }
        .navigationTitle("Notifications")
        .task(id: session.generation) {
            guard session.isLoggedIn else { return }
            await load(reset: true)
            try? await session.withAuthRetry { t in try await BskyAPI.updateSeenNotifications(t) }
        }
    }

    private var list: some View {
        List {
            ForEach(notifications) { n in
                row(n)
                    .listRowBackground(n.isRead == false ? Color.accentColor.opacity(0.06) : nil)
            }
            if cursor != nil {
                ProgressView()
                    .frame(maxWidth: .infinity)
                    .onAppear { Task { await load(reset: false) } }
            }
        }
        .listStyle(.plain)
        .refreshable { await load(reset: true) }
    }

    private func row(_ n: NotificationView) -> some View {
        Button {
            open(n)
        } label: {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: icon(for: n.reason))
                    .foregroundStyle(color(for: n.reason))
                    .frame(width: 22)
                AvatarView(url: n.author.avatar, size: 36)
                VStack(alignment: .leading, spacing: 3) {
                    Text("\(Text(n.author.name).bold()) \(verb(for: n.reason))")
                        .font(.subheadline)
                        .lineLimit(2)
                    if let subject = subjectUri(n), let post = subjects[subject] {
                        HStack(spacing: 6) {
                            if let thumb = PostMedia.from(post)?.items.first?.thumbURL {
                                CachedImage(url: thumb, targetWidth: 36)
                                    .frame(width: 36, height: 36)
                                    .clipShape(RoundedRectangle(cornerRadius: 6))
                            }
                            if !post.text.isEmpty {
                                Text(post.text).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                            }
                        }
                    } else if let text = n.record?.text, !text.isEmpty {
                        Text(text).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                    }
                    Text(relativeTime(n.indexedAt)).font(.caption2).foregroundStyle(.tertiary)
                }
            }
        }
        .buttonStyle(.plain)
    }

    private func icon(for reason: String) -> String {
        switch reason {
        case "like": "heart.fill"
        case "repost": "arrow.2.squarepath"
        case "follow": "person.badge.plus"
        case "mention": "at"
        case "reply": "bubble.left.fill"
        case "quote": "quote.opening"
        default: "bell"
        }
    }

    private func color(for reason: String) -> Color {
        switch reason {
        case "like": .pink
        case "repost": .green
        case "follow": .blue
        default: .accentColor
        }
    }

    private func verb(for reason: String) -> String {
        switch reason {
        case "like": "liked your post"
        case "repost": "reposted your post"
        case "follow": "followed you"
        case "mention": "mentioned you"
        case "reply": "replied to your post"
        case "quote": "quoted your post"
        default: reason
        }
    }

    /// The post to open: the subject for likes/reposts, the notification record itself for replies/mentions/quotes.
    private func subjectUri(_ n: NotificationView) -> String? {
        switch n.reason {
        case "like", "repost": n.reasonSubject
        default: nil
        }
    }

    private func open(_ n: NotificationView) {
        switch n.reason {
        case "follow":
            router.push(.profile(actor: n.author.did))
        case "like", "repost":
            if let subject = n.reasonSubject { router.push(.post(uri: subject)) }
        default:
            router.push(.post(uri: n.uri))
        }
    }

    private func load(reset: Bool) async {
        guard !loading else { return }
        loading = true
        defer { loading = false }
        if reset { cursor = nil }
        do {
            let page = try await session.withAuthRetry { [cursor] t in
                try await BskyAPI.notifications(t, cursor: cursor)
            }
            if reset { notifications = page.notifications } else {
                let existing = Set(notifications.map(\.id))
                notifications += page.notifications.filter { !existing.contains($0.id) }
            }
            cursor = page.notifications.isEmpty ? nil : page.cursor
            error = nil
            await loadSubjects()
        } catch {
            if reset { self.error = friendlyError(error) }
        }
    }

    private func loadSubjects() async {
        let wanted = Set(notifications.compactMap(subjectUri)).subtracting(subjects.keys)
        guard !wanted.isEmpty else { return }
        if let posts = try? await session.withAuthRetry({ t in try await BskyAPI.posts(t, uris: Array(wanted)) }) {
            for p in posts { subjects[p.uri] = p }
        }
    }
}
