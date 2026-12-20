import SwiftUI

/// Toolbar button showing the signed-in account's avatar (a generic glyph when
/// logged out). Opens the account panel. The Home bell shows unread notifications.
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

/// Account switching and settings. Only Notifications acknowledges new activity.
struct AccountPanel: View {
    @Environment(SessionStore.self) private var session
    @Environment(Router.self) private var router
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                accountSection
                utilitySection
            }
            .listStyle(.insetGrouped)
            .navigationTitle("You")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
        }
        .presentationDetents([.medium, .large])
        .presentationBackgroundInteraction(.enabled(upThrough: .medium))
    }

    // MARK: Profile + accounts

    @ViewBuilder
    private var accountSection: some View {
        if let account = session.active {
            Section {
                HStack {
                    AvatarView(url: account.avatar, size: 36)
                    Text("@\(account.handle)").font(.headline)
                }

                if session.accounts.count > 1 {
                    ForEach(session.accounts.filter { $0.did != account.did }) { other in
                        Button {
                            session.switchAccount(to: other.did)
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

    private var utilitySection: some View {
        Section {
            Button("Private library", systemImage: "books.vertical") { router.pushDismissingSheets(.library(.home)) }
            Button("Pins", systemImage: "rectangle.stack") { router.pushDismissingSheets(.boards) }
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
