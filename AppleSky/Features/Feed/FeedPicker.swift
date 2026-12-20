import SwiftUI

extension AppSettings {
    /// What the feed button says: the one feed's name, or "Mix" once several are blended.
    func activeFeedTitle(for channel: FeedChannel = .home) -> String {
        let active = activeFeeds(for: channel)
        return active.count > 1 ? "Mix" : (active.first?.source.label ?? selectedFeed.label)
    }

    /// True when this channel blends more than one feed — only then does a post need to say
    /// which one it came from.
    func isMixingFeeds(for channel: FeedChannel = .home) -> Bool {
        activeFeeds(for: channel).count > 1
    }
}

extension HomePane {
    var feedChannel: FeedChannel? {
        switch self {
        case .feed: .home
        case .immersive: .onePost
        case .boards, .threads: nil
        }
    }

    @MainActor func title(using settings: AppSettings) -> String {
        switch self {
        case .boards: "Pins"
        case .threads: "Forum"
        case .feed: settings.activeFeedTitle(for: .home)
        case .immersive: settings.activeFeedTitle(for: .onePost)
        }
    }
}

/// A single glass background stays attached to the viewport as the pages move.
struct HomePanePicker: View {
    let pane: HomePane
    @Binding var panel: FeedChannel?
    @Binding var forumFilter: ForumFilter
    @Binding var newBoard: Bool
    @Environment(AppSettings.self) private var settings
    @Environment(SessionStore.self) private var session
    @Environment(Router.self) private var router
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let title = pane.title(using: settings)
        ZStack {
            if let channel = pane.feedChannel {
                Button {
                    withAnimation(.snappy(duration: 0.24)) {
                        panel = panel == channel ? nil : channel
                    }
                } label: { label(title, expanded: panel == channel) }
                .accessibilityLabel("Feed: \(title). Change feed")
            } else if !session.isLoggedIn {
                Button { router.showingLogin = true } label: { label(title) }
                    .accessibilityLabel(Text(verbatim: title))
                    .accessibilityHint("Sign in to use this section")
            } else {
                Menu {
                    if pane == .threads {
                        Picker("Sort discussions", selection: Binding(get: { router.forumOrder }, set: { router.forumOrder = $0 })) {
                            ForEach(ForumOrder.allCases, id: \.self) { Label($0.rawValue, systemImage: $0.icon).tag($0) }
                        }
                        Divider()
                        ForumFilterPicker(filter: $forumFilter)
                    } else {
                        Button("New board", systemImage: "plus") { newBoard = true }
                        Divider()
                        ForEach(BoardsStore.shared.boards) { board in
                            Button {
                                router.push(.board(did: board.did, rkey: board.rkey))
                            } label: {
                                Label(board.title, systemImage: board.isPrivate ? "lock" : "rectangle.stack")
                            }
                        }
                    }
                } label: { label(title) }
                .menuOrder(.fixed)
                .accessibilityLabel(Text(verbatim: title))
                .accessibilityValue(pane == .threads ? forumFilter.rawValue : "")
            }
        }
        .buttonStyle(.plain)
        .tint(.primary)
        .glassEffect(.regular.interactive(), in: .capsule)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.15), value: title)
        .environment(\.colorScheme, pane == .immersive ? .dark : scheme)
        .frame(maxWidth: 210)
        .padding(.horizontal, pane == .feed || pane == .boards ? 62 : 106)
        .accessibilityIdentifier("home-pane-picker")
    }

    private func label(_ title: String, expanded: Bool = false) -> some View {
        HStack(spacing: 4) {
            Text(verbatim: title).font(.headline).lineLimit(1).minimumScaleFactor(0.78)
                .contentTransition(.opacity)
            Image(systemName: "chevron.down")
                .font(.caption2.weight(.bold))
                .rotationEffect(.degrees(expanded ? 180 : 0))
                .foregroundStyle(pane == .threads && forumFilter != .all ? Color.accentColor : .primary)
        }
        .padding(.horizontal, 14)
        .frame(height: 40)
        .contentShape(Capsule())
    }
}

/// Which feed in the mix a post came from: the feed's own picture when it has one, otherwise a
/// symbol on a colour that stays the same for that feed.
struct FeedBadge: View {
    let source: FeedSource
    var size: CGFloat = 11

    var body: some View {
        Group {
            if let url = source.avatar.flatMap(URL.init(string:)) {
                CachedImage(url: url, targetWidth: size * 2)
            } else {
                Image(systemName: source.symbol)
                    .font(.system(size: size * 0.5, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(source.tint)
            }
        }
        .frame(width: size, height: size)
        .clipShape(Circle())
        .overlay(Circle().strokeBorder(.white.opacity(0.85), lineWidth: max(0.6, size * 0.055)))
        .shadow(color: .black.opacity(0.3), radius: 1.5, y: 0.5)
        .accessibilityLabel("From \(source.label)")
    }
}

extension FeedSource {
    /// A symbol for feeds without a picture, picked from the feed's name.
    var symbol: String {
        if kind == .timeline { return "person.2.fill" }
        let name = label.lowercased()
        let words = name.split { !$0.isLetter }
        let table: [(key: String, symbol: String)] = [
            ("for you", "sparkles"), ("discover", "sparkles"), ("hot", "flame.fill"),
            ("popular", "flame.fill"), ("trending", "flame.fill"), ("friend", "person.2.fill"),
            ("mutual", "person.2.fill"), ("art", "paintpalette.fill"), ("draw", "paintpalette.fill"),
            ("photo", "camera.fill"), ("news", "newspaper.fill"), ("game", "gamecontroller.fill"),
            ("gaming", "gamecontroller.fill"), ("music", "music.note"), ("book", "book.fill"),
            ("science", "atom"), ("tech", "cpu"), ("cat", "pawprint.fill"), ("dog", "pawprint.fill"),
            ("nature", "leaf.fill"), ("garden", "leaf.fill"), ("film", "film"), ("movie", "film"),
            ("anime", "tv.fill"), ("food", "fork.knife"), ("sport", "sportscourt.fill"),
            ("quiet", "moon.fill"), ("video", "play.rectangle.fill"), ("space", "moon.stars.fill"),
        ]
        // Multi-word keys match anywhere; single words only at the start of a word, so "Art"
        // doesn't claim a feed called "Heart".
        return table.first { entry in
            entry.key.contains(" ") ? name.contains(entry.key) : words.contains { $0.hasPrefix(entry.key) }
        }?.symbol ?? "number"
    }

    /// Stable across launches — `hashValue` is reseeded every run, so it would recolour feeds.
    var tint: Color {
        let palette: [Color] = [.blue, .purple, .pink, .orange, .teal, .indigo, .green, .red, .mint, .cyan]
        let hash = id.unicodeScalars.reduce(0) { ($0 &* 31 &+ Int($1.value)) & 0xFFFFFF }
        return palette[hash % palette.count]
    }
}
