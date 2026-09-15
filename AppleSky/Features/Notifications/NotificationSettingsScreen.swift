import SwiftUI

/// Which notifications reach you, per type.
///
/// Stored server-side (`app.bsky.notification.putPreferencesV2`), so it applies to every
/// client and to push once a backend exists. "List" is whether it shows in the notifications
/// tab at all; "Push" is whether it would wake your phone. Some types can additionally be
/// narrowed to people you follow.
struct NotificationSettingsScreen: View {
    @Environment(SessionStore.self) private var session

    @State private var preferences: [String: NotificationPreference] = [:]
    @State private var loading = true
    @State private var error: String?

    var body: some View {
        List {
            ForEach(NotificationKind.allCases, id: \.self) { kind in
                Section {
                    Toggle("Show in notifications", isOn: binding(kind, \.list))
                    Toggle("Push to my phone", isOn: binding(kind, \.push))
                        .disabled(!current(kind).list)
                    if kind.isFilterable {
                        Toggle("Only from people I follow", isOn: binding(kind, \.followsOnly))
                            .disabled(!current(kind).list)
                    }
                } header: {
                    Text(kind.label)
                }
            }

            if let error {
                Section { Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(.red) }
            }
        }
        .navigationTitle("Notifications")
        .navigationBarTitleDisplayMode(.inline)
        .overlay { if loading && preferences.isEmpty { ProgressView() } }
        .safeAreaInset(edge: .bottom) {
            // Push is stored either way, so the setting isn't a lie — it just has nothing
            // delivering it yet. Better to say so than to hide the switch.
            Text("Push settings are saved to your account, but AppleSky can't deliver push notifications yet — that needs a server (see docs/PUSH.md).")
                .font(.caption2)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 20)
                .padding(.vertical, 10)
                .frame(maxWidth: .infinity)
                .background(.bar)
        }
        .task { await load() }
    }

    private func current(_ kind: NotificationKind) -> NotificationPreference {
        preferences[kind.rawValue] ?? NotificationPreference(include: "all", list: true, push: true)
    }

    private func binding(_ kind: NotificationKind,
                         _ path: WritableKeyPath<NotificationPreference, Bool>) -> Binding<Bool> {
        Binding(
            get: { current(kind)[keyPath: path] },
            set: { new in
                var updated = current(kind)
                updated[keyPath: path] = new
                preferences[kind.rawValue] = updated
                Task { await save(kind, updated) }
            })
    }

    private func load() async {
        defer { loading = false }
        do {
            preferences = try await session.withAuthRetry { t in
                try await BskyAPI.notificationPreferences(t)
            }
        } catch {
            self.error = friendlyError(error)
        }
    }

    private func save(_ kind: NotificationKind, _ preference: NotificationPreference) async {
        do {
            try await session.withAuthRetry { t in
                try await BskyAPI.setNotificationPreference(t, kind: kind, preference)
            }
            error = nil
        } catch {
            self.error = friendlyError(error)
        }
    }
}
