import UIKit
import UIKit.UIGestureRecognizerSubclass
import SwiftUI
import AVKit
import CoreImage

/// A UIView whose backing layer *is* an `AVPlayerLayer` — the surface the video draws on.
final class PlayerLayerView: UIView {
    override class var layerClass: AnyClass { AVPlayerLayer.self }
    var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }
}

struct PlayerSurface: UIViewRepresentable {
    let player: AVPlayer?
    var gravity: AVLayerVideoGravity = .resizeAspect
    var clearLetterbox = false
    /// Register the layer for first-frame readiness and inline zoom.
    var onView: (PlayerLayerView) -> Void = { _ in }

    func makeUIView(context: Context) -> PlayerLayerView {
        let view = PlayerLayerView()
        view.backgroundColor = clearLetterbox ? .clear : .black
        view.playerLayer.player = player
        view.playerLayer.videoGravity = gravity
        onView(view)
        return view
    }

    func updateUIView(_ view: PlayerLayerView, context: Context) {
        if view.playerLayer.player !== player { view.playerLayer.player = player }
        if view.playerLayer.videoGravity != gravity { view.playerLayer.videoGravity = gravity }
    }
}

/// Owns the AVPlayer and everything the controls read. A reference type on purpose: the
/// periodic time observer is a long-lived closure, and writing playback state back into a
/// view struct's `@State` from there does not reliably drive the UI.
@MainActor
@Observable
final class VideoPlayback {
    // Offscreen Flow pages display the bar without allocating a player or starting a stream.
    @ObservationIgnored private var backingPlayer: AVPlayer?
    @ObservationIgnored private var parkedPosition: Double?
    var hasAllocatedPlayer: Bool { backingPlayer != nil }
    var player: AVPlayer { player(for: nil) }

    // SwiftUI may create the layer before load() runs. Both entry points must
    // take the same prepared player when opening a post from a card.
    func player(for url: URL?, reel: Bool = false) -> AVPlayer {
        if let backingPlayer { return backingPlayer }
        if reel, let url, let parked = VideoWarmup.shared.takeParkedReel(for: url) {
            parkedPosition = parked.position
            backingPlayer = parked.player
            return parked.player
        }
        let created = url.flatMap { VideoWarmup.shared.takePlayer(for: $0) } ?? AVPlayer()
        backingPlayer = created
        return created
    }

    @ObservationIgnored private weak var configuredItem: AVPlayerItem?
    @ObservationIgnored private var durationObserver: NSKeyValueObservation?
    @ObservationIgnored private var captionsTask: Task<Void, Never>?

    private(set) var current: Double = 0 { didSet { updateClock() } }
    private(set) var duration: Double = 0 { didSet { updateClock() } }
    // The scrubber still receives every tick. Only whole seconds change
    // the control row and the accessibility strings.
    private(set) var elapsedSecond = 0
    private(set) var remainingSeconds = 0

    private func updateClock() {
        let elapsed = Int(current.rounded())
        let left = Int(remaining.rounded())
        if elapsed != elapsedSecond { elapsedSecond = elapsed }
        if left != remainingSeconds { remainingSeconds = left }
    }
    /// Intent, *not* `timeControlStatus`. The button must not flip to "play" every time the
    /// player dips into `.waitingToPlayAtSpecifiedRate` mid-stream.
    private(set) var playing = false
    private(set) var pausedByUser = false
    private(set) var muted: Bool
    private let preference: VideoMute
    private let activateAudio: () throws -> Void
    private let deactivateAudio: () -> Void
    @ObservationIgnored private var volumeObserver: NSKeyValueObservation?
    @ObservationIgnored private var interruptionObserver: NSObjectProtocol?
    @ObservationIgnored private var resumeAfterInterruption = false

    init(preference: VideoMute = .shared, activateAudio: @escaping () throws -> Void = {
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(.playback, mode: .moviePlayback)
            try session.setActive(true)
        } catch {
            VideoPlaybackManager.mixWithOtherAudio()
            throw error
        }
    }, deactivateAudio: @escaping () -> Void = {
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        VideoPlaybackManager.mixWithOtherAudio()
    }) {
        self.deactivateAudio = deactivateAudio
        self.preference = preference
        self.muted = preference.muted
        self.activateAudio = activateAudio
    }

    private(set) var speed: Float = 1
    /// True from the moment a finger lands on the scrub bar until it lifts.
    private(set) var scrubbing = false

    /// What tapping the speed label walks through, in order.
    static let speeds: [Float] = [1, 1.25, 1.5, 2]

    /// True from the moment a finger lands on a hold-to-speed zone until it lifts. The
    /// full-screen drag-to-close stands down while this is set, so the downward drag that
    /// locks the speed in never turns into a dismissal.
    var boosting = false
    /// The hold has crossed the lock threshold.
    var boostLocked = false
    var endBehavior: VideoEndBehavior = .replay
    private(set) var completions = 0
    var zoomed = false

    private var timeObserver: Any?
    private var endObserver: NSObjectProtocol?
    /// Decoded frames for the active reel only.
    @ObservationIgnored private var frameOutput: AVPlayerItemVideoOutput?
    private var resumeAfterScrub = false
    @ObservationIgnored private var scrubOrigin: Double = 0
    /// Latest requested scrub position plus how exact it has to be. Only one seek is ever in
    /// flight; the rest coalesce into this, which is what keeps dragging fluid (QA1820).
    private var pendingSeek: (time: CMTime, tolerance: CMTime)?
    private var seekInFlight = false
    /// Give short clips a second pass before advancing.
    private var shortClipReplayed = false

    /// Subtitle tracks the HLS playlist carries. Bluesky publishes uploaded WebVTT captions
    /// as renditions in the stream, so AVFoundation surfaces them and we don't parse anything.
    private var captionTrack: (group: AVMediaSelectionGroup, option: AVMediaSelectionOption)?
    private(set) var captionsOn = false
    var hasCaptions: Bool { captionTrack != nil }

    var fraction: Double { duration > 0 ? min(max(current / duration, 0), 1) : 0 }
    var remaining: Double { max(duration - current, 0) }

    @ObservationIgnored private let firstFrame = VideoPreroll()

    /// A paused item attached to the Reel's own layer can draw frame zero.
    /// Leave audio, observers and exclusive playback with the visible feed.
    func prepareFirstFrame(url: URL) {
        let player = player(for: url)
        player.isMuted = true
        if (player.currentItem?.asset as? AVURLAsset)?.url != url {
            let item = VideoPlaybackManager.shared.makeItem(for: url)
            firstFrame.cancel()
            item.preferredForwardBufferDuration = 1
            player.replaceCurrentItem(with: item)
        }
        firstFrame.prepare(player)
    }

    @ObservationIgnored private var tracked: PostView?
    @ObservationIgnored private var owner: String?
    @ObservationIgnored private var checkpoint = 0
    @ObservationIgnored private var requestedTime: Double?
    @ObservationIgnored private var resume: Int?
    @ObservationIgnored private var finished = false

    private func savePosition() {
        guard let tracked, ReadingLog.shared.owner == owner, !finished else { return }
        ReadingLog.shared.progress(tracked, seconds: current, duration: duration)
    }

    func load(url: URL, autoplay: Bool, post: PostView? = nil, reelCaptions: Bool? = nil) {
        firstFrame.cancel()
        let player = player(for: url, reel: reelCaptions != nil)
        let existing = player.currentItem
        let matches = (existing?.asset as? AVURLAsset)?.url == url && existing?.status != .failed
        if !matches || configuredItem !== existing {
            player.pause()
            VideoPlaybackManager.shared.releaseAudio(for: player)
            playing = false
            detachFrameOutput()
            captionsTask?.cancel()
            let item = (matches ? existing : nil) ?? VideoPlaybackManager.shared.makeItem(for: url)
            savePosition()
            requestedTime = nil
            tracked = post
            owner = ReadingLog.shared.owner
            finished = false
            let parked = matches ? parkedPosition : nil
            parkedPosition = nil
            current = parked ?? 0
            checkpoint = Int(current)
            resume = parked == nil && !ReadingLog.shared.paused
                ? post.flatMap { ReadingLog.shared.records["video" + $0.uri]?.seconds } : nil
            duration = 0
            shortClipReplayed = false
            removeObservers()
            item.preferredForwardBufferDuration = 0
            if existing !== item { player.replaceCurrentItem(with: item) }
            configuredItem = item
            muted = preference.muted
            player.isMuted = true
            player.actionAtItemEnd = .none
            player.preventsDisplaySleepDuringVideoPlayback = true

            captionTrack = nil
            captionsOn = false

            captionsTask = Task { [weak self] in
                guard let group = try? await item.asset.loadMediaSelectionGroup(for: .legible) else { return }
                guard !Task.isCancelled, let self, backingPlayer?.currentItem === item else { return }
                // "Forced" subtitles are burned-in translations of on-screen text, not captions.
                let options = group.options.filter {
                    !$0.hasMediaCharacteristic(.containsOnlyForcedSubtitles)
                }
                guard !options.isEmpty else { return }
                let preferred = AVMediaSelectionGroup.mediaSelectionOptions(
                    from: options, filteredAndSortedAccordingToPreferredLanguages: Locale.preferredLanguages)
                guard let option = preferred.first ?? options.first else { return }
                captionTrack = (group, option)
                let selected = item.currentMediaSelection.selectedMediaOption(in: group)
                captionsOn = selected.map(options.contains) ?? false
                if let reelCaptions, captionsOn != reelCaptions { toggleCaptions() }
            }
        }
        // HLS may deliver no new buffers once paused. Subscribe while the
        // current reel plays, without enabling output for preloaded neighbors.
        if reelCaptions != nil, let item = configuredItem, frameOutput == nil {
            let output = AVPlayerItemVideoOutput(pixelBufferAttributes: nil)
            item.add(output)
            frameOutput = output
        } else if reelCaptions == nil {
            detachFrameOutput()
        }
        // Always: `teardown()` pulls the observers when the view goes away, and the view can
        // come back with the same URL — without this the clock freezes while the video plays.
        addObservers()
        if autoplay && !pausedByUser { play(enteringReel: reelCaptions != nil) }
        else { setMuted(preference.muted) }
    }

    /// Reuse the current item's selection group. A tap never starts another track load.
    func toggleCaptions() {
        guard let item = backingPlayer?.currentItem, item === configuredItem, let captionTrack else { return }
        item.select(captionsOn ? nil : captionTrack.option, in: captionTrack.group)
        captionsOn.toggle()
    }

    private func addObservers() {
        guard let item = player.currentItem else { return }
        // Late notifications from a released page must never revive its player.
        let observed = ObjectIdentifier(item)
        // Duration can change as HLS loads. Read it on change instead of polling
        // AVFoundation on the main thread at every scrubber tick.
        if durationObserver == nil {
            durationObserver = item.observe(\.duration, options: [.initial, .new]) { [weak self] _, change in
                guard let seconds = change.newValue?.seconds, seconds.isFinite, seconds > 0 else { return }
                Task { @MainActor in
                    guard let self, let current = self.backingPlayer?.currentItem,
                          ObjectIdentifier(current) == observed, self.duration != seconds else { return }
                    self.duration = seconds
                    if let requestedTime = self.requestedTime {
                        self.requestedTime = nil
                        self.seek(to: min(requestedTime, max(0, seconds - 0.1)))
                    } else if let resume = self.resume {
                        self.resume = nil
                        if self.current < 2, Double(resume) < seconds - 2 { self.seek(to: Double(resume)) }
                    }
                }
            }
        }
        if volumeObserver == nil {
            volumeObserver = AVAudioSession.sharedInstance().observe(\.outputVolume, options: [.old, .new]) { [weak self] _, change in
                guard let old = change.oldValue, let new = change.newValue, old != new else { return }
                Task { @MainActor in
                    guard UIApplication.shared.applicationState == .active,
                          let self, let current = self.backingPlayer?.currentItem,
                          ObjectIdentifier(current) == observed else { return }
                    self.volumeChanged()
                }
            }
        }
        if interruptionObserver == nil {
            interruptionObserver = NotificationCenter.default.addObserver(
                forName: AVAudioSession.interruptionNotification,
                object: AVAudioSession.sharedInstance(), queue: .main
            ) { [weak self] note in
                guard let type = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt else { return }
                let options = note.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
                Task { @MainActor in
                    guard let self, let item = self.backingPlayer?.currentItem,
                          ObjectIdentifier(item) == observed else { return }
                    self.handleInterruption(type: type, options: options)
                }
            }
        }
        if endObserver == nil {
            endObserver = NotificationCenter.default.addObserver(
                forName: AVPlayerItem.didPlayToEndTimeNotification, object: item, queue: .main
            ) { [weak self] _ in
                // Hop explicitly — `assumeIsolated` traps if the callback isn't on MainActor.
                Task { @MainActor in
                    guard let self, let currentItem = self.backingPlayer?.currentItem,
                          ObjectIdentifier(currentItem) == observed, self.endObserver != nil, !self.scrubbing else { return }
                    // Record completion once per loaded clip, even on a loop.
                    if !self.finished, let post = self.tracked, self.owner == ReadingLog.shared.owner {
                        self.finished = true
                        ReadingLog.shared.progress(post, seconds: self.duration, duration: self.duration)
                    }
                    if self.endBehavior == .replay || ((self.zoomed || self.boosting) && self.endBehavior == .advance) {
                        self.replayFromStart()
                    } else if self.endBehavior == .advance, self.duration > 0,
                              self.duration < 4, !self.shortClipReplayed {
                        self.shortClipReplayed = true
                        self.replayFromStart()
                    } else {
                        let advance = self.playing && self.endBehavior == .advance
                        self.player.pause()
                        VideoPlaybackManager.shared.releaseAudio(for: self.player, handingOff: advance)
                        self.playing = false
                        self.replayFromStart()
                        if advance { self.completions += 1 }
                    }
                }
            }
        }
        if timeObserver == nil {
            // Scrubbing tracks the finger separately. Avoid 30 main-thread updates per second.
            timeObserver = player.addPeriodicTimeObserver(
                forInterval: CMTime(value: 1, timescale: 12), queue: .main
            ) { [weak self] time in
                MainActor.assumeIsolated {
                    guard let self, self.configuredItem.map(ObjectIdentifier.init) == observed,
                          !self.scrubbing, !self.seekInFlight else { return }
                    let seconds = time.seconds
                    if seconds.isFinite, self.current != seconds {
                        self.current = seconds
                        if !self.finished, self.tracked != nil, abs(Int(seconds) - self.checkpoint) >= 5 {
                            self.checkpoint = Int(seconds)
                            self.savePosition()
                        }
                    }
                }
            }
        }
    }

    private func removeObservers() {
        if let timeObserver { player.removeTimeObserver(timeObserver) }
        timeObserver = nil
        if let endObserver { NotificationCenter.default.removeObserver(endObserver) }
        endObserver = nil
        if let interruptionObserver { NotificationCenter.default.removeObserver(interruptionObserver) }
        interruptionObserver = nil
        durationObserver?.invalidate()
        durationObserver = nil
        volumeObserver?.invalidate()
        volumeObserver = nil
        resumeAfterInterruption = false
    }

    func handleInterruption(type: UInt, options: UInt) {
        guard let player = backingPlayer, VideoPlaybackManager.shared.isCurrent(player) else {
            resumeAfterInterruption = false
            return
        }
        switch AVAudioSession.InterruptionType(rawValue: type) {
        case .began:
            guard playing, !scrubbing else { return }
            resumeAfterInterruption = true
            player.pause()
            VideoPlaybackManager.shared.releaseAudio(for: player)
            playing = false
        case .ended:
            guard resumeAfterInterruption else { return }
            resumeAfterInterruption = false
            if AVAudioSession.InterruptionOptions(rawValue: options).contains(.shouldResume) {
                play()
            } else {
                pause()
            }
        default: break
        }
    }

    private func detachFrameOutput() {
        guard let frameOutput else { return }
        configuredItem?.remove(frameOutput)
        self.frameOutput = nil
    }

    private func replayFromStart() {
        player.seek(to: .zero, toleranceBefore: .zero, toleranceAfter: .zero)
        current = 0
        if playing { player.playImmediately(atRate: speed) }
    }

    func play(enteringReel: Bool = false) {
        VideoPlaybackManager.shared.makeCurrent(player, audibleReel: enteringReel && !preference.muted && !scrubbing)
        resumeAfterInterruption = false
        playing = true
        pausedByUser = false
        // Restoring an unmuted preference must also activate iOS audio. Tapping
        // Unmute isn't guaranteed to happen in this launch or on this player.
        applySound(preference.muted)
        // Not `play()`: this starts on whatever is already buffered instead of waiting for
        // the player to decide it has enough.
        player.playImmediately(atRate: speed)
    }

    func pause() {
        resumeAfterInterruption = false
        player.pause()
        VideoPlaybackManager.shared.releaseAudio(for: player)
        playing = false
        pausedByUser = true
    }

    func togglePlayback() { playing ? pause() : play() }

    // MARK: Scrubbing

    func beginScrub(at fraction: Double? = nil) {
        guard duration > 0, !scrubbing else { return }
        resumeAfterScrub = playing
        scrubOrigin = current
        scrubbing = true
        // Display the exact touch immediately, even while a vertical swipe is
        // still possible. Keep audio ownership through this transient pause.
        if let fraction { current = duration * min(1, max(0, fraction)) }
        player.pause()
    }

    func cancelScrub() {
        guard scrubbing else { return }
        current = scrubOrigin
        finishScrub()
    }

    /// Moves the playhead while the finger is down. Sloppy tolerances on purpose — an exact
    /// seek per touch event would drop to a slideshow of key frames.
    func scrub(to seconds: Double) {
        guard duration > 0 else { return }
        current = min(max(seconds, 0), duration)
        enqueueSeek(to: current, tolerance: CMTime(seconds: 0.2, preferredTimescale: 600))
    }

    func endScrub(at fraction: Double? = nil) {
        guard scrubbing else { return }
        if let fraction { current = duration * min(1, max(0, fraction)) }
        enqueueSeek(to: current, tolerance: .zero)
        finishScrub()
    }

    private func finishScrub() {
        scrubbing = false
        if resumeAfterScrub && playing && VideoPlaybackManager.shared.isCurrent(player) { play() }
        resumeAfterScrub = false
    }

    func playFromComment(_ seconds: Double) {
        resume = nil
        if duration > 0 { seek(to: min(seconds, max(0, duration - 0.1))) }
        else { requestedTime = seconds }
        play()
    }

    func stepFrame(_ direction: Int) {
        guard pausedByUser, !playing, !scrubbing, let item = backingPlayer?.currentItem else { return }
        resume = nil
        if direction > 0 ? item.canStepForward : item.canStepBackward {
            item.step(byCount: direction)
        } else {
            // Some adaptive streams don't expose sample stepping.
            seek(to: current + Double(direction) / 30)
        }
    }

    func seek(to seconds: Double) {
        guard duration > 0 else { return }
        current = min(max(seconds, 0), duration)
        enqueueSeek(to: current, tolerance: .zero)
    }

    private func enqueueSeek(to seconds: Double, tolerance: CMTime) {
        pendingSeek = (CMTime(seconds: seconds, preferredTimescale: 600), tolerance)
        drainSeeks()
    }

    private func drainSeeks() {
        guard !seekInFlight, let next = pendingSeek else { return }
        pendingSeek = nil
        seekInFlight = true
        let seekingPlayer = ObjectIdentifier(player)
        player.seek(to: next.time, toleranceBefore: next.tolerance, toleranceAfter: next.tolerance) { [weak self] _ in
            Task { @MainActor in
                guard let self, let active = self.backingPlayer, ObjectIdentifier(active) == seekingPlayer else { return }
                self.seekInFlight = false
                self.drainSeeks()
            }
        }
    }

    // MARK: Toggles

    func cycleSpeed() {
        let index = Self.speeds.firstIndex(of: speed) ?? 0
        setSpeed(Self.speeds[(index + 1) % Self.speeds.count])
    }

    func setSpeed(_ value: Float) {
        speed = value
        if playing, !scrubbing { backingPlayer?.rate = value }
    }

    /// Never change device volume or unmute a background preview.
    func volumeChanged() {
        guard muted, playing, let backingPlayer, VideoPlaybackManager.shared.isCurrent(backingPlayer) else { return }
        toggleMuted()
    }

    func toggleMuted() {
        let requested = !muted
        applySound(requested)
        if preference.muted != requested { preference.muted = requested }
    }

    /// Sync a different player's setting without allocating an inactive player.
    func setMuted(_ value: Bool) {
        guard value != muted || backingPlayer?.isMuted != value else { return }
        applySound(value)
    }

    private func applySound(_ requestedMute: Bool) {
        muted = requestedMute
        guard let player = backingPlayer else { return }
        let manager = VideoPlaybackManager.shared
        guard !requestedMute, playing, !scrubbing, manager.isCurrent(player) else {
            player.isMuted = true
            manager.releaseAudio(for: player)
            return
        }
        do {
            try manager.acquireAudio(for: player, activate: activateAudio, deactivate: deactivateAudio)
        } catch {
            // Keep the speaker tappable without changing the saved preference.
            muted = true
        }
        player.isMuted = muted
    }

    /// Read the decoded video itself. Snapshotting an AVPlayerLayer can
    /// produce an empty image or include the letterbox around the picture.
    func currentFrame(pausing: Bool = false) async -> UIImage? {
        guard let item = backingPlayer?.currentItem, !Task.isCancelled else { return nil }
        let temporary = frameOutput == nil
        let output = frameOutput ?? AVPlayerItemVideoOutput(pixelBufferAttributes: nil)
        if temporary { item.add(output) }
        defer { if temporary { item.remove(output) } }
        if pausing { pause() }
        let time = item.currentTime()
        for _ in 0..<6 {
            if let buffer = pixelBufferFrame(item, output: output) { return buffer }
            do { try await Task.sleep(for: .milliseconds(20)) } catch { return nil }
            guard backingPlayer?.currentItem === item else { return nil }
        }
        return try? await MediaSave.frame(from: item.asset, at: time)
    }

    private static let frameContext = CIContext(options: [.cacheIntermediates: false])

    private func pixelBufferFrame(_ item: AVPlayerItem, output: AVPlayerItemVideoOutput) -> UIImage? {
        let time = item.currentTime()
        // Host time: copy the buffer that is actually on screen right now.
        let host = CACurrentMediaTime()
        var display: CMTime = .zero
        guard let buffer = output.copyPixelBuffer(forItemTime: time, itemTimeForDisplay: &display)
                ?? output.copyPixelBuffer(forItemTime: output.itemTime(forHostTime: host),
                                          itemTimeForDisplay: &display)
        else { return nil }
        let ci = CIImage(cvPixelBuffer: buffer)
        guard let cg = Self.frameContext.createCGImage(ci, from: ci.extent) else { return nil }
        return UIImage(cgImage: cg)
    }

    // A transient app switch is not a page change. Keep the current item,
    // layer and exact playhead. Resume only if the user had not paused.
    func suspendReel() {
        guard let backingPlayer else { return }
        backingPlayer.pause()
        VideoPlaybackManager.shared.releaseAudio(for: backingPlayer)
        playing = false
        resumeAfterScrub = false
        endScrub()
        removeObservers()
        savePosition()
    }

    /// Keep the last control state while the page is offscreen. Only an active
    /// Reels pane can retain the paused stream for a quick return.
    func unloadFlowVideo(reelScope: UUID? = nil) {
        guard let backingPlayer else { return }
        teardown(leavingReel: reelScope != nil)
        captionsTask?.cancel()
        captionsTask = nil
        // All active observers, frame output and audio have been detached.
        if let reelScope, let item = configuredItem, item === backingPlayer.currentItem,
           let url = (item.asset as? AVURLAsset)?.url, !seekInFlight {
            VideoWarmup.shared.parkReel(backingPlayer, url: url, scope: reelScope, position: current)
        } else {
            backingPlayer.replaceCurrentItem(with: nil)
        }
        configuredItem = nil
        parkedPosition = nil
        self.backingPlayer = nil
        playing = false
        seekInFlight = false
        resumeAfterScrub = false
        captionTrack = nil
        captionsOn = false
    }

    func teardown(leavingReel: Bool = false) {
        firstFrame.cancel()
        savePosition()
        removeObservers()
        scrubbing = false
        boosting = false
        boostLocked = false
        pendingSeek = nil
        shortClipReplayed = false
        detachFrameOutput()
        if let backingPlayer { VideoPlaybackManager.shared.deactivate(backingPlayer, leavingReel: leavingReel) }
    }
}

/// The video the reader is looking at right now — one-post mode's menu uses this to save
/// a frame or download without threading the player up through the page.
@MainActor
@Observable
final class ActiveVideo {
    static let shared = ActiveVideo()

    private(set) var playback: VideoPlayback?
    private(set) var url: URL?
    private(set) var post: PostView?

    @ObservationIgnored private var pending: (uri: String, time: Double, deadline: ContinuousClock.Instant)?

    func jump(to seconds: Double, uri: String, onNextLoad: Bool = false) {
        if !onNextLoad, post?.uri == uri, let playback {
            pending = nil
            playback.playFromComment(seconds)
        } else {
            pending = (uri, seconds, .now + .seconds(15))
        }
    }

    func bind(_ playback: VideoPlayback, url: URL, post: PostView?) {
        if let pending, post?.uri == pending.uri {
            self.pending = nil
            if pending.deadline > .now { playback.playFromComment(pending.time) }
        }
        self.playback = playback
        self.url = url
        self.post = post
    }

    func creditedFrame(for target: PostView, pausing: Bool = true) async throws -> UIImage {
        guard post?.uri == target.uri, !target.author.handle.isEmpty,
              let playback, let item = playback.player.currentItem else { throw MediaSave.SaveError.noImage }
        let time = item.currentTime()
        var frame = await playback.currentFrame(pausing: pausing)
        // Some HLS streams do not supply a still when playback is already paused.
        if frame == nil, self.playback === playback, post?.uri == target.uri, !Task.isCancelled,
           case .video(let did, let cid) = PostDownload(target) {
            frame = try? await MediaSave.originalFrame(did: did, cid: cid, at: time)
        }
        guard !Task.isCancelled, self.playback === playback, post?.uri == target.uri,
              playback.player.currentItem === item, let frame else { throw MediaSave.SaveError.noImage }
        return try MediaSave.watermark(frame, handle: target.author.handle)
    }

    func saveCreditedFrame(for target: PostView, pausing: Bool = true) async throws {
        let image = try await creditedFrame(for: target, pausing: pausing)
        try await MediaSave.save(image: image)
    }

    func unbind(_ playback: VideoPlayback) {
        guard self.playback === playback else { return }
        self.playback = nil
        self.url = nil
        self.post = nil
    }
}

struct PostVideoTap {
    enum Target { case inlinePicture, controls, fullscreenPicture, outside }
    var target: Target
    var scrubbing, boosting, blocked: Bool

    var opensFullscreen: Bool {
        target == .inlinePicture && !scrubbing && !boosting && !blocked
    }
}

extension View {
    // Each post has its own namespace. Keep photo galleries on their existing transition.
    @ViewBuilder func postVideoSource(_ isVideo: Bool, index: Int, in namespace: Namespace.ID) -> some View {
        if isVideo { self.matchedTransitionSource(id: index, in: namespace) }
        else { self }
    }

    @ViewBuilder func postVideoZoom(_ isVideo: Bool, index: Int, in namespace: Namespace.ID) -> some View {
        if isVideo { self.navigationTransition(.zoom(sourceID: index, in: namespace)) }
        else { self }
    }

    @ViewBuilder fileprivate func inlineVideoSource(_ source: (URL, Namespace.ID)?) -> some View {
        if let (url, namespace) = source { self.matchedTransitionSource(id: url, in: namespace) }
        else { self }
    }
}

/// Post detail and Reels share a player. Only post detail needs a control row.
/// The masonry feed keeps its silent autoplaying thumbnails.
struct MinimalVideoPlayer: View {
    let url: URL
    let aspect: Double
    /// False while the post's media is still blurred — revealing it starts playback.
    var autoplay = true
    /// Flow keeps the poster mounted across pane changes.
    var playbackEnabled = true
    var suspended = false
    var primeFirstFrame = false
    var reelScope: UUID? = nil
    /// The post this video belongs to, so a double tap on the picture can like it.
    var post: PostView? = nil
    /// Thumbnail that stands in until the player has drawn its first frame, so a video
    /// that is still buffering never shows as a black rectangle.
    var posterURL: URL? = nil
    /// Bottom safe area to paint black under the control row, so the bar runs to the edge
    /// of the screen the way it does when the video owns the whole page.
    var bottomInset: CGFloat = 0
    /// One-post mode hands the player the whole page and lets the picture letterbox inside
    /// it; inline uses just as much height as the aspect ratio asks for.
    var fillsHeight = false
    /// How far down from the top of a full-height player the 2× chip should sit so it clears
    /// chrome like the feed picker. Zero outside one-post mode.
    var boostTopInset: CGFloat = 0
    /// Only the active Flow page can advance its pager.
    var onEnded: (() -> Void)? = nil
    var collapseCaption: (() -> Void)? = nil
    var reelActionsVisible = false

    static let barHeight: CGFloat = 52

    @Environment(AppSettings.self) private var settings
    @State private var video = VideoPlayback()
    @State private var inlineLayer: AVPlayerLayer?
    @State private var fullScreen = false
    @Namespace private var videoZoom

    private enum Request: Equatable {
        case idle, suspend(URL), prepare(URL), play(URL)
    }

    private var request: Request {
        if playbackEnabled { return .play(url) }
        if suspended { return .suspend(url) }
        return primeFirstFrame ? .prepare(url) : .idle
    }

    private var clampedAspect: Double { max(0.4, min(aspect, 2.5)) }

    var body: some View {
        VideoStage(video: video, aspect: clampedAspect, fillsHeight: fillsHeight,
                   bottomInset: bottomInset, isFullScreen: false, context: fillsHeight ? .reel : .inline,
                   onFullScreen: { if autoplay && !fullScreen { fullScreen = true } },
                   inlineZoom: (url, videoZoom), pictureBlocked: !autoplay || fullScreen,
                   playbackEnabled: playbackEnabled, primeFirstFrame: primeFirstFrame || (suspended && video.hasAllocatedPlayer),
                   boostTopInset: boostTopInset, post: post, posterURL: posterURL,
                   onEnded: onEnded, collapseCaption: collapseCaption, reelActionsVisible: reelActionsVisible, onLayer: { inlineLayer = $0 })
        .allowsHitTesting(playbackEnabled)
        .accessibilityHidden(!playbackEnabled)
        .task(id: request) {
            // The cover still owns this player while a scene change suspends Flow.
            guard !Task.isCancelled, !fullScreen else { return }
            switch request {
            case .idle:
                stopPlayback()
            case .suspend:
                video.suspendReel()
            case .prepare(let url):
                video.prepareFirstFrame(url: url)
            case .play(let url):
                video.load(url: url, autoplay: autoplay, post: post,
                           reelCaptions: fillsHeight ? settings.reelCaptions : nil)
                ActiveVideo.shared.bind(video, url: url, post: post)
            }
        }
        .onDisappear {
            guard !fullScreen else { return }
            stopPlayback()
        }
        .onChange(of: autoplay) { _, canPlay in
            guard playbackEnabled else { return }
            if canPlay { video.play() } else { video.pause() }
        }
        .onChange(of: VideoMute.shared.muted) { _, muted in
            if playbackEnabled { video.setMuted(muted) }
        }
        .fullScreenCover(isPresented: $fullScreen) {
            MediaCover { motion in
                FullscreenVideo(url: url, aspect: clampedAspect, poster: posterURL, post: post,
                                motion: motion, original: video, context: fillsHeight ? .reel : .fullscreen)
            }
            .navigationTransition(.zoom(sourceID: url, in: videoZoom))
        }
        .onChange(of: fullScreen) { _, on in
            // One AVPlayer only draws into one layer; hand it over and take it back.
            if !on && !playbackEnabled {
                stopPlayback()
            } else {
                inlineLayer?.player = on ? nil : video.player
            }
        }
    }

    private func stopPlayback() {
        ActiveVideo.shared.unbind(video)
        if fillsHeight {
            inlineLayer = nil
            video.unloadFlowVideo(reelScope: reelScope)
        } else {
            video.teardown()
        }
    }
}

/// Picture + scrub line + control bar, stacked. Shared by the inline and full-screen
/// presentations. Flow and fullscreen reserve narrow edge strips for skipping. A hold
/// on either side runs at 2× in both presentations.
struct VideoStage: View {
    let video: VideoPlayback
    let aspect: Double
    let fillsHeight: Bool
    let bottomInset: CGFloat
    let isFullScreen: Bool
    let context: VideoContext
    let onFullScreen: () -> Void
    var inlineZoom: (URL, Namespace.ID)? = nil
    var pictureBlocked = false
    var playbackEnabled = true
    var primeFirstFrame = false
    @Environment(AppSettings.self) private var settings
    /// Clears one-post top chrome (safe area + feed button) when the player fills the page.
    var boostTopInset: CGFloat = 0
    /// The post this video belongs to, for double tap to like.
    var post: PostView? = nil
    /// Stands in over the picture until the player has drawn its first frame.
    var posterURL: URL? = nil
    var motion: MediaDismissal? = nil
    var onEnded: (() -> Void)? = nil
    var collapseCaption: (() -> Void)? = nil
    var reelActionsVisible = false
    var onLayer: (AVPlayerLayer) -> Void = { _ in }

    @State private var frameReady = FrameReadiness()

    /// Tall enough to grab without looking, and it straddles the video's bottom edge so most
    /// of it lands on the black bar rather than stealing taps from the picture.
    private static let scrubZoneHeight = ReelControlLayout.trackSpace
    private var isReel: Bool { fillsHeight && !isFullScreen }
    private var clean: Bool { isReel && OnePostImages.shared.cleanPlayer == ObjectIdentifier(video) }

    private var scrubPadding: CGFloat {
        if fillsHeight {
            return bottomInset + (reelActionsVisible ? ReelControlLayout.trackOffset - Self.scrubZoneHeight / 2 : 0)
        }
        return MinimalVideoPlayer.barHeight + bottomInset - Self.scrubZoneHeight / 2
    }

    var body: some View {
        ZStack(alignment: .bottom) {
            VStack(spacing: 0) {
                Group {
                    if playbackEnabled || primeFirstFrame {
                        picture
                    } else {
                        Color.black.overlay { poster }
                    }
                }
                .transition(.identity)
                if !fillsHeight {
                    InlineVideoControlBar(video: video, onFullScreen: onFullScreen)
                }
                if bottomInset > 0 { Color.black.frame(height: bottomInset) }
            }
            if !fillsHeight || (!video.zoomed && !clean) {
                Group {
                    if isReel && !playbackEnabled {
                        ParkedReelTrack(fraction: video.fraction)
                            .frame(height: Self.scrubZoneHeight)
                            .allowsHitTesting(false)
                            .accessibilityHidden(true)
                    } else {
                        VideoScrubBar(video: video, zoneHeight: Self.scrubZoneHeight)
                            .accessibilityIdentifier(isReel ? (frameReady.ready ? "reel-ready" : "reel-loading") : "video-scrubber")
                    }
                }
                    .padding(.bottom, scrubPadding)
                    .opacity(motion?.controlsOpacity ?? 1)
            }
        }
        .overlay(alignment: .top) {
            if fillsHeight {
                if (isFullScreen || reelActionsVisible) && playbackEnabled && !clean {
                    ReelPlaybackIndicators(video: video)
                        .padding(.top, isFullScreen ? 64 : boostTopInset)
                        .opacity(motion?.controlsOpacity ?? 1)
                }
            } else {
                boostChip
            }
        }
        .overlay(alignment: .topTrailing) {
            if isFullScreen && video.hasCaptions && !video.scrubbing {
                Button { video.toggleCaptions() } label: {
                    Image(systemName: video.captionsOn ? "captions.bubble.fill" : "captions.bubble")
                        .foregroundStyle(.white)
                        .frame(width: 44, height: 44)
                        .background(.black.opacity(0.5), in: Circle())
                }
                .accessibilityLabel(video.captionsOn ? "Turn captions off" : "Turn captions on")
                .accessibilityIdentifier("video-subtitles")
                .padding(16)
                .opacity(motion?.controlsOpacity ?? 1)
            }
        }
        // A borrowed player has two stages. Only the visible one owns its end action.
        .onChange(of: endBehavior, initial: true) { _, behavior in
            if let behavior { video.endBehavior = behavior }
        }
        .onChange(of: video.completions) {
            guard endBehavior == .advance, !video.playing else { return }
            onEnded?()
        }
    }

    private var endBehavior: VideoEndBehavior? {
        guard playbackEnabled, !pictureBlocked else { return nil }
        guard fillsHeight else { return .replay }
        return .resolve(autoplay: context.autoplay(preference: settings.videoAutoplay),
                        autoscroll: settings.videoAutoscroll, hasNextSource: onEnded != nil)
    }

    @ViewBuilder
    private var picture: some View {
        let surface = PlayerSurface(player: pictureBlocked ? nil : video.player(for: inlineZoom?.0, reel: isReel), clearLetterbox: isFullScreen) { view in
            frameReady.watch(view.playerLayer)
            onLayer(view.playerLayer)
        }

        if fillsHeight && !isFullScreen {
            // The Reel owns the pinch so a finger over the caption can participate.
            GeometryReader { geo in
                // The layer already fits the decoded video. An extra fit to
                // guessed metadata can letterbox it twice as HLS starts.
                surface
                    .frame(width: geo.size.width, height: geo.size.height)
                    .overlay { poster }
                    .transaction { $0.animation = nil } // Keep poster and layer on the same visible bounds during paging.
                    .modifier(ReelPictureTransform())
                    .clipped()
                    .background(.black)
                    .overlay { VideoPictureTaps(video: video, post: post, collapseCaption: collapseCaption) }
                    .modifier(VideoSpeedZones(video: video, reel: true, supportsClean: playbackEnabled && reelActionsVisible, top: boostTopInset,
                                              bottom: reelActionsVisible ? ReelControlLayout.trackOffset + 24 : 0))
            }
            .inlineVideoSource(inlineZoom)
            .overlay { pauseChrome }
        } else if fillsHeight {
            ZoomableVideoPicture(video: video, aspect: aspect, motion: motion,
                                 topInset: boostTopInset) {
                surface.aspectRatio(aspect, contentMode: .fit).overlay { poster }
            } touches: {
                if let motion {
                    FullscreenVideoTouches(video: video, post: post, motion: motion)
                } else {
                    VideoPictureTaps(video: video, post: post)
                }
            }
            .inlineVideoSource(inlineZoom)
            .overlay { pauseChrome.opacity(motion?.controlsOpacity ?? 1) }
        } else {
            ZoomableVideoPicture(video: video, aspect: aspect, motion: nil, topInset: 0) {
                surface.aspectRatio(aspect, contentMode: .fit).overlay { poster }
            } touches: {
                Color.clear.contentShape(Rectangle())
                    .onTapGesture(perform: expandPicture)
                    .doubleTapToLike(post, enabled: post != nil && !pictureBlocked)
                    .accessibilityAction(named: "Full screen", expandPicture)
            }
            .aspectRatio(aspect, contentMode: .fit)
            .inlineVideoSource(inlineZoom)
            .overlay { pauseChrome }
        }
    }

    private func expandPicture() {
        let tap = PostVideoTap(target: fillsHeight || isFullScreen ? .fullscreenPicture : .inlinePicture,
                               scrubbing: video.scrubbing, boosting: video.boosting, blocked: pictureBlocked)
        if tap.opensFullscreen { onFullScreen() }
    }

    /// The thumbnail, held over the picture until the layer has actually drawn a frame —
    /// buffering is invisible instead of a black rectangle. Also covers the layer swap
    /// when the full-screen stage takes the player over.
    @ViewBuilder
    private var poster: some View {
        ZStack {
            if let posterURL, !(playbackEnabled || primeFirstFrame) || !frameReady.ready {
                CachedImage(url: posterURL, targetWidth: 600, contentMode: .fit)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .transition(.asymmetric(insertion: .identity, removal: .opacity))
            }
        }
        .animation(.easeOut(duration: 0.12), value: frameReady.ready)
        .allowsHitTesting(false)
    }

    /// Pause sits in the middle of the picture so it's obvious the video isn't running;
    /// mute sits under it, not under the finger that just tapped.
    @ViewBuilder
    private var pauseChrome: some View {
        if video.pausedByUser, !video.playing, !video.scrubbing, !clean {
            VStack(spacing: 16) {
                Image(systemName: "pause.fill")
                    .font(.system(size: 52, weight: .semibold))
                    .foregroundStyle(.white)
                    .shadow(color: .black.opacity(0.45), radius: 10)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
                HStack(spacing: 14) {
                    if fillsHeight { stepButton(-1) }
                    Button {
                        video.toggleMuted()
                    } label: {
                        Image(systemName: video.muted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                            .font(.system(size: 18, weight: .semibold))
                            .foregroundStyle(.white)
                            .frame(width: 44, height: 44)
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .glassEffect(.regular.interactive(), in: .circle)
                    .accessibilityLabel(video.muted ? "Unmute" : "Mute")
                    if fillsHeight { stepButton(1) }
                }
            }
        }
    }

    private func stepButton(_ delta: Int) -> some View {
        Button { video.stepFrame(delta) } label: {
            Image(systemName: delta < 0 ? "backward.frame.fill" : "forward.frame.fill")
                .foregroundStyle(.white).frame(width: 44, height: 44).contentShape(Circle())
        }
        .buttonStyle(.plain)
        .glassEffect(.regular.interactive(), in: .circle)
        .accessibilityLabel(delta < 0 ? "Previous frame" : "Next frame")
    }

    /// Hold-to-speed badge. In one-post mode it sits under the feed picker so it never
    /// hides behind it; elsewhere it hugs the top of the picture.
    @ViewBuilder
    private var boostChip: some View {
        if video.boosting {
            HStack(spacing: 3) {
                Image(systemName: video.boostLocked ? "lock.fill" : "chevron.compact.down")
                    .font(.system(size: 7, weight: .bold))
                    .opacity(video.boostLocked ? 1 : 0.7)
                Text("2×")
                    .font(.system(size: 10, weight: .bold).monospacedDigit())
            }
            .foregroundStyle(.white)
            .padding(.horizontal, 7)
            .padding(.vertical, 3.5)
            .background(.black.opacity(0.55), in: Capsule())
            .overlay(Capsule().strokeBorder(.white.opacity(video.boostLocked ? 0.55 : 0.18), lineWidth: 0.75))
            .padding(.top, fillsHeight ? max(boostTopInset, 56) : 10)
            .animation(.snappy(duration: 0.16), value: video.boostLocked)
            .transition(.opacity.combined(with: .scale(scale: 0.85)))
            .allowsHitTesting(false)
        }
    }


}

/// Preview on contact, before UIKit decides whether the pager owns the swipe.
/// A vertical swipe never sends an AVPlayer seek. A tap sends one precise seek.
private struct ScrubSurface: UIViewRepresentable {
    let video: VideoPlayback

    func makeCoordinator() -> ScrubTouch { ScrubTouch() }

    func makeUIView(context: Context) -> UIView {
        let surface = UIView()
        surface.addGestureRecognizer(context.coordinator)
        return surface
    }

    func updateUIView(_ view: UIView, context: Context) {
        context.coordinator.video = video
    }

    static func dismantleUIView(_ view: UIView, coordinator: ScrubTouch) {
        coordinator.isEnabled = false
    }

    final class ScrubTouch: UIGestureRecognizer {
        weak var video: VideoPlayback?
        private weak var active: VideoPlayback?
        private var start = CGPoint.zero

        private func fraction(_ point: CGPoint) -> Double {
            min(1, max(0, point.x / max(1, view?.bounds.width ?? 0)))
        }

        override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
            guard active == nil, touches.count == 1, let touch = touches.first,
                  let video, video.duration > 0, !video.scrubbing else {
                state = state == .possible ? .failed : .cancelled
                return
            }
            active = video
            start = touch.location(in: view)
            video.beginScrub(at: fraction(start))
        }

        override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent) {
            guard let active, active.scrubbing, let touch = touches.first else { return }
            let point = touch.location(in: view)
            if state == .possible {
                let dx = abs(point.x - start.x), dy = abs(point.y - start.y)
                guard max(dx, dy) >= 4 else { return }
                guard dx > dy else { state = .failed; return }
                state = .began
            } else {
                state = .changed
            }
            active.scrub(to: fraction(point) * active.duration)
        }

        override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) {
            guard let touch = touches.first else { return }
            active?.endScrub(at: fraction(touch.location(in: view)))
            active = nil
            state = .ended
        }

        override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) {
            state = state == .possible ? .failed : .cancelled
        }

        override func reset() {
            // A parent scroll view can also fail us before touchesEnded.
            if state == .cancelled { active?.endScrub() } else { active?.cancelScrub() }
            active = nil
            super.reset()
        }
    }
}

/// Outgoing and neighboring pages need the track but no scrubbing gestures,
/// playback observers, or exemption regions. The clock survives unloading.
private struct ParkedReelTrack: View {
    let fraction: Double

    var body: some View {
        GeometryReader { geo in
            Capsule().fill(.white.opacity(0.3))
                .overlay(alignment: .leading) {
                    Capsule().fill(.white).frame(width: max(3, geo.size.width * fraction))
                }
        }
        .frame(height: 3)
    }
}

/// Only the fill needs playback ticks. Keep gesture recognition and the
/// accessibility label outside its update path.
private struct VideoProgressFill: View {
    let video: VideoPlayback
    let width: CGFloat
    let minimum: CGFloat

    var body: some View {
        // Keep layout fixed as playback advances. Only the filled path changes.
        ProgressCapsule(length: max(minimum, width * video.fraction))
            .fill(.white)
            .frame(width: width)
    }

    private struct ProgressCapsule: Shape {
        let length: CGFloat
        func path(in rect: CGRect) -> Path {
            Capsule().path(in: CGRect(x: rect.minX, y: rect.minY,
                                      width: min(rect.width, length), height: rect.height))
        }
    }
}

/// The line across the bottom of the picture. A hairline while you watch; it swells into a
/// grabbable capsule the moment you touch it, and stays anchored to the video's bottom edge.
enum ReelControlLayout {
    static let actionHeight: CGFloat = 44
    static let actionPillHeight: CGFloat = 38
    static let gap: CGFloat = 8
    static let trackSpace: CGFloat = 34
    static var trackOffset: CGFloat { gap + actionHeight + trackSpace / 2 }
}

private struct VideoScrubBar: View {
    let video: VideoPlayback
    let zoneHeight: CGFloat

    private var barHeight: CGFloat { video.scrubbing ? 12 : 3 }

    var body: some View {
        GeometryReader { geo in
            let width = max(1, geo.size.width)
            ZStack(alignment: .leading) {
                Capsule().fill(.white.opacity(0.3)).frame(height: barHeight)
                VideoProgressFill(video: video, width: width, minimum: barHeight)
                    .frame(height: barHeight)
                if video.scrubbing {
                    let x = width * min(1, max(0, video.current / max(0.01, video.duration)))
                    Circle().fill(.white).frame(width: 23, height: 23)
                        .shadow(radius: 3).offset(x: min(width - 23, max(0, x - 11.5)))
                    Text(timeLabel(video.current)).font(.headline.monospacedDigit())
                        .foregroundStyle(.white).frame(width: 88, height: 36)
                        .background(.black.opacity(0.85), in: Capsule())
                        .offset(x: max(0, min(width - 88, x - 44)), y: -40)
                        .allowsHitTesting(false)
                }
            }
            .frame(width: width, height: zoneHeight)
            .overlay { ScrubSurface(video: video) }
            .transaction { $0.animation = nil }
        }
        .frame(height: zoneHeight)
        // Scrubbing is a horizontal drag of its own: swipe-back stays out of this strip.
        .swipeToPopExempt()
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Scrub")
        .accessibilityValue("\(timeLabel(Double(video.elapsedSecond))) of \(timeLabel(video.duration))")
        .accessibilityAdjustableAction { direction in
            let step = max(video.duration / 20, 1)
            video.seek(to: video.current + (direction == .increment ? step : -step))
        }
    }
}

/// The embedded post keeps its expand button. Fullscreen and Reels share the compact controls.
private struct InlineVideoControlBar: View {
    let video: VideoPlayback
    let onFullScreen: () -> Void
    private let slot: CGFloat = 48

    var body: some View {
        HStack(spacing: 0) {
            Button {
                video.togglePlayback()
            } label: {
                Image(systemName: video.playing ? "pause.fill" : "play.fill")
                    .font(.system(size: 20))
                    .frame(width: slot, height: 44)
                    .contentShape(.rect)
            }
            .accessibilityLabel(video.playing ? "Pause" : "Play")

            VideoRemainingTime(video: video)
                .padding(.leading, 11)
            Spacer(minLength: 8)

            Button {
                video.cycleSpeed()
            } label: {
                Text(speedLabel)
                    .font(.system(size: 20, weight: .bold).monospacedDigit())
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
                    .frame(height: 44)
                    .padding(.horizontal, 6)
                    .contentShape(.rect)
            }
            .padding(.trailing, 8)
            .accessibilityLabel("Playback speed, \(speedLabel)")

            if video.hasCaptions {
                icon(video.captionsOn ? "captions.bubble.fill" : "captions.bubble",
                     slot: slot, label: !video.hasCaptions ? "Subtitles unavailable"
                        : (video.captionsOn ? "Turn captions off" : "Turn captions on")) {
                    video.toggleCaptions()
                }
                .disabled(!video.hasCaptions)
                .foregroundStyle(.white.opacity(video.hasCaptions ? 1 : 0.45))
                .accessibilityIdentifier("video-subtitles")
            }

            icon(video.muted ? "speaker.slash" : "speaker.wave.2",
                 slot: slot, label: video.muted ? "Unmute" : "Mute") { video.toggleMuted() }

            icon("arrow.down.left.and.arrow.up.right", slot: slot, label: "Full screen", action: onFullScreen)
        }
        .padding(.leading, 8)
        .padding(.trailing, 10)
        .foregroundStyle(.white)
        .buttonStyle(.plain)
        .opacity(video.scrubbing ? 0.38 : 1)
        .animation(.easeOut(duration: 0.14), value: video.scrubbing)
        .frame(maxWidth: .infinity)
        .frame(height: MinimalVideoPlayer.barHeight)
        .background(.black)
    }

    private func icon(_ system: String, slot: CGFloat, label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: system)
                .font(.system(size: 20, weight: .medium))
                .frame(width: slot, height: 44)
                .contentShape(.rect)
        }
        .accessibilityLabel(label)
    }

    private var speedLabel: String {
        let value = video.speed
        return (value == value.rounded() ? String(Int(value)) : String(format: "%g", value)) + "x"
    }
}

/// Only the clock observes the countdown, so a tick does not rebuild the buttons.
private struct VideoRemainingTime: View {
    let video: VideoPlayback

    var body: some View {
        let label = timeLabel(Double(video.remainingSeconds))
        Text("-\(label)")
            .font(.system(size: 14).monospacedDigit())
            .foregroundStyle(.white.opacity(0.62))
            .lineLimit(1)
            .minimumScaleFactor(0.7)
            .opacity(video.scrubbing ? 0 : 1)
            .accessibilityLabel("\(label) remaining")
    }
}

/// Transform the picture and poster together. Tap zones, controls and swipe distances
/// always use the unscaled viewport.
private struct ZoomableVideoPicture<Picture: View, Touches: View>: View {
    let video: VideoPlayback
    let aspect: CGFloat
    let motion: MediaDismissal?
    let topInset: CGFloat
    @ViewBuilder let picture: () -> Picture
    @ViewBuilder let touches: () -> Touches

    @State private var zoom = MediaZoom()
    @State private var pinching = false

    var body: some View {
        GeometryReader { geo in
            let size = geo.size
            let visible = zoom.panned(by: .zero, in: size, aspect: aspect)
            picture()
                .frame(width: size.width, height: size.height)
                .scaleEffect(visible.scale)
                .offset(visible.offset)
                .frame(width: size.width, height: size.height)
                .clipped()
                .scaleEffect(motion?.scale ?? 1)
                .offset(motion?.offset ?? .zero)
                .background(motion == nil ? Color.black : Color.clear)
                .overlay {
                    touches()
                        .modifier(MediaZoomGestures(zoom: $zoom, pinching: $pinching, size: size, aspect: aspect))
                        .overlay {
                            if motion == nil && (zoom.ownsDrag(pinching: pinching)) {
                                Color.clear.swipeToPopExempt().allowsHitTesting(false)
                            }
                        }
                }
                .modifier(VideoSpeedZones(video: video, reel: motion != nil,
                                          top: motion == nil ? 0 : 64, bottom: ReelControlLayout.trackSpace))
                .overlay(alignment: .top) {
                    if zoom.scale > 1 && !pinching {
                        Button {
                            withAnimation(.snappy(duration: 0.2)) { zoom = MediaZoom() }
                        } label: {
                            Text(String(format: "%.1f×", Double(zoom.scale)))
                                .font(.caption.bold().monospacedDigit())
                                .foregroundStyle(.white)
                                .padding(.horizontal, 12).padding(.vertical, 7)
                                .background(.black.opacity(0.65), in: .capsule)
                                .frame(minWidth: 44, minHeight: 44)
                                .contentShape(.rect)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Reset video zoom")
                        .padding(.top, max(8, topInset))
                    }
                }
                .onChange(of: size) { zoom = MediaZoom() }
        }
        .onChange(of: zoom.ownsDrag(pinching: pinching)) { _, active in
            video.zoomed = active
            if active { motion?.cancel() }
        }
        .onDisappear {
            zoom = MediaZoom()
            pinching = false
            video.zoomed = false
        }
    }

}

/// Only a stationary press on a side of the picture can claim a speed drag.
private struct VideoSpeedZones: ViewModifier {
    let video: VideoPlayback
    var reel = false
    var supportsClean = false
    var top: CGFloat = 0
    var bottom: CGFloat = 0

    func body(content: Content) -> some View {
        content
            .overlay {
                // Two side zones with a gap between them, so the middle of the picture
                // keeps its taps free. They don't take hits themselves — the hold lives
                // on the screen's controller — so a tap can still pause.
                GeometryReader { geo in
                    let width = geo.size.width * (reel ? 0.25 : 0.4)
                    HStack(spacing: 0) {
                        HoldSpeedZone(video: video, reel: reel, supportsClean: supportsClean).frame(width: width)
                        if supportsClean {
                            HoldSpeedZone(video: video, reel: reel, center: true, supportsClean: true)
                        } else {
                            Spacer(minLength: 0)
                        }
                        HoldSpeedZone(video: video, reel: reel, supportsClean: supportsClean).frame(width: width)
                    }
                    .padding(.top, top)
                    .padding(.bottom, bottom)
                }
                .allowsHitTesting(false)
            }
    }
}

/// Idle indicators only occupy the corners. The guide appears after the hold
/// wins, so regular paging, tapping and scrubbing have no speed affordance.
private struct ReelPlaybackIndicators: View {
    let video: VideoPlayback

    var body: some View {
        if video.boosting {
            VStack(spacing: 6) {
                Label(ReelSpeedHold.label(video.speed),
                      systemImage: video.boostLocked ? "lock.fill" : "forward.fill")
                    .font(.headline.monospacedDigit())
                Text(video.boostLocked ? "Release to lock" : "Drag down to choose speed")
                    .font(.caption.weight(.medium))
                if video.boostLocked {
                    HStack(spacing: 6) {
                        ForEach(ReelSpeedHold.choices, id: \.self) { rate in
                            Text(ReelSpeedHold.label(rate))
                                .font(.caption2.bold().monospacedDigit())
                                .foregroundStyle(rate == video.speed ? Color.black : Color.white)
                                .padding(.horizontal, 4).padding(.vertical, 3)
                                .background(rate == video.speed ? Color.white : .clear, in: Capsule())
                        }
                    }
                    .minimumScaleFactor(0.75).lineLimit(1)
                }
            }
            .foregroundStyle(.white)
            .padding(12)
            .background(.black.opacity(0.78), in: RoundedRectangle(cornerRadius: 18))
            .allowsHitTesting(false)
        } else if !video.scrubbing {
            HStack(spacing: 0) {
                if video.speed != 1 {
                    Button { video.setSpeed(1) } label: {
                        Text(ReelSpeedHold.label(video.speed))
                            .font(.caption.bold().monospacedDigit())
                            .padding(.horizontal, 10).frame(height: 30)
                            .background(.black.opacity(0.6), in: Capsule())
                            .frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
                    }
                    .accessibilityLabel("Reset playback speed to normal")
                    .accessibilityValue(ReelSpeedHold.label(video.speed))
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 14)
            .foregroundStyle(.white)
            .buttonStyle(.plain)
        }
    }
}

private struct HoldSpeedZone: View {
    let video: VideoPlayback
    let reel: Bool
    var center = false
    var supportsClean = false
    @State private var hiding = false
    @State private var hold: ReelSpeedHold?
    @State private var selection: Float?

    var body: some View {
        Color.clear
            .background(HoldPress { state, translation in
                switch state {
                case .began:
                    guard hold == nil, !video.zoomed, !video.scrubbing, !video.boosting else { return }
                    if supportsClean {
                        let choice = ReelHoldAction(rawValue: UserDefaults.standard.string(forKey: "reelHold") ?? "") ?? .center
                        if choice == .anywhere || (center && choice == .center) {
                            hiding = true
                            OnePostImages.shared.cleanPlayer = ObjectIdentifier(video)
                            return
                        }
                        if center && choice != .speed { return }
                    }
                    guard video.playing else { return }
                    hold = ReelSpeedHold(original: video.speed)
                    selection = nil
                    video.boosting = true
                    video.boostLocked = false
                    video.setSpeed(2)
                case .changed:
                    update(down: translation.height)
                case .ended:
                    finish(cancelled: false)
                case .cancelled, .failed:
                    finish(cancelled: true)
                default:
                    break
                }
            })
            .onDisappear { finish(cancelled: true) }
            .onChange(of: video.boosting) { if !video.boosting { finish(cancelled: true) } }
            .accessibilityHidden(true)
    }

    private func update(down: CGFloat) {
        guard let hold, video.boosting else { return }
        let next: Float? = reel ? hold.selection(down: down) : (down > 52 ? 2 : nil)
        guard next != selection else { return }
        selection = next
        video.boostLocked = next != nil
        video.setSpeed(next ?? 2)
        if reel { UISelectionFeedbackGenerator().selectionChanged() }
    }

    private func finish(cancelled: Bool) {
        if hiding {
            hiding = false
            if OnePostImages.shared.cleanPlayer == ObjectIdentifier(video) { OnePostImages.shared.cleanPlayer = nil }
        }
        guard let hold else { return }
        self.hold = nil
        let rate = hold.released(selection: selection, cancelled: cancelled || !video.boosting, inReel: reel)
        selection = nil
        video.boosting = false
        video.boostLocked = false
        video.setSpeed(rate)
    }
}

private func timeLabel(_ seconds: Double) -> String {
    guard seconds.isFinite, seconds >= 0 else { return "0:00" }
    let total = Int(seconds.rounded())
    let tail = total % 60
    return "\(total / 60):\(tail < 10 ? "0" : "")\(tail)"
}

/// Press and hold, as a UIKit long press on the screen's own controller view rather than a
/// gesture on the zone.
///
/// Two reasons. A long press's allowable movement only counts *before* the hold lands, which is
/// exactly the split this needs: a finger that moves off within 0.3s is a swipe and goes to the
/// swipes, while one that has held can then drag down to lock the speed. And sitting on the
/// controller keeps it out of SwiftUI's gesture bookkeeping, which inside Home's paging scroll
/// view never let a hold begin at all. It only answers touches that start inside its own zone,
/// and only while that zone is actually on screen.
private struct HoldPress: UIViewRepresentable {
    let onChange: (UIGestureRecognizer.State, CGSize) -> Void

    func makeUIView(context: Context) -> Probe {
        let probe = Probe()
        probe.isUserInteractionEnabled = false
        probe.onAttach = { [coordinator = context.coordinator] view in coordinator.install(from: view) }
        return probe
    }

    func updateUIView(_ view: Probe, context: Context) {
        context.coordinator.onChange = onChange
        context.coordinator.install(from: view)
    }

    func makeCoordinator() -> HoldPressCoordinator {
        HoldPressCoordinator(onChange: onChange)
    }

    static func dismantleUIView(_ view: Probe, coordinator: HoldPressCoordinator) {
        coordinator.remove()
    }

    /// Takes the zone's frame, and reports when it reaches a window — which is when there's a
    /// controller to install on.
    final class Probe: UIView {
        var onAttach: ((UIView) -> Void)?

        override func didMoveToWindow() {
            super.didMoveToWindow()
            if window != nil { onAttach?(self) }
        }
    }
}

@MainActor
final class HoldPressCoordinator: NSObject, UIGestureRecognizerDelegate {
    var onChange: (UIGestureRecognizer.State, CGSize) -> Void

    private weak var zone: UIView?
    private weak var press: UILongPressGestureRecognizer?
    private var start: CGPoint = .zero

    init(onChange: @escaping (UIGestureRecognizer.State, CGSize) -> Void) {
        self.onChange = onChange
    }

    func install(from probe: UIView) {
        zone = probe
        guard press == nil, probe.window != nil, let host = probe.gestureHost else { return }
        let recognizer = UILongPressGestureRecognizer(target: self, action: #selector(handle))
        recognizer.minimumPressDuration = 0.3
        // Further than this before the hold lands is a swipe, not a hold.
        recognizer.allowableMovement = 10
        recognizer.delegate = self
        recognizer.cancelsTouchesInView = false
        recognizer.delaysTouchesBegan = false
        recognizer.delaysTouchesEnded = false
        host.addGestureRecognizer(recognizer)
        press = recognizer
    }

    func remove() {
        if let press { press.view?.removeGestureRecognizer(press) }
        press = nil
    }

    @objc private func handle(_ recognizer: UILongPressGestureRecognizer) {
        let point = recognizer.location(in: nil)
        if recognizer.state == .began { start = point }
        onChange(recognizer.state, CGSize(width: point.x - start.x, height: point.y - start.y))
    }

    func gestureRecognizer(_ gesture: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        guard let zone, let window = zone.window else { return false }
        let frame = zone.convert(zone.bounds, to: nil)
        // A zone parked off screen — a pane you've swiped away from, a post above or below —
        // never answers.
        guard window.bounds.intersects(frame) else { return false }
        return frame.contains(touch.location(in: nil))
    }
}

private extension UIView {
    /// Where a gesture for this screen should live: the navigation stack's controller where
    /// there is one, otherwise the nearest controller (a full-screen cover), otherwise the window.
    var gestureHost: UIView? {
        if let controller = pushedController { return controller.view }
        var responder: UIResponder? = self
        while let current = responder {
            if let controller = current as? UIViewController { return controller.view }
            responder = current.next
        }
        return window
    }
}
