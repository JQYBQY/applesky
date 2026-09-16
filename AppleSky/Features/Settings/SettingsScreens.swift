import SwiftUI

/// Settings: theme, content prefs, storage usage + cache clearing, moderation lists (artsky parity).
struct SettingsScreen: View {
    @Environment(SessionStore.self) private var session
    @Environment(AppSettings.self) private var settings
    @Environment(Router.self) private var router

    @State private var diskBytes = 0
    @State private var copiedVersion = false
    @State private var clearing = false
    @State private var confirmClearAll = false
    /// Synced with Bluesky preferences, so it matches every other client.
    @State private var threadSort: ThreadSort = .hotness

    var body: some View {
        List {
            Section("Appearance") {
                Picker("Theme", selection: Binding(get: { settings.theme }, set: { settings.theme = $0 })) {
                    ForEach(ThemeMode.allCases, id: \.self) { Text($0.label).tag($0) }
                }
                Picker("Adult content", selection: Binding(get: { settings.nsfw }, set: { settings.nsfw = $0 })) {
                    ForEach(NsfwPreference.allCases, id: \.self) { Text($0.label).tag($0) }
                }
            }

            Section("Reading") {
                NavigationLink(value: Destination.translationSettings) {
                    Label("Translation", systemImage: "translate")
                }
            }

            if session.isLoggedIn {
                Section("Account") {
                    NavigationLink(value: Destination.account) {
                        Label("Handle, email & data", systemImage: "person.text.rectangle")
                    }
                    NavigationLink(value: Destination.bookmarks) {
                        Label("Bookmarks", systemImage: "bookmark")
                    }
                    NavigationLink(value: Destination.notificationSettings) {
                        Label("Notifications", systemImage: "bell.badge")
                    }
                }

                Section("Threads") {
                    Picker("Reply order", selection: Binding(
                        get: { threadSort },
                        set: { new in
                            threadSort = new
                            Task { try? await session.withAuthRetry { t in try await BskyAPI.setThreadSort(t, new) } }
                        })) {
                        ForEach(ThreadSort.allCases, id: \.self) { Text($0.label).tag($0) }
                    }
                }

                Section("Moderation") {
                    NavigationLink(value: Destination.blockedAndMuted) {
                        Label("Blocked & muted accounts", systemImage: "hand.raised")
                    }
                    NavigationLink(value: Destination.mutedWords) {
                        Label("Muted words", systemImage: "speaker.slash")
                    }
                    NavigationLink(value: Destination.labelers) {
                        Label("Moderation services", systemImage: "checkmark.shield")
                    }
                    NavigationLink(value: Destination.lists(actor: session.activeDid ?? "")) {
                        Label("Lists", systemImage: "list.bullet.rectangle")
                    }
                    NavigationLink(value: Destination.feedManager) {
                        Label("Feeds & mix", systemImage: "slider.horizontal.3")
                    }
                }
            }

            Section {
                LabeledContent("Image cache", value: formatBytes(diskBytes))
                LabeledContent("App data", value: formatBytes(appDataBytes()))
                Button(clearing ? "Clearing…" : "Clear image cache") {
                    Task {
                        clearing = true
                        await ImageLoader.shared.clearDisk()
                        diskBytes = ImageLoader.diskUsageBytes()
                        clearing = false
                    }
                }
                .disabled(clearing || diskBytes == 0)
                Button("Clear all local data", role: .destructive) {
                    confirmClearAll = true
                }
            } header: {
                Text("Storage")
            } footer: {
                Text("AppleSky keeps almost nothing on your iPhone: images live in a \(formatBytes(ImageLoader.diskCapBytes))-capped cache iOS can purge anytime, and app data is just your preferences. Sessions stay in the Keychain.")
            }

            Section {
                LabeledContent("Version", value: AppVersion.short)
                LabeledContent("Build", value: AppVersion.build)
                Button {
                    UIPasteboard.general.string = AppVersion.full
                    copiedVersion = true
                } label: {
                    Label(copiedVersion ? "Copied “\(AppVersion.full)”" : "Copy version info",
                          systemImage: copiedVersion ? "checkmark" : "doc.on.doc")
                }
                Link(destination: URL(string: "https://github.com/x1nn1x/applesky")!) {
                    Label("AppleSky on GitHub", systemImage: "chevron.left.forwardslash.chevron.right")
                }
                Link(destination: URL(string: "https://github.com/purpleskyart/artsky")!) {
                    Label("artsky (web version)", systemImage: "globe")
                }
            } header: {
                Text("About")
            } footer: {
                Text("The sideloaded file is named AppleSky-\(AppVersion.short)-\(AppVersion.build).ipa, so the file and this screen always match.")
            }
        }
        .navigationTitle("Settings")
        .task {
            diskBytes = ImageLoader.diskUsageBytes()
            if session.isLoggedIn { threadSort = await BskyAPI.threadSort(session.transport) ?? .hotness }
        }
        .confirmationDialog("Clear all local data?", isPresented: $confirmClearAll, titleVisibility: .visible) {
            Button("Yes, clear everything", role: .destructive) {
                Task { await clearAll() }
            }
        } message: {
            Text("Removes caches, preferences and signs out all accounts.")
        }
    }

    private func appDataBytes() -> Int {
        guard let dict = UserDefaults.standard.persistentDomain(forName: Bundle.main.bundleIdentifier ?? "") else { return 0 }
        return (try? PropertyListSerialization.data(fromPropertyList: dict, format: .binary, options: 0).count) ?? 0
    }

    private func clearAll() async {
        await ImageLoader.shared.clearDisk()
        if let bundle = Bundle.main.bundleIdentifier {
            UserDefaults.standard.removePersistentDomain(forName: bundle)
        }
        for account in session.accounts {
            await session.logout(did: account.did)
        }
        InteractionStore.shared.reset()
        BoardsStore.shared.reset()
        SavedThreadsStore.shared.reset()
        diskBytes = ImageLoader.diskUsageBytes()
    }
}

/// The running build's version, read from the bundle so it can never drift from the binary.
enum AppVersion {
    static let short = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "—"
    static let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "—"
    /// e.g. "AppleSky 0.1.0 (1)" — what the Copy button puts on the clipboard.
    static var full: String { "AppleSky \(short) (\(build))" }
}

func formatBytes(_ n: Int) -> String {
    ByteCountFormatter.string(fromByteCount: Int64(n), countStyle: .file)
}

/// Blocked & muted account lists with undo (artsky BlockedAndMutedModal).
struct BlockedAndMutedScreen: View {
    @Environment(SessionStore.self) private var session
    @Environment(Router.self) private var router
    @State private var blocked: [ProfileViewBasic] = []
    @State private var muted: [ProfileViewBasic] = []
    @State private var loading = true

    var body: some View {
        List {
            Section("Blocked") {
                if blocked.isEmpty && !loading { Text("No blocked accounts").foregroundStyle(.secondary) }
                ForEach(blocked) { user in
                    row(user, actionTitle: "Unblock") {
                        if let blockUri = user.viewer?.blocking {
                            try? await session.withAuthRetry { t in try await BskyAPI.deleteRecord(t, atUri: blockUri) }
                            blocked.removeAll { $0.did == user.did }
                        }
                    }
                }
            }
            Section("Muted") {
                if muted.isEmpty && !loading { Text("No muted accounts").foregroundStyle(.secondary) }
                ForEach(muted) { user in
                    row(user, actionTitle: "Unmute") {
                        try? await session.withAuthRetry { t in try await BskyAPI.unmuteActor(t, actor: user.did) }
                        muted.removeAll { $0.did == user.did }
                    }
                }
            }
        }
        .navigationTitle("Blocked & muted")
        .navigationBarTitleDisplayMode(.inline)
        .overlay { if loading { ProgressView() } }
        .task {
            blocked = (try? await session.withAuthRetry { t in try await BskyAPI.blockedAccounts(t) }.blocks) ?? []
            muted = (try? await session.withAuthRetry { t in try await BskyAPI.mutedAccounts(t) }.mutes) ?? []
            loading = false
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

/// Muted words stored in Bluesky preferences (syncs with every Bluesky client).
struct MutedWordsScreen: View {
    @Environment(SessionStore.self) private var session
    @State private var words: [(id: String?, value: String)] = []
    @State private var newWord = ""
    @State private var loading = true
    @State private var error: String?

    var body: some View {
        List {
            Section {
                HStack {
                    TextField("Add a word or phrase", text: $newWord)
                        .onSubmit { Task { await add() } }
                    Button("Add") { Task { await add() } }
                        .disabled(newWord.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            } footer: {
                Text("Muted words are stored in your Bluesky preferences and apply in every client.")
            }
            Section {
                if words.isEmpty && !loading { Text("No muted words").foregroundStyle(.secondary) }
                ForEach(Array(words.enumerated()), id: \.offset) { _, word in
                    Text(word.value)
                }
                .onDelete { indexSet in
                    words.remove(atOffsets: indexSet)
                    Task { await save() }
                }
            }
            if let error { Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(.red) }
        }
        .navigationTitle("Muted words")
        .navigationBarTitleDisplayMode(.inline)
        .overlay { if loading { ProgressView() } }
        .task { await load() }
    }

    private func load() async {
        defer { loading = false }
        guard let prefs = try? await session.withAuthRetry({ t in try await BskyAPI.preferences(t) }) else { return }
        for p in prefs where p["$type"]?.stringValue == "app.bsky.actor.defs#mutedWordsPref" {
            words = (p["items"]?.arrayValue ?? []).compactMap { item in
                guard let v = item["value"]?.stringValue else { return nil }
                return (item["id"]?.stringValue, v)
            }
        }
    }

    private func add() async {
        let w = newWord.trimmingCharacters(in: .whitespaces)
        guard !w.isEmpty else { return }
        words.append((nil, w))
        newWord = ""
        await save()
    }

    private func save() async {
        do {
            var prefs = try await session.withAuthRetry { t in try await BskyAPI.preferences(t) }
            let items: [JSONValue] = words.map { word in
                var obj: [String: JSONValue] = [
                    "value": .string(word.value),
                    "targets": .array([.string("content"), .string("tag")]),
                    "actorTarget": .string("all"),
                ]
                if let id = word.id { obj["id"] = .string(id) }
                return .object(obj)
            }
            let newPref: JSONValue = .object([
                "$type": .string("app.bsky.actor.defs#mutedWordsPref"),
                "items": .array(items),
            ])
            prefs.removeAll { $0["$type"]?.stringValue == "app.bsky.actor.defs#mutedWordsPref" }
            prefs.append(newPref)
            try await session.withAuthRetry { [prefs] t in try await BskyAPI.putPreferences(t, preferences: prefs) }
            error = nil
        } catch {
            self.error = friendlyError(error)
        }
    }
}

/// Saved feeds + percentage feed mix (artsky FeedSelector + FeedMix).
struct FeedManagerScreen: View {
    @Environment(SessionStore.self) private var session
    @Environment(AppSettings.self) private var settings
    @State private var addInput = ""
    @State private var addError: String?
    @State private var feeds: [FeedSource] = BuiltinFeeds.guestSources

    var body: some View {
        List {
            Section {
                Toggle("Enable feed mix", isOn: Binding(get: { settings.feedMixEnabled }, set: { settings.feedMixEnabled = $0 }))
            } footer: {
                Text("Blend several feeds into one masonry. Every feed you add takes an even share — two feeds are 50/50 — until you nudge one up or down.")
            }

            if settings.feedMixEnabled {
                Section("Mix") {
                    ForEach(settings.activeFeeds, id: \.source.id) { entry in
                        let share = Binding(
                            get: { settings.share(of: entry.source) },
                            set: { settings.setShare($0, for: entry.source) }
                        )
                        Stepper(value: share, in: 0...AppSettings.maxShare) {
                            HStack {
                                Text(entry.source.label)
                                Spacer()
                                Text("\(settings.percent(of: entry.source))%")
                                    .foregroundStyle(.secondary)
                                    .monospacedDigit()
                            }
                        }
                    }
                }
            }

            Section(settings.feedMixEnabled ? "Add to mix" : "Feeds") {
                ForEach(feeds) { feed in
                    Button {
                        if settings.feedMixEnabled {
                            // Toggling: on at an even share, or off again.
                            settings.setShare(settings.share(of: feed) > 0 ? 0 : 1, for: feed)
                        } else {
                            settings.selectedFeed = feed
                        }
                    } label: {
                        HStack {
                            Text(feed.label)
                            Spacer()
                            if settings.feedMixEnabled {
                                if settings.share(of: feed) > 0 { Image(systemName: "checkmark") }
                            } else if settings.selectedFeed == feed {
                                Image(systemName: "checkmark")
                            }
                        }
                    }
                    .buttonStyle(.plain)
                }
            }

            Section {
                TextField("bsky.app feed URL or at:// URI", text: $addInput)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                Button("Add feed") { Task { await addFeed() } }
                    .disabled(addInput.trimmingCharacters(in: .whitespaces).isEmpty)
                if let addError { Text(addError).font(.caption).foregroundStyle(.red) }
            } header: {
                Text("Add a feed by URL")
            }
        }
        .navigationTitle("Feeds & mix")
        .navigationBarTitleDisplayMode(.inline)
        .task { await loadSaved() }
    }

    private func loadSaved() async {
        guard session.isLoggedIn else { return }
        guard let prefs = try? await session.withAuthRetry({ t in try await BskyAPI.preferences(t) }) else { return }
        var uris: [String] = []
        for p in prefs where p["$type"]?.stringValue == "app.bsky.actor.defs#savedFeedsPrefV2" {
            for item in p["items"]?.arrayValue ?? [] where item["type"]?.stringValue == "feed" {
                if let v = item["value"]?.stringValue { uris.append(v) }
            }
        }
        for uri in uris where !feeds.contains(where: { $0.uri == uri }) {
            if let gen = try? await session.withAuthRetry({ t in try await BskyAPI.feedGenerator(t, uri: uri) }) {
                feeds.append(FeedSource(kind: .custom, label: gen.displayName ?? "Feed", uri: uri,
                                        acceptsInteractions: gen.acceptsInteractions))
            }
        }
    }

    /// Accepts at:// URIs and https://bsky.app/profile/<actor>/feed/<slug> URLs (artsky parity).
    private func addFeed() async {
        addError = nil
        let input = addInput.trimmingCharacters(in: .whitespaces)
        do {
            var uri = input
            if !input.hasPrefix("at://") {
                guard let url = URL(string: input),
                      url.host()?.contains("bsky.app") == true else {
                    addError = "Enter an at:// URI or a bsky.app feed link"
                    return
                }
                let parts = url.path().split(separator: "/").map(String.init)
                guard parts.count >= 4, parts[0] == "profile", parts[2] == "feed" else {
                    addError = "That doesn't look like a feed link"
                    return
                }
                let did = parts[1].hasPrefix("did:") ? parts[1]
                    : try await BskyAPI.resolveHandle(session.transport, handle: parts[1])
                uri = "at://\(did)/app.bsky.feed.generator/\(parts[3])"
            }
            let gen = try await session.withAuthRetry { [uri] t in try await BskyAPI.feedGenerator(t, uri: uri) }
            let source = FeedSource(kind: .custom, label: gen.displayName ?? "Feed", uri: uri,
                                    acceptsInteractions: gen.acceptsInteractions)
            if !feeds.contains(where: { $0.uri == uri }) { feeds.append(source) }
            settings.selectedFeed = source
            addInput = ""
        } catch {
            addError = friendlyError(error)
        }
    }
}
