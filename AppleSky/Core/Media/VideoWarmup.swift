import AVFoundation
import Foundation

/// Ask AVFoundation to fill the playback pipeline while the player stays
/// paused and silent. A reservation can be claimed before readiness arrives.
@MainActor
final class VideoPreroll {
    private weak var player: AVPlayer?
    private var observation: NSKeyValueObservation?
    private var started = false

    func prepare(_ next: AVPlayer) {
        guard player !== next else { return }
        cancel()
        guard let item = next.currentItem else { return }
        player = next
        observation = next.observe(\.status, options: [.initial, .new]) { [weak self, weak item] _, _ in
            Task { @MainActor [weak self, weak item] in
                guard let self, !started, let player, let item, player.currentItem === item,
                      player.status == .readyToPlay, player.rate == 0, player.isMuted else { return }
                observation = nil
                started = true
                player.preroll(atRate: 1) { _ in }
            }
        }
    }

    func cancel() {
        observation = nil
        if started { player?.cancelPendingPrerolls() }
        started = false
        player = nil
    }
}

/// Prepare a small number of player items without playing offscreen video.
/// The visible cell takes ownership of starting and stopping playback.
@MainActor
final class VideoWarmup {
    static let shared = VideoWarmup()

    private struct Entry {
        let player: AVPlayer
        let warmedAt: Date
        var preview: Bool
        var position: Double?
        var parked: Bool { position != nil }
    }

    private var entries: [URL: Entry] = [:]
    private let maxEntries = 2

    private let reelPreroll = VideoPreroll()
    private var nextReel: URL? {
        willSet { if newValue != nextReel { reelPreroll.cancel() } }
    }
    private var reelScope: UUID?
    var reelDestination: URL?

    func setReelScope(_ scope: UUID?) {
        guard scope != reelScope else { return }
        prepareNextReel(nil)
        discardParkedReels()
        reelDestination = nil
        reelScope = scope
    }

    /// The foreground player has already left this pool. Drop speculative
    /// streams and paused decoders without disturbing its playhead or audio.
    func releaseInactivePlayers() {
        nextReel = nil
        reelDestination = nil
        tappedAsset = nil
        for entry in entries.values { entry.player.replaceCurrentItem(with: nil) }
        entries.removeAll()
    }

    private func discardParkedReels() {
        for (url, entry) in entries where entry.parked {
            entries[url] = nil
            if nextReel == url { nextReel = nil }
            entry.player.replaceCurrentItem(with: nil)
        }
    }

    /// Reuse an already buffered stream for a quick reversal. Unlike a preload
    /// this never creates a player or requests a second speculative stream.
    /// The caller has already stopped playback and removed its observers.
    func parkReel(_ player: AVPlayer, url: URL, scope: UUID, position: Double) {
        guard reelScope == scope, entries[url] == nil, player.status != .failed,
              let item = player.currentItem, item.status != .failed,
              powerAllowsPreloading() else {
            player.replaceCurrentItem(with: nil)
            return
        }
        player.isMuted = true
        // During a reversal the outgoing page may disappear before the
        // destination takes its parked player. Retire the old lookahead first.
        if entries.count == maxEntries, let reelDestination, entries[reelDestination]?.parked == true,
           nextReel != reelDestination { prepareNextReel(nil) }
        entries[url] = Entry(player: player, warmedAt: Date(), preview: false, position: position)
        evict()
        scheduleExpiry(player, for: url)
    }

    private var tappedAsset: AVURLAsset?

    /// Keep the already-loading asset through the navigation transition.
    /// Creating another player before the tap returns stalls the push.
    func preparePost(_ url: URL, manager: VideoPlaybackManager = .shared) {
        tappedAsset = nil
        if entries[url] != nil { warm(url); return }
        guard let asset = manager.previewAsset(for: url) else { return }
        tappedAsset = asset
        Task { [weak self, weak asset, expiry] in
            try? await Task.sleep(for: expiry)
            if self?.tappedAsset === asset { self?.tappedAsset = nil }
        }
    }

    private let expiry: Duration
    private let canPreload: () -> Bool

    private let powerAllowsPreloading: () -> Bool

    init(expiry: Duration = .seconds(8), canPreload: @escaping () -> Bool = { NetworkMonitor.shared.canPreloadVideo },
         powerAllowsPreloading: @escaping () -> Bool = { NetworkMonitor.shared.powerAllowsPreloading }) {
        self.powerAllowsPreloading = powerAllowsPreloading
        self.expiry = expiry
        self.canPreload = canPreload
    }

    /// Only the immediately following page can reserve a speculative stream.
    /// A post opened deliberately can still use the other slot.
    func prepareNextReel(_ url: URL?) {
        guard nextReel != url else { return }
        let previous = nextReel
        nextReel = nil
        if let previous, let old = entries[previous] {
            if old.parked && url != nil {
                // Direction changed. Keep the recently viewed player for a reversal.
                scheduleExpiry(old.player, for: previous)
            } else {
                entries[previous] = nil
                old.player.replaceCurrentItem(with: nil)
            }
        }
        guard let url, canPreload() else { return }
        // Promote an existing preview too, so scrolling another grid cannot
        // evict the stream immediately ahead of the viewer.
        warm(url)
        guard let entry = entries[url] else { return }
        nextReel = url
        if !entry.parked {
            entry.player.currentItem?.preferredForwardBufferDuration = 2
            reelPreroll.prepare(entry.player)
        }
    }

    /// A just-mounted card can still be waiting for its first visibility
    /// callback. Keep its preview until both slots are full.
    func preparePreview(_ url: URL, resolution: CGSize) {
        guard canPreload(), entries[url] == nil, tappedAsset?.url != url,
              VideoPlaybackManager.shared.previewAsset(for: url, includingParked: true) == nil else { return }
        if entries.count >= maxEntries,
           let old = entries.filter({ $0.value.preview }).min(by: { $0.value.warmedAt < $1.value.warmedAt }) {
            entries.removeValue(forKey: old.key)
            old.value.player.replaceCurrentItem(with: nil)
        }
        guard entries.count < maxEntries else { return }
        warm(url, preview: resolution)
    }

    func hasPlayer(for url: URL, asPreview: Bool = false) -> Bool {
        entries[url].map { !asPreview || (nextReel != url && !$0.parked) } ?? false
    }

    func warm(_ url: URL, preview: CGSize? = nil) {
        if entries[url] != nil {
            // A tap pins this reservation until the post claims it.
            if preview == nil { entries[url]?.preview = false }
            return
        }
        guard powerAllowsPreloading() else { return }
        // preparePreview already checked for a matching active asset this turn.
        let item = preview == nil ? VideoPlaybackManager.shared.makeItem(for: url) : AVPlayerItem(url: url)
        if let preview {
            item.preferredMaximumResolution = preview
            item.preferredForwardBufferDuration = 3
        }
        let player = AVPlayer(playerItem: item)
        player.isMuted = true
        entries[url] = Entry(player: player, warmedAt: Date(), preview: preview != nil)
        evict()
        scheduleExpiry(player, for: url)
    }

    private func scheduleExpiry(_ player: AVPlayer, for url: URL) {
        // A navigation can be cancelled or the post can open behind a blur.
        // Do not pin a paused stream for the rest of the session.
        let stamp = entries[url]?.warmedAt
        Task { [weak self, weak player, expiry] in
            try? await Task.sleep(for: expiry)
            guard let self, let player, entries[url]?.player === player,
                  entries[url]?.warmedAt == stamp else { return }
            // The active pager releases its one reservation when the
            // target changes, it goes off screen, or the scene deactivates.
            guard nextReel != url else { return }
            entries.removeValue(forKey: url)
            player.replaceCurrentItem(with: nil)
        }
    }

    /// The player already has the exact playhead. Passing its last clock tick
    /// back prevents a redundant seek to a rounded history checkpoint.
    func takeParkedReel(for url: URL) -> (player: AVPlayer, position: Double)? {
        // Every foreground Reel attempts this claim, even on a cold miss.
        // Never pin this URL through a later programmatic advance.
        if reelDestination == url { reelDestination = nil }
        guard let entry = entries[url], let position = entry.position else { return nil }
        entries[url] = nil
        if nextReel == url { nextReel = nil }
        guard entry.player.status != .failed, let item = entry.player.currentItem, item.status != .failed else { return nil }
        return (entry.player, position)
    }

    /// Hands over a warmed player, if this URL was warmed and nobody took it yet.
    func takePlayer(for url: URL, asPreview: Bool = false) -> AVPlayer? {
        // A feed preview or detail view must not inherit a Reel's playhead.
        if entries[url]?.parked == true { return nil }
        if nextReel == url {
            guard !asPreview else { return nil }
            nextReel = nil
        }
        if let asset = tappedAsset, asset.url == url, !asPreview {
            tappedAsset = nil
            return AVPlayer(playerItem: AVPlayerItem(asset: asset))
        }
        guard let player = entries.removeValue(forKey: url)?.player,
              player.status != .failed, let item = player.currentItem, item.status != .failed else { return nil }
        // Opening a post directly must not inherit preview quality limits.
        if !asPreview, item.preferredForwardBufferDuration != 0 {
            item.preferredMaximumResolution = .zero
            item.preferredForwardBufferDuration = 0
        }
        return player
    }

    /// Prefer evicting a preview over the next Reel or an explicit tap.
    private func evict() {
        guard entries.count > maxEntries else { return }
        // One insert can put us one over capacity. Keep the reserved URL
        // and the incoming page safe even with Wi-Fi lookahead disabled.
        if let (url, entry) = entries.lazy.filter({ $0.key != self.nextReel && $0.key != self.reelDestination }).min(by: {
            if $0.value.preview != $1.value.preview { return $0.value.preview }
            return $0.value.warmedAt < $1.value.warmedAt
        }) {
            entries.removeValue(forKey: url)
            // Don't leave an orphaned decoder spinning after we drop the handle.
            entry.player.pause()
            entry.player.replaceCurrentItem(with: nil)
        }
    }
}
