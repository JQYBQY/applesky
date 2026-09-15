import SwiftUI

/// Moderation services (labelers) you subscribe to, and what each of their labels should do.
///
/// Bluesky's own labeler is always on and can't be removed — it's what enforces the network's
/// baseline rules. Everything else is opt-in, stored in your Bluesky preferences, and shared
/// with every other client you use.
struct LabelersScreen: View {
    @Environment(SessionStore.self) private var session
    @State private var store = ModerationStore()
    @State private var adding = false

    var body: some View {
        List {
            Section {
                if store.services.isEmpty && !store.loading {
                    Text("No moderation services loaded.").foregroundStyle(.secondary)
                }
                ForEach(store.services) { service in
                    NavigationLink {
                        LabelerDetailScreen(service: service, store: store)
                    } label: {
                        HStack(spacing: 10) {
                            AvatarView(url: service.creator?.avatar, size: 36)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(service.name).font(.subheadline).lineLimit(1)
                                Text(service.did == Moderation.bskyLabelerDid
                                     ? "Always on" : "@\(service.handle ?? service.did)")
                                    .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                            }
                        }
                    }
                }
            } header: {
                Text("Subscribed")
            } footer: {
                Text("Labellers add warnings and filters on top of what you already block or mute. Their settings sync with your Bluesky account.")
            }

            Section {
                Button("Add a labeller", systemImage: "plus") { adding = true }
            }
        }
        .navigationTitle("Moderation services")
        .navigationBarTitleDisplayMode(.inline)
        .overlay { if store.loading && store.services.isEmpty { ProgressView() } }
        .sheet(isPresented: $adding) {
            AddLabelerSheet(store: store)
        }
        .refreshable { await store.load(session) }
        .task { await store.load(session) }
    }
}

/// One labeler: what it labels, and what each label should do to your feed.
private struct LabelerDetailScreen: View {
    let service: LabelerService
    let store: ModerationStore

    @Environment(SessionStore.self) private var session

    private var definitions: [LabelValueDefinition] {
        service.policies?.labelValueDefinitions ?? []
    }

    /// Labels the service declares but doesn't define — global values like `porn` or `spam`.
    private var undefinedValues: [String] {
        let defined = Set(definitions.map(\.identifier))
        return (service.policies?.labelValues ?? []).filter { !defined.contains($0) }
    }

    var body: some View {
        List {
            Section {
                HStack(spacing: 10) {
                    AvatarView(url: service.creator?.avatar, size: 44)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(service.name).font(.headline)
                        if let handle = service.handle {
                            Text("@\(handle)").font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
                if let bio = service.creator?.displayName, !bio.isEmpty, bio != service.name {
                    Text(bio).font(.subheadline)
                }
            }

            ForEach(definitions) { def in
                Section {
                    Picker(def.title, selection: binding(for: def.identifier,
                                                         default: LabelVisibility(rawValue: def.defaultSetting ?? "") ?? .warn)) {
                        ForEach(LabelVisibility.allCases, id: \.self) { Text($0.label).tag($0) }
                    }
                    .pickerStyle(.segmented)
                } header: {
                    Text(def.title)
                } footer: {
                    if let summary = def.summary { Text(summary) }
                }
            }

            if !undefinedValues.isEmpty {
                Section("Other labels") {
                    ForEach(undefinedValues, id: \.self) { value in
                        Picker(value, selection: binding(for: value, default: .warn)) {
                            ForEach(LabelVisibility.allCases, id: \.self) { Text($0.label).tag($0) }
                        }
                    }
                }
            }

            if service.did != Moderation.bskyLabelerDid {
                Section {
                    Button("Unsubscribe", role: .destructive) {
                        Task { await store.unsubscribe(service.did, session) }
                    }
                }
            }
        }
        .navigationTitle(service.name)
        .navigationBarTitleDisplayMode(.inline)
    }

    private func binding(for label: String, default def: LabelVisibility) -> Binding<LabelVisibility> {
        Binding(
            get: { store.setting(labeler: service.did, label: label, default: def) },
            set: { new in Task { await store.setVisibility(new, labeler: service.did, label: label, session) } })
    }
}

private struct AddLabelerSheet: View {
    let store: ModerationStore

    @Environment(SessionStore.self) private var session
    @Environment(\.dismiss) private var dismiss
    @State private var input = ""
    @State private var found: LabelerService?
    @State private var searching = false
    @State private var notFound = false

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Handle or DID", text: $input)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .onSubmit { Task { await search() } }
                    Button(searching ? "Looking up…" : "Look up") { Task { await search() } }
                        .disabled(searching || input.trimmingCharacters(in: .whitespaces).isEmpty)
                } footer: {
                    Text("Moderation services publish a labeler record. Enter the account's handle to find it.")
                }

                if notFound {
                    Text("That account doesn't run a moderation service.")
                        .font(.caption).foregroundStyle(.secondary)
                }

                if let found {
                    Section {
                        HStack(spacing: 10) {
                            AvatarView(url: found.creator?.avatar, size: 40)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(found.name).font(.subheadline)
                                Text("\(found.policies?.labelValues?.count ?? 0) labels")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        Button("Subscribe") {
                            Task {
                                await store.subscribe(found.did, session)
                                dismiss()
                            }
                        }
                        .disabled(store.isSubscribed(found.did))
                    }
                }
            }
            .navigationTitle("Add labeller")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
            }
        }
    }

    private func search() async {
        searching = true
        notFound = false
        defer { searching = false }
        found = await store.lookup(input, session)
        notFound = found == nil
    }
}
