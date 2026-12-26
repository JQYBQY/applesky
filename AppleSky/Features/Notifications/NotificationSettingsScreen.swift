import SwiftUI
import UserNotifications

struct NotificationSettingsScreen: View {
    @Environment(SessionStore.self) private var session

    var body: some View {
        Group {
            if let did = session.active?.did {
                AccountNotifications(did: did).id(did)
            } else {
                SignInPrompt(feature: "Notifications")
            }
        }
        .navigationTitle("Notifications")
        .navigationBarTitleDisplayMode(.inline)
    }
}

private struct AccountNotifications: View {
    let did: String
    @Environment(SessionStore.self) private var session
    @Environment(\.scenePhase) private var phase
    @State private var preferences: [String: NotificationPreference] = [:]
    @State private var expanded: NotificationKind?
    @State private var saving: Set<NotificationKind> = []
    @State private var loading = true
    @State private var error: String?
    @State private var enabled = false
    @State private var requesting = false
    @State private var denied = false
    @State private var refreshUnavailable = false
    @State private var schedulingFailed = false

    var body: some View {
        List {
            Section {
                Toggle("Background alerts", isOn: Binding(get: { enabled }, set: { setAlerts($0) }))
                    .disabled(requesting || (!enabled && (denied || refreshUnavailable)))
                if denied || refreshUnavailable {
                    Button("Open Settings", systemImage: "gear") {
                        let url = denied ? UIApplication.openNotificationSettingsURLString : UIApplication.openSettingsURLString
                        if let url = URL(string: url) { UIApplication.shared.open(url) }
                    }
                }
            } footer: {
                if denied {
                    Text("Allow notifications in iPhone Settings.")
                } else if refreshUnavailable {
                    Text("Background App Refresh is off or restricted.")
                } else if schedulingFailed {
                    Text("Couldn’t schedule a check. Try again.")
                } else {
                    Text("iOS checks periodically. Alerts may be delayed.")
                }
            }

            if let error {
                Section {
                    Text(error).font(.footnote).foregroundStyle(.red)
                    Button("Retry") { Task { await load() } }.disabled(loading || !saving.isEmpty)
                }
            }
            if loading {
                ProgressView().frame(maxWidth: .infinity).listRowBackground(Color.clear)
            } else if !preferences.isEmpty {
                group("Conversations", [.reply, .mention, .quote])
                group("Activity", [.like, .repost, .follow, .subscribedPost])
                group("More", [.likeViaRepost, .repostViaRepost, .starterpackJoined, .verified, .unverified])
            }
        }
        .task { await load() }
        .task(id: phase) {
            guard phase == .active else { return }
            await readPermission()
        }
    }

    private func group(_ title: String, _ kinds: [NotificationKind]) -> some View {
        Section(title) {
            ForEach(kinds, id: \.self) { kind in
                if let value = preferences[kind.rawValue] {
                    DisclosureGroup(isExpanded: Binding(
                        get: { expanded == kind },
                        set: { expanded = $0 ? kind : nil }
                    )) {
                        Toggle("Show in Notifications", isOn: binding(kind, \.list))
                        Toggle("Bluesky alerts", isOn: binding(kind, \.push)).disabled(!value.list)
                        if kind.isFilterable {
                            Toggle("Only people I follow", isOn: binding(kind, \.followsOnly))
                                .disabled(!value.list)
                        }
                    } label: {
                        HStack {
                            Text(kind == .subscribedPost ? "Subscribed posts" : kind.label)
                            Spacer()
                            if saving.contains(kind) {
                                ProgressView().controlSize(.small)
                            } else if !value.list {
                                Text("Off").foregroundStyle(.secondary)
                            } else if value.push {
                                Image(systemName: "bell.fill").font(.caption).foregroundStyle(.tint)
                                    .accessibilityLabel("Alerts on")
                            }
                        }
                    }
                    .disabled(saving.contains(kind))
                }
            }
        }
    }

    private func readPermission() async {
        let status = await UNUserNotificationCenter.current().notificationSettings().authorizationStatus
        denied = status == .denied
        refreshUnavailable = UIApplication.shared.backgroundRefreshStatus != .available
        if denied, ActivityAlerts.shared.since(did) != nil, session.active?.did == did {
            ActivityAlerts.shared.disable(did)
        }
        enabled = ActivityAlerts.shared.since(did) != nil
    }

    private func setAlerts(_ on: Bool) {
        guard !requesting, session.active?.did == did else { return }
        schedulingFailed = false
        guard on else {
            ActivityAlerts.shared.disable(did)
            enabled = false
            return
        }
        guard !denied, !refreshUnavailable else { return }
        requesting = true
        Task {
            defer { requesting = false }
            do {
                let allowed = try await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound])
                guard allowed, session.active?.did == did else { await readPermission(); return }
                try ActivityAlerts.shared.enable(did)
                enabled = true
            } catch {
                schedulingFailed = true
            }
        }
    }

    private func binding(_ kind: NotificationKind,
                         _ path: WritableKeyPath<NotificationPreference, Bool>) -> Binding<Bool> {
        Binding(get: { preferences[kind.rawValue]?[keyPath: path] ?? false }, set: { new in
            guard let previous = preferences[kind.rawValue], previous[keyPath: path] != new,
                  session.active?.did == did, saving.insert(kind).inserted else { return }
            var updated = previous
            updated[keyPath: path] = new
            preferences[kind.rawValue] = updated
            Task { await save(kind, updated, previous: previous) }
        })
    }

    private func load() async {
        guard session.active?.did == did else { return }
        loading = true
        error = nil
        defer { loading = false }
        do {
            preferences = try await session.withAuthRetry { try await BskyAPI.notificationPreferences($0) }
        } catch {
            self.error = friendlyError(error)
        }
    }

    private func save(_ kind: NotificationKind, _ preference: NotificationPreference,
                      previous: NotificationPreference) async {
        defer { saving.remove(kind) }
        guard session.active?.did == did else { return }
        do {
            try await session.withAuthRetry { t in
                try await BskyAPI.setNotificationPreference(t, kind: kind, preference)
            }
        } catch {
            preferences[kind.rawValue] = previous
            self.error = friendlyError(error)
        }
    }
}
