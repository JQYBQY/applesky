import SwiftUI

/// One page for on-device filtering and the signed-in account's moderation tools.
struct ModerationSettingsScreen: View {
    @Environment(SessionStore.self) private var session

    var body: some View {
        ModerationPage(did: session.active?.did).id(session.active?.did)
    }
}

private struct ModerationPage: View {
    let did: String?
    @Environment(SessionStore.self) private var session
    @Environment(AppSettings.self) private var settings
    @State private var store = ModerationStore()
    @State private var adding = false
    @State private var newWord = ""

    private var trimmed: String { newWord.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        List {
            Section {
                Picker("Adult content", selection: Binding(get: { settings.nsfw }, set: { settings.nsfw = $0 })) {
                    ForEach(NsfwPreference.allCases, id: \.self) { Text($0.label).tag($0) }
                }
            }
            if let did {
                if store.loaded { mutedWords(did: did) }
                Section("Accounts") {
                    AccountRestrictions(did: did, blocked: true)
                    AccountRestrictions(did: did, blocked: false)
                }
                if let error = store.error {
                    Section {
                        Text(error).foregroundStyle(.red).font(.footnote)
                        Button("Reload") { Task { await store.load(session) } }
                    }
                }
                if store.loaded {
                    services
                } else if store.loading {
                    ProgressView().frame(maxWidth: .infinity)
                }
            }
        }
        .navigationTitle("Moderation settings")
        .navigationBarTitleDisplayMode(.inline)
        .scrollDismissesKeyboard(.interactively)
        .task { if !store.loaded, did != nil { await store.load(session) } }
        .refreshable { if did != nil { await store.load(session) } }
        .sheet(isPresented: $adding) {
            AddLabelerSheet(store: store)
        }
    }

    private var services: some View {
        Section("Moderation services") {
            if !store.loading, store.services.isEmpty {
                Text("Couldn’t load services. Pull to refresh.")
                    .font(.footnote).foregroundStyle(.secondary)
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
            Button("Add a labeller", systemImage: "plus") { adding = true }
        }
        .disabled(store.loading || store.savingWords)
    }

    private func mutedWords(did: String) -> some View {
        Section("Muted words") {
            HStack {
                TextField("Add a word or phrase", text: $newWord).onSubmit(addWord)
                Button("Add", action: addWord)
                    .buttonStyle(.borderless)
                    .disabled(trimmed.isEmpty)
            }
            ForEach(Array(store.words.enumerated()), id: \.offset) { _, word in
                if let value = word["value"]?.stringValue { Text(value) }
            }
            .onDelete { indices in
                var words = store.words
                words.remove(atOffsets: indices)
                Task { await store.saveWords(words, session: session, did: did) }
            }
        }
        .disabled(store.loading || store.savingWords)
    }

    private func addWord() {
        let word = trimmed
        guard let did, !word.isEmpty else { return }
        let item: JSONValue = .object([
            "value": .string(word),
            "targets": .array([.string("content"), .string("tag")]),
            "actorTarget": .string("all"),
        ])
        let words = store.words + [item]
        Task {
            if await store.saveWords(words, session: session, did: did), trimmed == word { newWord = "" }
        }
    }
}

/// Loading only the list that's expanded keeps large account lists out of the way.
private struct AccountRestrictions: View {
    let did: String
    let blocked: Bool
    @Environment(SessionStore.self) private var session
    @Environment(Router.self) private var router
    @State private var expanded = false
    @State private var accounts: [ProfileViewBasic]?
    @State private var error: String?
    @State private var busy: Set<String> = []

    var body: some View {
        DisclosureGroup(isExpanded: $expanded) {
            if let error {
                Text(error).font(.footnote).foregroundStyle(.red)
                Button("Retry") { Task { await load() } }
            }
            if let accounts {
                if accounts.isEmpty {
                    Text(blocked ? "No blocked accounts" : "No muted accounts").foregroundStyle(.secondary)
                }
                ForEach(accounts) { user in
                    row(user, actionTitle: blocked ? "Unblock" : "Unmute") { await undo(user) }
                        .disabled(busy.contains(user.did))
                }
            } else if error == nil {
                ProgressView()
            }
        } label: {
            Label(blocked ? "Blocked accounts" : "Muted accounts",
                  systemImage: blocked ? "hand.raised" : "speaker.slash")
        }
        .task(id: expanded) { if expanded { await load() } }
    }

    private func load() async {
        guard session.active?.did == did else { return }
        error = nil
        do {
            let fetched = try await session.withAuthRetry { [blocked] t in
                if blocked { return try await BskyAPI.blockedAccounts(t).blocks }
                return try await BskyAPI.mutedAccounts(t).mutes
            }
            guard !Task.isCancelled, session.active?.did == did else { return }
            accounts = fetched
        } catch {
            self.error = friendlyError(error)
        }
    }

    private func undo(_ user: ProfileViewBasic) async {
        guard session.active?.did == did, busy.insert(user.did).inserted else { return }
        defer { busy.remove(user.did) }
        do {
            if blocked {
                guard let uri = user.viewer?.blocking else { return }
                try await session.withAuthRetry { t in try await BskyAPI.deleteRecord(t, atUri: uri) }
            } else {
                try await session.withAuthRetry { t in try await BskyAPI.unmuteActor(t, actor: user.did) }
            }
            accounts?.removeAll { $0.did == user.did }
            error = nil
        } catch {
            self.error = friendlyError(error)
        }
    }

    private func row(_ user: ProfileViewBasic, actionTitle: String, action: @escaping () async -> Void) -> some View {
        HStack(spacing: 10) {
            Button {
                router.push(.profile(actor: user.did))
            } label: {
                HStack(spacing: 10) {
                    AvatarView(url: user.avatar, size: 36)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(user.name).font(.subheadline).lineLimit(1)
                        Text("@\(user.handle)").font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            .buttonStyle(.plain)
            Spacer()
            Button(actionTitle) { Task { await action() } }
                .buttonStyle(.bordered)
                .font(.caption)
        }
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
