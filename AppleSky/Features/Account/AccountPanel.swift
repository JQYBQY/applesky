import SwiftUI

/// Top-right toolbar button showing the signed-in account's avatar (a generic glyph when
/// logged out), badged with the unread notification count. Opens `AccountPanel`.
struct AccountToolbarButton: View {
    @Environment(SessionStore.self) private var session
    @Environment(Router.self) private var router
    @State private var unread = 0

    var body: some View {
        Button {
            router.showingAccountPanel = true
        } label: {
            ZStack(alignment: .topTrailing) {
                if let avatar = session.active?.avatar {
                    AvatarView(url: avatar, size: 30)
                } else {
                    Image(systemName: "person.crop.circle")
                        .font(.title2)
                        .foregroundStyle(.secondary)
                }
                if unread > 0 {
                    Text(unread > 99 ? "99+" : "\(unread)")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 4)
                        .padding(.vertical, 1)
                        .background(.red, in: Capsule())
                        .offset(x: 6, y: -4)
                        .accessibilityHidden(true)
                }
            }
        }
        .accessibilityLabel(unread > 0 ? "Account, \(unread) unread notifications" : "Account")
        .task(id: session.generation) { await refreshUnread() }
        // Re-check when the panel closes (notifications get marked seen there).
        .onChange(of: router.showingAccountPanel) { _, showing in
            if !showing { Task { await refreshUnread() } }
        }
    }

    private func refreshUnread() async {
        guard session.isLoggedIn else { unread = 0; return }
        unread = (try? await session.withAuthRetry { t in
            try await BskyAPI.unreadNotificationCount(t)
        }) ?? 0
    }
}

/// Sheet behind the avatar button: your profile, accounts, messages, settings, and
/// a preview of recent notifications.
struct AccountPanel: View {
    @Environment(SessionStore.self) private var session
    @Environment(Router.self) private var router
    @Environment(\.dismiss) private var dismiss

    @State private var notifications: [NotificationView] = []
    @State private var loading = true
    @State private var profile: ProfileViewDetailed?

    private static let previewCount = 12

    var body: some View {
        NavigationStack {
            List {
                accountSection
                if session.isLoggedIn {
                    notificationsSection
                }
                utilitySection
            }
            .listStyle(.insetGrouped)
            .navigationTitle("You")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
            .task { await load() }
        }
        .presentationDetents([.medium, .large])
        .presentationBackgroundInteraction(.enabled(upThrough: .medium))
    }

    // MARK: Profile + accounts

    @ViewBuilder
    private var accountSection: some View {
        if let account = session.active {
            Section {
                Button {
                    router.pushDismissingSheets(.profile(actor: account.did))
                } label: {
                    HStack(spacing: 12) {
                        AvatarView(url: profile?.avatar ?? account.avatar, size: 48)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(profile?.name ?? account.handle)
                                .font(.headline)
                            Text("@\(account.handle)")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                            Text("View profile")
                                .font(.caption)
                                .foregroundStyle(Color.accentColor)
                        }
                        Spacer()
                        Image(systemName: "chevron.right")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.tertiary)
                    }
                    .padding(.vertical, 4)
                }
                .buttonStyle(.plain)

                if session.accounts.count > 1 {
                    ForEach(session.accounts.filter { $0.did != account.did }) { other in
                        Button {
                            session.setActive(other.did)
                            InteractionStore.shared.reset()
                            BoardsStore.shared.reset()
                            Task { await load() }
                        } label: {
                            HStack(spacing: 10) {
                                AvatarView(url: other.avatar, size: 28)
                                Text("Switch to @\(other.handle)").font(.subheadline)
                            }
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        } else {
            Section {
                Button {
                    dismiss()
                    router.showingLogin = true
                } label: {
                    Label("Sign in with Bluesky", systemImage: "person.crop.circle.badge.plus")
                }
            } footer: {
                Text("Sign in to see your notifications, profile and messages.")
            }
        }
    }

    // MARK: Recent notifications

    @ViewBuilder
    private var notificationsSection: some View {
        Section {
            if loading && notifications.isEmpty {
                HStack { ProgressView(); Text("Loading…").foregroundStyle(.secondary) }
            } else if notifications.isEmpty {
                Text("No notifications yet").foregroundStyle(.secondary)
            } else {
                ForEach(notifications.prefix(Self.previewCount)) { n in
                    Button {
                        open(n)
                    } label: {
                        NotificationRow(notification: n, subject: nil)
                    }
                    .buttonStyle(.plain)
                    .listRowBackground(n.isRead == false ? Color.accentColor.opacity(0.06) : nil)
                }
                Button {
                    router.pushDismissingSheets(.notifications)
                } label: {
                    Label("See all notifications", systemImage: "bell")
                        .font(.subheadline)
                }
            }
        } header: {
            Text("Recent notifications")
        }
    }

    // MARK: Messages / settings

    private var utilitySection: some View {
        Section {
            if session.isLoggedIn {
                Button {
                    dismiss()
                    router.showingChat = true
                } label: {
                    Label("Messages", systemImage: "bubble.left.and.bubble.right")
                }
            }
            Button {
                router.pushDismissingSheets(.settings)
            } label: {
                Label("Settings", systemImage: "gearshape")
            }
            if let did = session.activeDid {
                Button(role: .destructive) {
                    Task {
                        await session.logout(did: did)
                        InteractionStore.shared.reset()
                        BoardsStore.shared.reset()
                        await load()
                    }
                } label: {
                    Label("Sign out", systemImage: "rectangle.portrait.and.arrow.right")
                }
                Button {
                    dismiss()
                    router.showingLogin = true
                } label: {
                    Label("Add another account", systemImage: "person.badge.plus")
                }
            }
        } footer: {
            Text(AppVersion.full)
                .font(.caption2)
                .foregroundStyle(.tertiary)
                .frame(maxWidth: .infinity, alignment: .center)
                .accessibilityIdentifier("version-footer")
        }
        .buttonStyle(.plain)
    }

    private func open(_ n: NotificationView) {
        switch n.reason {
        case "follow":
            router.pushDismissingSheets(.profile(actor: n.author.did))
        case "like", "repost":
            if let subject = n.reasonSubject { router.pushDismissingSheets(.post(uri: subject)) }
        default:
            router.pushDismissingSheets(.post(uri: n.uri))
        }
    }

    private func load() async {
        guard session.isLoggedIn else {
            notifications = []
            profile = nil
            loading = false
            return
        }
        loading = true
        defer { loading = false }
        notifications = (try? await session.withAuthRetry { t in
            try await BskyAPI.notifications(t, limit: 25)
        })?.notifications ?? []
        if let did = session.activeDid {
            profile = try? await session.withAuthRetry { t in try await BskyAPI.profile(t, actor: did) }
        }
        // Opening the panel counts as seeing them, matching the notifications screen.
        try? await session.withAuthRetry { t in try await BskyAPI.updateSeenNotifications(t) }
    }
}
