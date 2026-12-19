import SwiftUI

/// Toolbar button showing the signed-in account's avatar (a generic glyph when
/// logged out). Opens `AccountPanel`. The unread count used to ride on this avatar; it's on
/// the Notifications tab in the bottom bar now.
struct AccountToolbarButton: View {
    @Environment(SessionStore.self) private var session
    @Environment(Router.self) private var router

    var body: some View {
        Button {
            router.showingAccountPanel = true
        } label: {
            if let avatar = session.active?.avatar {
                AvatarView(url: avatar, size: 30)
            } else {
                Image(systemName: "person.crop.circle")
                    .font(.title2)
                    .foregroundStyle(.secondary)
            }
        }
        .accessibilityLabel("Account")
    }
}

/// Sheet behind the avatar button: your profile, accounts, messages, settings, and
/// a preview of recent notifications.
struct AccountPanel: View {
    @Environment(AppSettings.self) private var settings
    @Environment(SessionStore.self) private var session
    @Environment(Router.self) private var router
    @Environment(\.dismiss) private var dismiss

    @State private var notificationGroups: [NotificationGroup] = []
    @State private var subjects: [String: PostView] = [:]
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
            .task(id: session.activeDid) { await load() }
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
            if loading && notificationGroups.isEmpty {
                HStack { ProgressView(); Text("Loading…").foregroundStyle(.secondary) }
            } else if notificationGroups.isEmpty {
                Text("No notifications yet").foregroundStyle(.secondary)
            } else {
                NotificationRows(groups: notificationGroups, subjects: subjects, compact: true) {
                    router.pushDismissingSheets($0)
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
            // Boards lost its tab when Home became the feed and its two panes.
            Button {
                router.pushDismissingSheets(.boards)
            } label: {
                Label("Boards", systemImage: "rectangle.stack")
            }
            Button {
                router.pushDismissingSheets(.savedThreads)
            } label: {
                Label("Watched Threads", systemImage: "bell")
            }
            if session.isLoggedIn {
                Button {
                    router.pushDismissingSheets(.messages)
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

    private func load() async {
        notificationGroups = []
        subjects = [:]
        profile = nil
        loading = false
        guard let did = session.activeDid else { return }
        loading = true
        defer { if !Task.isCancelled { loading = false } }
        let page = try? await session.withAuthRetry { t in
            try await BskyAPI.notifications(t, limit: Self.previewCount)
        }
        guard !Task.isCancelled, session.activeDid == did else { return }
        let notifications = Array((page?.notifications ?? []).prefix(Self.previewCount))
        session.notificationReads.rememberSubscriptions(notifications, alreadySeen: settings.hasSeen)
        notificationGroups = NotificationGroup.group(notifications, bundlePosts: true)
        let posts = await session.notificationPreviews(for: notifications.filter { $0.reason != "subscribed-post" })
        guard !Task.isCancelled, session.activeDid == did else { return }
        for post in posts { subjects[post.uri] = post }
        let account = try? await session.withAuthRetry { t in try await BskyAPI.profile(t, actor: did) }
        guard !Task.isCancelled, session.activeDid == did else { return }
        profile = account
        // Opening the panel counts as seeing them, matching the notifications screen.
        session.notificationReads.clearBadge()
        try? await session.withAuthRetry { t in try await BskyAPI.updateSeenNotifications(t) }
    }
}

extension SessionStore {
    /// Makes another signed-in account the active one, clearing what belonged to the last.
    func switchAccount(to did: String) {
        setActive(did)
        InteractionStore.shared.reset()
        BoardsStore.shared.reset()
    }
}

/// Press and hold the Profile tab: every signed-in account with one tap to switch, and a way to
/// sign in to another.
struct AccountSwitcherSheet: View {
    @Environment(SessionStore.self) private var session
    @Environment(Router.self) private var router
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                if !session.accounts.isEmpty {
                    Section {
                        ForEach(session.accounts) { account in
                            let active = account.did == session.activeDid
                            Button {
                                if !active { session.switchAccount(to: account.did) }
                                router.tab = .profile
                                dismiss()
                            } label: {
                                HStack(spacing: 12) {
                                    AvatarView(url: account.avatar, size: 40)
                                    Text("@\(account.handle)")
                                        .font(.body.weight(.medium))
                                        .foregroundStyle(.primary)
                                        .lineLimit(1)
                                    Spacer()
                                    if active {
                                        Image(systemName: "checkmark.circle.fill")
                                            .foregroundStyle(Color.accentColor)
                                    }
                                }
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityAddTraits(active ? [.isSelected] : [])
                        }
                    }
                }
                Section {
                    Button {
                        dismiss()
                        // One sheet at a time: sign-in opens once this one has gone.
                        Task {
                            try? await Task.sleep(for: .milliseconds(400))
                            router.showingLogin = true
                        }
                    } label: {
                        Label("Add account", systemImage: "plus.circle")
                    }
                }
            }
            .navigationTitle("Accounts")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close", systemImage: "xmark") { dismiss() }
                }
            }
        }
    }
}
