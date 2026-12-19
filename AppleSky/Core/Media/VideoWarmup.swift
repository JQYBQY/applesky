import AVFoundation
import Foundation

/// Prepare a small number of player items without playing offscreen video.
/// The visible cell takes ownership of starting and stopping playback.
@MainActor
final class VideoWarmup {
    static let shared = VideoWarmup()

    private struct Entry {
        let player: AVPlayer
        let warmedAt: Date
        var preview: Bool
    }

    private var entries: [URL: Entry] = [:]
    private let maxEntries = 2

    private var nextReel: URL?

    /// Only the immediately following page can reserve a speculative stream.
    /// A post opened deliberately can still use the other slot.
    func prepareNextReel(_ url: URL?) {
        guard nextReel != url else { return }
        if let previous = nextReel, let old = entries.removeValue(forKey: previous) {
            old.player.replaceCurrentItem(with: nil)
        }
        nextReel = nil
        guard let url, entries[url] == nil, NetworkMonitor.shared.canPreloadVideo else { return }
        warm(url)
        if entries[url] != nil { nextReel = url }
    }

    /// Reserve at most one slot for scrolling previews. Never evict a
    /// deliberate navigation or a Reel to make room for a speculative card.
    func preparePreview(_ url: URL, resolution: CGSize) {
        guard NetworkMonitor.shared.canPreloadVideo, entries[url] == nil else { return }
        if let old = entries.first(where: { $0.value.preview }) {
            entries.removeValue(forKey: old.key)
            old.value.player.replaceCurrentItem(with: nil)
        }
        guard entries.count < maxEntries else { return }
        warm(url, preview: resolution)
    }

    func hasPlayer(for url: URL) -> Bool { entries[url] != nil }

    func warm(_ url: URL, preview: CGSize? = nil) {
        if entries[url] != nil {
            // A tap pins this reservation until the post claims it.
            if preview == nil { entries[url]?.preview = false }
            return
        }
        guard !ProcessInfo.processInfo.isLowPowerModeEnabled,
              ProcessInfo.processInfo.thermalState.rawValue < ProcessInfo.ThermalState.serious.rawValue else { return }
        let item = VideoPlaybackManager.shared.makeItem(for: url)
        if let preview {
            item.preferredMaximumResolution = preview
            item.preferredForwardBufferDuration = 3
        }
        let player = AVPlayer(playerItem: item)
        player.isMuted = true
        entries[url] = Entry(player: player, warmedAt: Date(), preview: preview != nil)
        evict()
        // A navigation can be cancelled or the post can open behind a blur.
        // Do not pin a paused stream for the rest of the session.
        Task { [weak self, weak player] in
            try? await Task.sleep(for: .seconds(8))
            guard let self, let player, entries[url]?.player === player else { return }
            if nextReel == url { nextReel = nil }
            entries.removeValue(forKey: url)
            player.replaceCurrentItem(with: nil)
        }
    }

    /// Hands over a warmed player, if this URL was warmed and nobody took it yet.
    func takePlayer(for url: URL, asPreview: Bool = false) -> AVPlayer? {
        if nextReel == url { nextReel = nil }
        guard let player = entries.removeValue(forKey: url)?.player,
              player.status != .failed, let item = player.currentItem, item.status != .failed else { return nil }
        // Opening a post directly must not inherit preview quality limits.
        if !asPreview, item.preferredForwardBufferDuration != 0 {
            item.preferredMaximumResolution = .zero
            item.preferredForwardBufferDuration = 0
        }
        return player
    }

    /// Oldest warms fall off the back so the pool stays tiny.
    private func evict() {
        guard entries.count > maxEntries else { return }
        let excess = entries.count - maxEntries
        for (url, entry) in entries.sorted(by: { $0.value.warmedAt < $1.value.warmedAt }).prefix(excess) {
            if nextReel == url { nextReel = nil }
            entries.removeValue(forKey: url)
            // Don't leave an orphaned decoder spinning after we drop the handle.
            entry.player.pause()
            entry.player.replaceCurrentItem(with: nil)
        }
    }
}
