import SwiftUI

/// Settings: theme, content prefs, storage usage + cache clearing, moderation lists (artsky parity).
struct SettingsScreen: View {
    @Environment(SessionStore.self) private var session
    @Environment(AppSettings.self) private var settings

    @AppStorage("showMediaCredits") private var showMediaCredits = true
    @State private var diskBytes = 0
    @State private var preferenceBytes: Int?
    @State private var choosingAccent = false
    @State private var copiedVersion = false
    @State private var clearing = false
    @State private var confirmClearAll = false
    /// Synced with Bluesky preferences, so it matches every other client.
    @State private var threadSort: ThreadSort = .hotness

    var body: some View {
        @Bindable var settings = settings
        List {
            if let did = session.active?.did {
                Section("Feeds & lists") {
                    NavigationLink(value: Destination.feedManager) {
                        Label("Feeds & mix", systemImage: "slider.horizontal.3")
                    }
                    NavigationLink(value: Destination.lists(actor: did)) {
                        Label("Lists", systemImage: "list.bullet.rectangle")
                    }
                }
            }

            Section {
                NavigationLink { GestureSettings() } label: {
                    Label("Gestures & playback", systemImage: "hand.tap")
                }
                NavigationLink { BlueskyLinkSettings() } label: {
                    Label("Open Bluesky links", systemImage: "safari")
                }
            }
            Section("Appearance") {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Theme").accessibilityHidden(true)
                    Picker("Theme", selection: $settings.theme) {
                        ForEach(ThemeMode.allCases, id: \.self) { mode in
                            Text(mode.label).tag(mode)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .accessibilityHint("Auto follows your device appearance.")
                    .accessibilityIdentifier("theme-mode")
                }
                .padding(.vertical, 4)
                Toggle(isOn: $settings.textOnly) {
                    Text("Text Only")
                    Text("Hide photos and videos while keeping their posts.")
                }
                .accessibilityIdentifier("text-only")
                Toggle("Show captions in Reels", isOn: $settings.reelCaptions)
                Button {
                    choosingAccent = true
                } label: {
                    HStack {
                        Text("Accent color")
                        Spacer()
                        Circle().fill(settings.accent.color).frame(width: 18, height: 18)
                        Text(settings.accent.label).foregroundStyle(.secondary)
                        Image(systemName: "chevron.up.chevron.down").font(.caption).foregroundStyle(.secondary)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("accent-color")
                .popover(isPresented: $choosingAccent) {
                    // Native menus template their icons with the selected tint.
                    ScrollView {
                        VStack(spacing: 0) {
                            ForEach(AppAccent.allCases, id: \.self) { accent in
                                Button {
                                    settings.accent = accent
                                    choosingAccent = false
                                } label: {
                                    HStack(spacing: 12) {
                                        Circle().fill(accent.color).frame(width: 18, height: 18)
                                            .overlay(Circle().strokeBorder(.primary.opacity(0.12)))
                                        Text(accent.label)
                                        Spacer()
                                        if settings.accent == accent {
                                            Image(systemName: "checkmark").foregroundStyle(accent.color)
                                        }
                                    }
                                    .frame(minHeight: 44)
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel(accent.label)
                                .accessibilityAddTraits(settings.accent == accent ? .isSelected : [])
                            }
                        }
                        .padding(.horizontal, 20).padding(.vertical, 6)
                    }
                    .frame(width: 240, height: 320)
                    .presentationCompactAdaptation(.popover)
                }
            }

            Section {
                NavigationLink(value: Destination.translationSettings) {
                    Label("Translation", systemImage: "translate")
                }
                NavigationLink(value: Destination.moderationSettings) {
                    Label("Moderation settings", systemImage: "checkmark.shield")
                }
                if session.isLoggedIn {
                    Picker("Reply order", selection: Binding(
                        get: { threadSort },
                        set: { new in
                            threadSort = new
                            session.chooseCommentOrder(new)
                        })) {
                        ForEach(ThreadSort.allCases, id: \.self) { Text($0.label).tag($0) }
                    }
                    .menuOrder(.fixed)
                }
            } header: {
                Text("Preferences")
            } footer: {
                if session.isLoggedIn, threadSort == .hotness {
                    Text("For You shows replies in the order Bluesky sends them. Choose Most liked to see replies with the most likes first.")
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
            }

            Section {
                Toggle("Show media credits", isOn: $showMediaCredits)
                    .onChange(of: showMediaCredits) {
                        if !showMediaCredits {
                            MediaOriginLookup.shared.clear()
                            Task { await MediaOriginCache.shared.clear() }
                        }
                    }
            } footer: {
                Text("Looks for earlier uploads using public post links, mentions and words from captions or image descriptions on Bluesky. Preview comparisons stay on this device. An earlier post doesn’t prove authorship.")
            }

            Section {
                LabeledContent("Image cache", value: formatBytes(diskBytes))
                LabeledContent("Preferences", value: preferenceBytes.map(formatBytes) ?? "…")
                Button(clearing ? "Clearing…" : "Clear image cache") {
                    Task {
                        clearing = true
                        await ImageLoader.shared.clearDisk()
                        diskBytes = await ImageLoader.diskUsageBytes()
                        clearing = false
                    }
                }
                .disabled(clearing || diskBytes == 0)
                Button("Reset preferences and sign out", role: .destructive) {
                    confirmClearAll = true
                }
            } header: {
                Text("Storage")
            } footer: {
                Text("The image cache holds up to \(formatBytes(ImageLoader.diskCapBytes)). The preferences size excludes your library, browsing history and account data.")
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
                Link(destination: URL(string: "https://github.com/JQYBQY/applesky")!) {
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
        .task(id: session.generation) {
            let size = await Self.preferenceSize()
            if !Task.isCancelled { preferenceBytes = size }
        }
        .task {
            diskBytes = await ImageLoader.diskUsageBytes()
            if session.isLoggedIn { threadSort = await session.commentOrder() ?? .hotness }
        }
        .confirmationDialog("Reset preferences and sign out?", isPresented: $confirmClearAll, titleVisibility: .visible) {
            Button("Reset and sign out", role: .destructive) {
                Task { await clearAll() }
            }
        } message: {
            Text("This clears the image cache, preferences, local interactions and translation key, and signs out all accounts. Your library and browsing history stay on this device.")
        }
    }

    // Serializing the entire defaults domain during body evaluation also
    // charged every unrelated settings update for a fresh storage estimate.
    @concurrent private static func preferenceSize() async -> Int {
        guard let dict = UserDefaults.standard.persistentDomain(forName: Bundle.main.bundleIdentifier ?? "") else { return 0 }
        return (try? PropertyListSerialization.data(fromPropertyList: dict, format: .binary, options: 0).count) ?? 0
    }

    private func clearAll() async {
        MediaOriginLookup.shared.clear()
        await MediaOriginCache.shared.clear()
        await ImageLoader.shared.clearDisk()
        NavigationResume.clear()
        if let bundle = Bundle.main.bundleIdentifier {
            UserDefaults.standard.removePersistentDomain(forName: bundle)
        }
        for account in session.accounts {
            await session.logout(did: account.did)
        }
        session.forgetAllLogins()
        // Reset before wiping: reset flushes in-memory state to disk, which would
        // otherwise resurrect the files deleteAllData just removed.
        InteractionStore.shared.reset()
        InteractionStore.deleteAllData()
        // The reader's own DeepL key is data too — "clear all data" means it.
        DeepL.saveKey(nil)
        BoardsStore.shared.reset()
        preferenceBytes = await Self.preferenceSize()
        diskBytes = await ImageLoader.diskUsageBytes()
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

/// Saved feeds + mix for Home and Flow. Adding uses the same popular/search directory as
/// the feed switcher's "Add a feed" sheet.
struct FeedManagerScreen: View {
    @Environment(SessionStore.self) private var session
    @Environment(AppSettings.self) private var settings
    @State private var channel: FeedChannel = .home
    @State private var feeds: [FeedSource] = BuiltinFeeds.guestSources
    @State private var query = ""
    @State private var results: [GeneratorView] = []
    @State private var popular: [GeneratorView] = []
    @State private var lookup: Task<Void, Never>?
    @State private var link = ""
    @State private var adding: String?
    @State private var loading = false
    @State private var addError: String?

    private var trimmedQuery: String { query.trimmingCharacters(in: .whitespaces) }
    private var shown: [GeneratorView] { trimmedQuery.isEmpty ? popular : results }

    var body: some View {
        List {
            Section {
                Picker("Section", selection: $channel) {
                    Text("Home").tag(FeedChannel.home)
                    Text("Reels").tag(FeedChannel.onePost)
                }
                .pickerStyle(.segmented)
            } footer: {
                Text(channel == .home
                     ? "Home blends feeds into the masonry. Two feeds are 50/50 until you nudge one."
                     : "Reels keep its own feeds. Changes here stick across launches.")
            }

            Section("Mix") {
                let mix = settings.activeFeeds(for: channel)
                let shares = FeedShares(mix)
                ForEach(mix, id: \.source.id) { entry in
                    let share = Binding(
                        get: { settings.share(of: entry.source, in: channel) },
                        set: { settings.setShare($0, for: entry.source, in: channel) }
                    )
                    Stepper(value: share, in: 0...AppSettings.maxShare) {
                        HStack {
                            Text(entry.source.label)
                            Spacer()
                            Text("\(shares.percent(entry.source))%")
                                .foregroundStyle(.secondary)
                                .monospacedDigit()
                        }
                    }
                }
            }

            Section("Your feeds") {
                ForEach(session.isLoggedIn ? [BuiltinFeeds.trendingPosts] + feeds : feeds) { feed in
                    Button {
                        settings.toggleFeed(feed, in: channel)
                    } label: {
                        HStack {
                            Text(feed.label)
                            Spacer()
                            if settings.share(of: feed, in: channel) > 0 {
                                Image(systemName: "checkmark")
                            }
                        }
                    }
                    .buttonStyle(.plain)
                }
            }

            Section {
                TextField("bsky.app feed link or at:// URI", text: $link)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .keyboardType(.URL)
                    .submitLabel(.go)
                    .onSubmit { Task { await addLink() } }
                Button("Add from link") { Task { await addLink() } }
                    .disabled(link.trimmingCharacters(in: .whitespaces).isEmpty)
                if let addError {
                    Text(addError).font(.caption).foregroundStyle(.red)
                }
            } header: {
                Text("Paste a link")
            } footer: {
                Text(session.isLoggedIn
                     ? "Feeds you add are saved to your Bluesky account and stay on after you quit the app."
                     : "Sign in to keep feeds you add on your account.")
            }

            Section {
                TextField("Search feeds", text: $query)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .submitLabel(.search)
            } header: {
                Text("Search feeds")
            }

            Section {
                if loading && shown.isEmpty {
                    ProgressView()
                        .frame(maxWidth: .infinity)
                }
                ForEach(shown) { feed in
                    discoveryRow(feed)
                }
                if !loading, shown.isEmpty, !trimmedQuery.isEmpty {
                    Text("No feeds found").font(.footnote).foregroundStyle(.secondary)
                }
            } header: {
                Text(trimmedQuery.isEmpty ? "Popular feeds" : "Results")
            }
        }
        .navigationTitle("Feeds & mix")
        .navigationBarTitleDisplayMode(.inline)
        .task {
            await loadSaved()
            await loadPopular()
        }
        .onChange(of: query) { _, typed in search(typed) }
        .onDisappear { lookup?.cancel() }
    }

    private func discoveryRow(_ feed: GeneratorView) -> some View {
        Button {
            Task { await add(feed) }
        } label: {
            HStack(spacing: 10) {
                CachedImage(url: feed.avatar.flatMap(URL.init(string:)), targetWidth: 80)
                    .frame(width: 40, height: 40)
                    .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
                VStack(alignment: .leading, spacing: 2) {
                    Text(FeedSource.cleanLabel(feed.displayName))
                        .font(.subheadline.weight(.medium))
                        .lineLimit(1)
                    if let creator = feed.creator {
                        Text("by @\(creator.handle)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    if let description = feed.description, !description.isEmpty {
                        Text(description)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                    }
                }
                Spacer(minLength: 0)
                if adding == feed.uri {
                    ProgressView()
                } else if feeds.contains(where: { $0.uri == feed.uri }) {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.title3)
                        .foregroundStyle(.secondary)
                } else {
                    Image(systemName: "plus.circle.fill")
                        .font(.title3)
                        .foregroundStyle(Color.accentColor)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Add \(FeedSource.cleanLabel(feed.displayName))")
    }

    // MARK: Loading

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
                feeds.append(FeedSource.fromGenerator(gen))
            }
        }
    }

    private func loadPopular() async {
        guard popular.isEmpty else { return }
        loading = true
        defer { loading = false }
        popular = (try? await session.withAuthRetry { t in try await BskyAPI.popularFeeds(t) }) ?? []
    }

    private func search(_ typed: String) {
        lookup?.cancel()
        let q = typed.trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty else { results = []; return }
        lookup = Task {
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled else { return }
            loading = true
            defer { loading = false }
            let found = (try? await session.withAuthRetry { t in
                try await BskyAPI.popularFeeds(t, query: q)
            }) ?? []
            guard !Task.isCancelled else { return }
            results = found
        }
    }

    // MARK: Adding

    private func add(_ feed: GeneratorView) async {
        adding = feed.uri
        defer { adding = nil }
        let source = FeedSource.fromGenerator(feed)
        if session.isLoggedIn {
            do {
                try await session.withAuthRetry { [uri = feed.uri] t in try await BskyAPI.saveFeed(t, uri: uri) }
            } catch {
                addError = friendlyError(error)
                return
            }
        }
        if !feeds.contains(where: { $0.id == source.id }) {
            feeds.append(source)
        }
        if settings.share(of: source, in: channel) == 0 {
            settings.toggleFeed(source, in: channel)
        }
        addError = nil
    }

    private func addLink() async {
        addError = nil
        let input = link.trimmingCharacters(in: .whitespaces)
        guard !input.isEmpty else { return }
        do {
            var uri = input
            if !input.hasPrefix("at://") {
                guard let url = URL(string: input), url.host()?.contains("bsky.app") == true else {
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
            let generator = try await session.withAuthRetry { [uri] t in
                try await BskyAPI.feedGenerator(t, uri: uri)
            }
            link = ""
            await add(generator)
        } catch {
            addError = friendlyError(error)
        }
    }
}
