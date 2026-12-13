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

    @Environment(SessionStore.self) private var session
    @Environment(AppSettings.self) private var settings
    @Environment(Router.self) private var router

    @State private var scrollToTop = 0
    /// False for the jump that hiding read posts makes.
    @State private var scrollToTopAnimated = true
    @State private var showingFeeds = false
    @State private var unreadMessages = 0

    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        content
        .safeAreaInset(edge: .top, spacing: 0) { header }
        .overlay(alignment: .top) { feedPanelLayer }
        // No full-screen scrim: the feed stays scrollable underneath, and a scroll closes
        // the panel (same idea as the feed switcher).
        .overlay(alignment: .bottomTrailing) {
            QuickSettingsPanel(isOpen: router.showingQuickSettings,
                               toggle: {
                                   withAnimation(.snappy(duration: 0.18)) {
                                       router.showingQuickSettings.toggle()
                                   }
                               },
                               readPosts: ReadPostsControl(hiding: settings.hideSeen) { hide in
                                   if hide {
                                       // Straight to the top first: posts that flew past on the way
                                       // would be marked read without being seen.
                                       scrollToTopAnimated = false
                                       scrollToTop += 1
                                       store.hideRead()
                                   } else {
                                       store.showRead()
                                   }
                               })
            // Just above the bottom bar, which the feed's safe area already clears.
            .padding(.bottom, 8)
        }
        // A page that failed mid-scroll deserves better than silence: the feed is still
        // there, so say what happened and offer to try again.
        .overlay(alignment: .bottom) {
            if let error = store.error, !store.shownItems.isEmpty {
                Button {
                    Task { await store.loadMore() }
                } label: {
                    Label(error, systemImage: "arrow.clockwise")
                        .font(.footnote)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 7)
                        .background(.regularMaterial, in: Capsule())
                }
                .buttonStyle(.plain)
                .padding(.bottom, 64)
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .task(id: session.generation) {
            await store.loadSavedFeeds()
        }
        .task(id: session.generation) { await loadUnreadMessages() }
        // Coming back from anywhere — messages included — is when the badge is worth rechecking.
        .onChange(of: router.homePath.isEmpty) { _, atRoot in
            if atRoot { Task { await loadUnreadMessages() } }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { Task { await loadUnreadMessages() } }
        }
        // Tapping Home again scrolls the feed back to the top. Hiding read posts is the eye
        // button's job — a tab tap shouldn't quietly change what the feed contains.
        .onChange(of: router.homeRetapSignal) {
            scrollToTopAnimated = true
            scrollToTop += 1
        }
        .onChange(of: settings.mediaMode) { Task { await store.refresh() } }
        .onChange(of: settings.nsfw) { Task { await store.refresh() } }
    }

    /// The feed panel hangs under the header while it's open, with the button staying put behind
    /// it. Nothing covers the feed: you can still scroll it, and scrolling closes the panel.
    @ViewBuilder
    private var feedPanelLayer: some View {
        if showingFeeds {
            FeedMixPanel(feeds: store.allFeeds,
                         onChange: { Task { await store.refresh() } },
                         close: closeFeeds,
                         onFeedAdded: { Task { await store.loadSavedFeeds() } })
                // Clears the header, so the button you opened it with stays visible.
                .padding(.top, 52)
                .transition(.scale(scale: 0.94, anchor: .top).combined(with: .opacity))
        }
    }

    private func closeFeeds() {
        withAnimation(.snappy(duration: 0.22)) { showingFeeds = false }
    }

    @ViewBuilder
    private var content: some View {
        let items = store.shownItems
        let mixing = settings.isMixingFeeds()
        if store.isLoading && items.isEmpty {
            ProgressView("Loading feed…")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if let error = store.error, items.isEmpty {
            ErrorRetryView(message: error) { await store.refresh() }
        } else if items.isEmpty {
            RefreshablePlaceholder(refresh: { await store.refresh(hidingRead: true, keepingLoaded: true) }) {
                ContentUnavailableView("No posts", systemImage: "photo.on.rectangle.angled",
                                       description: Text(settings.hideSeen ? "All caught up — read posts are hidden." : "Try a different feed or filter."))
            }
        } else {
            MasonryGrid(items: items,
                        estimatedHeight: { item, w in
                            PostCardView.estimatedHeight(item: item, width: w, cardView: settings.cardView)
                        },
                        onReachEnd: { Task { await store.loadMore() } },
                        scrollToTopSignal: scrollToTop,
                        scrollToTopAnimated: scrollToTopAnimated,
                        initialItem: { () -> String? in
                            defer { router.pendingFeedItem = nil }
                            return router.pendingFeedItem
                        }) { item, width in
                PostCardView(item: item, width: width, visible: visible,
                             feedSource: mixing ? store.source(of: item) : nil,
                             tracksRead: true)
                    // With the feed panel open a tap on a card only closes the panel; the feed
                    // still scrolls underneath.
                    .allowsHitTesting(!showingFeeds)
            }
            .refreshable { await store.refresh(hidingRead: true, keepingLoaded: true) }
            // Scrolling puts away anything hanging over the feed.
            .onScrollPhaseChange { _, phase in
                if phase == .idle, let item = items.first(where: { visible.uris.contains($0.post.uri) }) {
                    router.feedItem = item.id
                }
                guard phase == .interacting else { return }
                if showingFeeds { closeFeeds() }
                if router.showingQuickSettings {
                    withAnimation(.snappy(duration: 0.18)) {
                        router.showingQuickSettings = false
                    }
                }
            }
            .simultaneousGesture(TapGesture().onEnded { closeFeeds() },
                                 including: showingFeeds ? .all : .subviews)
        }
    }

    // MARK: Header — feed name in the centre, compose + account on the right
    //
    // This pane owns its header instead of the navigation bar: it has to slide away with
    // the feed when you swipe to the next pane, the way Instagram's does.

    /// Settings on the left, the feed switcher in the middle, messages on the right — three
    /// separate pieces in a row. Every hit area lives *inside* its button's label, so a tap
    /// anywhere on a pill hits the pill and never the card behind it. Writing a post is the
    /// bottom bar's middle button, so it doesn't need a second home up here.
    private var header: some View {
        PaneHeader {
            HStack(spacing: 8) {
                Button {
                    router.push(.settings)
                } label: {
                    Image(systemName: "gearshape")
                        .font(.title3)
                        .frame(width: 40, height: 40)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .glassEffect(.regular.interactive(), in: .circle)
                .accessibilityLabel("Settings")

                Spacer(minLength: 0)

                FeedPickerButton(isOpen: $showingFeeds)

                Spacer(minLength: 0)

                messagesButton
            }
        }
    }

    /// Straight into DMs, with whatever is waiting counted on the button.
    private var messagesButton: some View {
        Button {
            guard session.isLoggedIn else { router.showingLogin = true; return }
            router.push(.messages)
        } label: {
            Image(systemName: "paperplane")
                .font(.title3)
                .frame(width: 40, height: 40)
                .contentShape(Circle())
                .overlay(alignment: .topTrailing) {
                    if unreadMessages > 0 {
                        Text(unreadMessages > 9 ? "9+" : "\(unreadMessages)")
                            .font(.system(size: 10, weight: .bold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 4)
                            .frame(minWidth: 16, minHeight: 16)
                            .background(Color.red, in: Capsule())
                            .offset(x: 5, y: -1)
                    }
                }
        }
        .buttonStyle(.plain)
        .glassEffect(.regular.interactive(), in: .circle)
        .accessibilityLabel(unreadMessages > 0 ? "Messages, \(unreadMessages) unread" : "Messages")
    }

    /// Unread conversations, requests included — refreshed when the account changes, when the
    /// messages sheet closes, and when the app comes back to the foreground.
    private func loadUnreadMessages() async {
        guard session.isLoggedIn else { unreadMessages = 0; return }
        let response = try? await session.withChatRetry { t in
            try await BskyAPI.listConvos(t, readState: "unread")
        }
        unreadMessages = response?.convos.reduce(0) { $0 + ($1.unreadCount ?? 0) } ?? 0
    }
}
