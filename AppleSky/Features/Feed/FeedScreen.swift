import SwiftUI

/// Which cards are on screen. A plain class (not `@Observable`) on purpose — scroll
/// visibility changes constantly and must never invalidate the feed.
@MainActor
final class VisibleCards {
    var uris: Set<String> = []
}

/// The main pane of `HomePager`: the masonry feed, with its own header on top.
struct FeedScreen: View {
    let store: FeedStore
    let visible: VisibleCards
    @Binding var showingFeeds: Bool
    var openPane: ((HomePane) -> Void)? = nil

    @Environment(\.messageUnreadCount) private var unreadMessages
    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(SessionStore.self) private var session
    @Environment(AppSettings.self) private var settings
    @Environment(Router.self) private var router

    @State private var scrollToTop = 0
    /// False for the jump that hiding read posts makes.
    @State private var scrollToTopAnimated = true

    private let controlHeight: CGFloat = 40

    var body: some View {
        GeometryReader { geometry in
            // Measure above the full-bleed grid so the first row clears the status bar and buttons.
            let mode = settings.cardView
            let width = geometry.size.width
            let columns = mode.forcedColumns ?? AppSettings.columns(forWidth: width)
            let column = MasonryColumns<FeedViewPost, PostCardView>.columnWidth(containerWidth: width, columns: columns)
            let mediaWidth = PostCardView.mediaWidth(column: column, mode: mode)
            content(topSpacing: geometry.safeAreaInsets.top + controlHeight + 8)
                .onChange(of: mediaWidth, initial: true) { _, value in
                    if value > 0 { store.previewWidth = value }
                }
        }
        .overlay(alignment: .top) { header.homeSideControls() }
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
                    Task { await store.loadMore(retry: true) }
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
        .task(id: session.active?.did) {
            await store.loadSavedFeeds()
        }
        // Tapping Home again scrolls the feed back to the top. Hiding read posts is the eye
        // button's job — a tab tap shouldn't quietly change what the feed contains.
        .onChange(of: router.homeRetapSignal) {
            scrollToTopAnimated = true
            scrollToTop += 1
        }
        .onChange(of: settings.mediaMode.postFilter) { Task { await store.refresh() } }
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
                         onFeedAdded: { Task { await store.loadSavedFeeds() } },
                         openPane: openPane)
                // Clears the header, so the button you opened it with stays visible.
                .padding(.top, 52)
                .transition(.scale(scale: 0.94, anchor: .top).combined(with: .opacity))
        }
    }

    private func closeFeeds() {
        withAnimation(.snappy(duration: 0.22)) { showingFeeds = false }
    }

    @ViewBuilder
    private func content(topSpacing: CGFloat) -> some View {
        @Bindable var router = router
        let grouped = DiscoveryLibrary.shared.prefs.collapseCopies == true ? store.groupedHome : nil
        let items = grouped?.rows ?? store.shownItems
        let mixing = settings.isMixingFeeds() || !DiscoveryLibrary.shared.prefs.interests.isEmpty
        // Keep the pull gesture's scroll view mounted when the last visible
        // posts are filtered out locally, or SwiftUI cancels the network task.
        if store.isLoading && items.isEmpty && store.items.isEmpty && !store.refreshingPlaceholder {
            ProgressView("Loading feed…")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if let error = store.error, items.isEmpty {
            ErrorRetryView(message: error) { await store.refresh() }
        } else if items.isEmpty && (!store.isLoading || store.refreshingPlaceholder) {
            RefreshablePlaceholder(refresh: { await store.pullToRefresh(visible: [], fromPlaceholder: true) }) {
                ContentUnavailableView("No posts", systemImage: "photo.on.rectangle.angled",
                                       description: Text(settings.hideSeen ? "All caught up — read posts are hidden." : "Try a different feed or filter."))
            }
            .padding(.top, controlHeight + 8)
        } else {
            MasonryGrid(items: items,
                        onReachEnd: { Task { await store.loadMore() } },
                        threadRoots: grouped?.positions.roots ?? store.positions.roots,
                        appendScope: grouped?.scope ?? store.packingScope, trustedPrefix: true,
                        backdrop: .homeBackdrop,
                        viewSettings: $router.showingQuickSettings,
                        topSpacing: topSpacing,
                        scrollToTopSignal: scrollToTop,
                        scrollToTopAnimated: scrollToTopAnimated,
                        initialItem: { () -> String? in
                            defer { router.pendingFeedItem = nil }
                            return router.pendingFeedItem
                        },
                        layoutAnchor: {
                            let positions = grouped?.positions ?? store.positions
                            return positions.firstVisible(in: visible.uris) ?? router.feedItem.flatMap { positions.byID[$0] }
                        }) { item, width in
                VStack(spacing: 0) {
                    PostCardView(item: item, width: width, visible: visible,
                                 feedSource: mixing ? store.source(of: item) : nil,
                                 tracksRead: true)
                    if let others = grouped?.groups[item.id] { MoreCaptions(posts: others) }
                }
                    // With the feed panel open a tap on a card only closes the panel; the feed
                    // still scrolls underneath.
                    .allowsHitTesting(!showingFeeds)
            }
            // Only posts extend under the status bar. The buttons stay in the safe area.
            .ignoresSafeArea(.container, edges: .top)
            .scrollEdgeEffectHidden(true, for: .top)
            .refreshable { await store.pullToRefresh(visible: visible.uris) }
            // Scrolling puts away anything hanging over the feed.
            .onScrollPhaseChange { _, phase in
                if phase == .idle, let item = store.firstVisible(in: visible.uris) {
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

    // HomePager owns the center picker. Only the side controls travel with the feed.
    private var header: some View {
        PaneHeader {
            HStack(spacing: 8) {
                Button {
                    router.push(.settings)
                } label: {
                    Image(systemName: "gearshape")
                        .font(.title3)
                        .frame(width: controlHeight, height: controlHeight)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .glassEffect(.regular.interactive(), in: .circle)
                .accessibilityLabel("Settings")

                Spacer(minLength: 0)

                messagesButton
            }
        }
    }

    private var messagesButton: some View {
        let unread = unreadMessages
        return Button {
            if sizeClass == .regular {
                router.sidebar = .messages
            } else {
                router.push(.messages)
            }
        } label: {
            Image("SharePlane")
                .renderingMode(.template)
                .resizable()
                .scaledToFit()
                .frame(width: 22, height: 22)
                .frame(width: controlHeight, height: controlHeight)
                .contentShape(Circle())
                .overlay(alignment: .topTrailing) {
                    if unread > 0 {
                        Text(unread > 99 ? "99+" : "\(unread)")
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
        .accessibilityLabel("Messages")
        .accessibilityValue(unread > 0 ? "\(unread) unread" : "")
    }
}
