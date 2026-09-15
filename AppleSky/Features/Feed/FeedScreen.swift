import SwiftUI

/// Which cards are on screen. A plain class (not `@Observable`) on purpose — scroll
/// visibility changes constantly and must never invalidate the feed.
@MainActor
final class VisibleCards {
    var uris: Set<String> = []
}

/// The middle pane of `HomePager`: the masonry feed, with its own header on top.
struct FeedScreen: View {
    let store: FeedStore
    let visible: VisibleCards
    /// Swipe left in the pager, or pick it from the feed menu.
    let showOnePost: () -> Void
    let showThreads: () -> Void

    @Environment(SessionStore.self) private var session
    @Environment(AppSettings.self) private var settings
    @Environment(Router.self) private var router

    @State private var savedFeeds: [FeedSource] = []
    @State private var scrollToTop = 0
    @State private var interactions = InteractionStore.shared
    @State private var showingFeeds = false

    private var feedTitle: String {
        let active = settings.activeFeeds
        return active.count > 1 ? "Mix" : (active.first?.source.label ?? settings.selectedFeed.label)
    }

    var body: some View {
        content(store)
        .safeAreaInset(edge: .top, spacing: 0) { header }
        .overlay(alignment: .top) { feedPanelLayer }
        .overlay(alignment: .bottomLeading) {
            QuickSettingsPanel(isOpen: router.showingQuickSettings) {
                withAnimation(.spring(response: 0.4, dampingFraction: 0.8)) {
                    router.showingQuickSettings.toggle()
                }
            }
            // Just above the bottom bar, which the feed's safe area already clears.
            .padding(.bottom, 8)
        }
        .task(id: session.generation) { await loadSavedFeeds() }
        // Tapping Home again scrolls the feed back to the top. Hiding read posts is its own
        // menu item now — a tab tap shouldn't quietly change what the feed contains.
        .onChange(of: router.homeRetapSignal) { scrollToTop += 1 }
        .onChange(of: settings.mediaMode) { Task { await store.refresh() } }
        .onChange(of: settings.nsfw) { Task { await store.refresh() } }
    }

    /// The feed panel hangs under the header while it's open — the button stays put behind
    /// it, and a tap anywhere else closes it.
    @ViewBuilder
    private var feedPanelLayer: some View {
        if showingFeeds {
            ZStack(alignment: .top) {
                Color.black.opacity(0.001)
                    .ignoresSafeArea()
                    .onTapGesture { closeFeeds() }
                FeedMixPanel(feeds: allFeeds,
                             onChange: { Task { await store.refresh() } },
                             showOnePost: showOnePost,
                             showThreads: showThreads,
                             close: closeFeeds)
                    // Clears the header, so the button you opened it with stays visible.
                    .padding(.top, 52)
                    .transition(.scale(scale: 0.94, anchor: .top).combined(with: .opacity))
            }
        }
    }

    private func closeFeeds() {
        withAnimation(.snappy(duration: 0.22)) { showingFeeds = false }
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
            RefreshablePlaceholder(refresh: { await store.refresh() }) {
                ContentUnavailableView("No posts", systemImage: "photo.on.rectangle.angled",
                                       description: Text(settings.hideSeen ? "All caught up — read posts are hidden." : "Try a different feed or filter."))
            }
        } else {
            MasonryGrid(items: items,
                        estimatedHeight: { item, w in
                            PostCardView.estimatedHeight(item: item, width: w, cardView: settings.cardView)
                        },
                        onReachEnd: { Task { await store.loadMore() } },
                        scrollToTopSignal: scrollToTop) { item, width in
                PostCardView(item: item, width: width, visible: visible)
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

    // MARK: Header — feed name in the centre, compose + account on the right
    //
    // This pane owns its header instead of the navigation bar: it has to slide away with
    // the feed when you swipe to the next pane, the way Instagram's does.

    /// You on the left, the feed switcher in the middle, compose on the right — three
    /// separate pieces in a row. Every hit area lives *inside* its button's label, so a tap
    /// anywhere on a pill hits the pill and never the card behind it.
    private var header: some View {
        PaneHeader {
            HStack(spacing: 8) {
                AccountToolbarButton()
                    .buttonStyle(.plain)
                    .frame(width: 40, height: 40)
                    .contentShape(Circle())
                    .glassEffect(.regular.interactive(), in: .circle)

                Spacer(minLength: 0)

                feedButton

                Spacer(minLength: 0)

                Button {
                    guard session.isLoggedIn else { router.showingLogin = true; return }
                    router.compose()
                } label: {
                    Image(systemName: "square.and.pencil")
                        .font(.title3)
                        .frame(width: 40, height: 40)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .glassEffect(.regular.interactive(), in: .circle)
                .accessibilityLabel("New post")
            }
        }
    }

    /// Opens the feed panel. It's a plain button, not a menu: the panel hangs below it and
    /// the button stays where it is.
    private var feedButton: some View {
        Button {
            withAnimation(.snappy(duration: 0.24)) { showingFeeds.toggle() }
        } label: {
            HStack(spacing: 4) {
                Text(feedTitle)
                    .font(.headline)
                    .lineLimit(1)
                Image(systemName: "chevron.down")
                    .font(.caption2.weight(.bold))
                    .rotationEffect(.degrees(showingFeeds ? 180 : 0))
            }
            .padding(.horizontal, 16)
            .frame(height: 40)
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .tint(.primary)
        .glassEffect(.regular.interactive(), in: .capsule)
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
