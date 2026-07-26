import SwiftUI

struct FeedScreen: View {
    @Environment(SessionStore.self) private var session
    @Environment(AppSettings.self) private var settings
    @Environment(Router.self) private var router

    @State private var store: FeedStore?
    @State private var savedFeeds: [FeedSource] = []
    @State private var scrollToTop = 0
    @State private var interactions = InteractionStore.shared

    private var feedTitle: String {
        settings.feedMixEnabled && !settings.feedMix.isEmpty ? "Mix" : settings.selectedFeed.label
    }

    var body: some View {
        Group {
            if let store {
                content(store)
            } else {
                ProgressView()
            }
        }
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { toolbarContent }
        .task(id: session.generation) {
            let s = store ?? FeedStore(session: session, settings: settings)
            if store == nil { store = s }
            if s.items.isEmpty { await s.refresh() }
            await interactions.loadDownvotesIfNeeded(session: session)
            await loadSavedFeeds()
        }
        .onChange(of: router.homeRetapSignal) {
            // Home re-tap: hide read posts and scroll to top (artsky parity).
            settings.hideSeen = true
            scrollToTop += 1
            Task { await store?.refresh() }
        }
        .onChange(of: settings.selectedFeed) { Task { await store?.refresh() } }
        .onChange(of: settings.feedMixEnabled) { Task { await store?.refresh() } }
        .onChange(of: settings.mediaMode) { Task { await store?.refresh() } }
        .onChange(of: settings.nsfw) { Task { await store?.refresh() } }
    }

    @ViewBuilder
    private func content(_ store: FeedStore) -> some View {
        let items = store.items.filter { !interactions.isHidden($0.post.uri) }
        if store.isLoading && items.isEmpty {
            ProgressView("Loading feed…")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if let error = store.error, items.isEmpty {
            ErrorRetryView(message: error) { await store.refresh() }
        } else if items.isEmpty {
            ContentUnavailableView("No posts", systemImage: "photo.on.rectangle.angled",
                                   description: Text(settings.hideSeen ? "All caught up — read posts are hidden." : "Try a different feed or filter."))
        } else {
            MasonryGrid(items: items,
                        columns: settings.columns,
                        estimatedHeight: { item, w in
                            PostCardView.estimatedHeight(item: item, width: w, cardView: settings.cardView)
                        },
                        onReachEnd: { Task { await store.loadMore() } },
                        scrollToTopSignal: scrollToTop) { item, width in
                PostCardView(item: item, width: width)
            }
            .refreshable { await store.refresh() }
            .overlay(alignment: .bottom) {
                if store.isLoadingMore {
                    ProgressView()
                        .padding(8)
                        .glassEffect()
                        .padding(.bottom, 12)
                }
            }
        }
    }

    // MARK: Toolbar — feed name in the centre, compose + account on the right

    @ToolbarContentBuilder
    private var toolbarContent: some ToolbarContent {
        ToolbarItem(placement: .topBarLeading) {
            DrawerToggleButton()
        }
        ToolbarItem(placement: .principal) {
            feedMenu
        }
        ToolbarItemGroup(placement: .topBarTrailing) {
            Button("New post", systemImage: "square.and.pencil") {
                guard session.isLoggedIn else { router.showingLogin = true; return }
                router.showingCompose = true
            }
            AccountToolbarButton()
        }
    }

    /// The feed name is the feed switcher; view settings live in the left drawer where
    /// each one is a single tap ("View settings…" opens it).
    private var feedMenu: some View {
        Menu {
            Section("Feeds") {
                ForEach(allFeeds) { feed in
                    Button {
                        settings.feedMixEnabled = false
                        settings.selectedFeed = feed
                    } label: {
                        if !settings.feedMixEnabled && settings.selectedFeed == feed {
                            Label(feed.label, systemImage: "checkmark")
                        } else {
                            Text(feed.label)
                        }
                    }
                }
            }

            Section {
                Button("View settings…", systemImage: "slider.horizontal.3") {
                    withAnimation(.snappy(duration: 0.28)) { router.showingDrawer = true }
                }
            }

            Section {
                if session.isLoggedIn {
                    if !settings.feedMix.isEmpty {
                        Toggle("Feed mix", isOn: Binding(
                            get: { settings.feedMixEnabled },
                            set: { settings.feedMixEnabled = $0 }
                        ))
                    }
                    Button("Manage feeds & mix", systemImage: "slider.horizontal.3") {
                        router.push(.feedManager)
                    }
                }
                Button("Show read posts again", systemImage: "eye") {
                    settings.clearSeen()
                    Task { await store?.refresh() }
                }
            }
        } label: {
            HStack(spacing: 4) {
                Text(feedTitle)
                    .font(.headline)
                    .lineLimit(1)
                Image(systemName: "chevron.down")
                    .font(.caption2.weight(.bold))
            }
            .foregroundStyle(.primary)
            .contentShape(Rectangle())
        }
        .accessibilityLabel("Feed: \(feedTitle). Change feed")
    }

    private var allFeeds: [FeedSource] {
        var feeds = BuiltinFeeds.guestSources
        for f in savedFeeds where !feeds.contains(where: { $0.uri == f.uri }) {
            feeds.append(f)
        }
        return feeds
    }

    private func loadSavedFeeds() async {
        guard session.isLoggedIn else { savedFeeds = []; return }
        // Saved feed URIs live in Bluesky preferences (savedFeedsPrefV2).
        guard let prefs = try? await session.withAuthRetry({ t in try await BskyAPI.preferences(t) }) else { return }
        var uris: [String] = []
        for p in prefs where p["$type"]?.stringValue == "app.bsky.actor.defs#savedFeedsPrefV2" {
            for item in p["items"]?.arrayValue ?? []
            where item["type"]?.stringValue == "feed" {
                if let v = item["value"]?.stringValue { uris.append(v) }
            }
        }
        guard !uris.isEmpty else { return }
        var out: [FeedSource] = []
        for uri in uris.prefix(25) {
            if let gen = try? await session.withAuthRetry({ t in try await BskyAPI.feedGenerator(t, uri: uri) }) {
                out.append(FeedSource(kind: .custom, label: gen.displayName ?? "Feed", uri: uri,
                                      acceptsInteractions: gen.acceptsInteractions))
            }
        }
        savedFeeds = out
    }
}
