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

/// The feed switcher's button: the feed's name and a chevron in a glass capsule. The grid and
/// one-post mode both carry it, so the feed can be changed from either.
struct FeedPickerButton: View {
    @Binding var isOpen: Bool
    var channel: FeedChannel = .home

    @Environment(AppSettings.self) private var settings

    var body: some View {
        Button {
            withAnimation(.snappy(duration: 0.24)) { isOpen.toggle() }
        } label: {
            HStack(spacing: 4) {
                Text(settings.activeFeedTitle(for: channel))
                    .font(.headline)
                    .lineLimit(1)
                Image(systemName: "chevron.down")
                    .font(.caption2.weight(.bold))
                    .rotationEffect(.degrees(isOpen ? 180 : 0))
            }
            .padding(.horizontal, 16)
            .frame(height: 40)
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .tint(.primary)
        .glassEffect(.regular.interactive(), in: .capsule)
        .accessibilityLabel("Feed: \(settings.activeFeedTitle(for: channel)). Change feed")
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
