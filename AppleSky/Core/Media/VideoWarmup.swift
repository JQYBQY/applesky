import AVFoundation
import Foundation

/// Warms video players a beat before they reach the screen.
///
/// Lazy feed cells only exist shortly before they're visible, and an AVPlayer created at
/// that moment still has to fetch the HLS playlist and its first segments — the gap you'd
/// otherwise see as a black flash. When a video cell is instantiated it asks this pool to
/// warm its URL: the player is created and briefly played muted to pull the head of the
/// stream, then parked. The cell later *adopts* that same player, so the stream is already
/// moving when it scrolls into view.
@MainActor
final class VideoWarmup {
    static let shared = VideoWarmup()

    private struct Entry {
        let player: AVPlayer
        let warmedAt: Date
    }

    private var entries: [URL: Entry] = [:]
    /// Players pulling their stream head right now.
    private var warming = 0
    private let maxWarming = 6
    private let maxEntries = 12

    func warm(_ url: URL) {
        guard entries[url] == nil, warming < maxWarming else { return }
        let player = AVPlayer(url: url)
        player.isMuted = true
        entries[url] = Entry(player: player, warmedAt: Date())
        evict()
        warming += 1
        player.play()
        Task { [weak self, player, url] in
            // Long enough to fetch the playlist and first segments; short enough that a
            // burst of warms never stacks decode work.
            try? await Task.sleep(for: .milliseconds(550))
            guard let self else { return }
            // If the cell took the player while we slept, it's already live on screen and
            // the playback manager owns play/pause now — don't yank it back.
            if self.entries[url]?.player === player { player.pause() }
            self.warming = max(0, self.warming - 1)
        }
    }

    /// Hands over a warmed player, if this URL was warmed and nobody took it yet.
    func takePlayer(for url: URL) -> AVPlayer? {
        entries.removeValue(forKey: url)?.player
    }

    /// Oldest warms fall off the back so the pool stays tiny.
    private func evict() {
        guard entries.count > maxEntries else { return }
        let excess = entries.count - maxEntries
        for (url, entry) in entries.sorted(by: { $0.value.warmedAt < $1.value.warmedAt }).prefix(excess) {
            entries.removeValue(forKey: url)
            // Don't leave an orphaned decoder spinning after we drop the handle.
            entry.player.pause()
            entry.player.replaceCurrentItem(with: nil)
        }
    }
}
