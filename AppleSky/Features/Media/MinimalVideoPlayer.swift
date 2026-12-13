import UIKit
import SwiftUI
import AVKit
import CoreImage

/// A UIView whose backing layer *is* an `AVPlayerLayer` — the surface the video draws on.
final class PlayerLayerView: UIView {
    override class var layerClass: AnyClass { AVPlayerLayer.self }
    var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }
}

struct PlayerSurface: UIViewRepresentable {
    let player: AVPlayer
    var gravity: AVLayerVideoGravity = .resizeAspect
    var clearLetterbox = false
    /// Called once the surface exists so frame capture can hold onto it.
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
        view.playerLayer.videoGravity = gravity
    }
}

/// Owns the AVPlayer and everything the controls read. A reference type on purpose: the
/// periodic time observer is a long-lived closure, and writing playback state back into a
/// view struct's `@State` from there does not reliably drive the UI.
@MainActor
@Observable
final class VideoPlayback {
    let player = AVPlayer()

    private(set) var current: Double = 0
    private(set) var duration: Double = 0
    /// Intent, *not* `timeControlStatus`. The button must not flip to "play" every time the
    /// player dips into `.waitingToPlayAtSpecifiedRate` mid-stream.
    private(set) var playing = false
    private(set) var pausedByUser = false
    private(set) var muted = VideoMute.shared.muted
    private(set) var speed: Float = 1
    /// True from the moment a finger lands on the scrub bar until it lifts.
    private(set) var scrubbing = false

    /// What tapping the speed label walks through, in order.
    static let speeds: [Float] = [1, 1.25, 1.5, 2]

    /// True from the moment a finger lands on a hold-to-speed zone until it lifts. The
    /// full-screen drag-to-close stands down while this is set, so the downward drag that
    /// locks the speed in never turns into a dismissal.
    var boosting = false
    /// The hold has been dragged far enough that 2× will stick when the finger lifts.
    var boostLocked = false
    /// When false, reaching the end calls `onEnded` instead of looping — Flow autoscroll.
    var loops = true
    /// Fired once when playback reaches the end and `loops` is false.
    var onEnded: (() -> Void)?

    private var timeObserver: Any?
    private var endObserver: NSObjectProtocol?
    /// On-screen surface for frame capture. HLS playlists usually won't decode through
    /// `AVAssetImageGenerator`, so we snapshot this view instead.
    private weak var surfaceView: PlayerLayerView?
    /// Pixel-buffer tap for frame capture when the layer snapshot comes up empty.
    private var videoOutput: AVPlayerItemVideoOutput?
    private var resumeAfterScrub = false
    /// Latest requested scrub position plus how exact it has to be. Only one seek is ever in
    /// flight; the rest coalesce into this, which is what keeps dragging fluid (QA1820).
    private var pendingSeek: (time: CMTime, tolerance: CMTime)?
    private var seekInFlight = false
    /// Free replay already used for a short clip when `loops` is false (Flow autoscroll).
    private var shortClipReplayed = false

    /// Subtitle tracks the HLS playlist carries. Bluesky publishes uploaded WebVTT captions
    /// as renditions in the stream, so AVFoundation surfaces them and we don't parse anything.
    private(set) var captionOptions: [AVMediaSelectionOption] = []
    private(set) var captionsOn = false
    var hasCaptions: Bool { !captionOptions.isEmpty }

    var fraction: Double { duration > 0 ? min(max(current / duration, 0), 1) : 0 }
    var remaining: Double { max(duration - current, 0) }

    func load(url: URL, autoplay: Bool) {
        if (player.currentItem?.asset as? AVURLAsset)?.url != url {
            let item = AVPlayerItem(url: url)
            current = 0
            duration = 0
            shortClipReplayed = false
            removeObservers()
            player.replaceCurrentItem(with: item)
            muted = VideoMute.shared.muted
            player.isMuted = muted
            player.actionAtItemEnd = .none
            player.preventsDisplaySleepDuringVideoPlayback = true

            captionOptions = []
            captionsOn = false
            attachVideoOutput(to: item)

            // The scrub bar and the time label need a duration before the first frame plays.
            Task { [weak self] in
                guard let seconds = try? await item.asset.load(.duration).seconds,
                      seconds.isFinite, seconds > 0 else { return }
                guard let self, player.currentItem === item, duration == 0 else { return }
                duration = seconds
            }

            Task { [weak self] in
                guard let group = try? await item.asset.loadMediaSelectionGroup(for: .legible) else { return }
                guard let self, player.currentItem === item else { return }
                // "Forced" subtitles are burned-in translations of on-screen text, not captions.
                captionOptions = group.options.filter {
                    !$0.hasMediaCharacteristic(.containsOnlyForcedSubtitles)
                }
                captionsOn = item.currentMediaSelection.selectedMediaOption(in: group) != nil
            }
        }
        // Always: `teardown()` pulls the observers when the view goes away, and the view can
        // come back with the same URL — without this the clock freezes while the video plays.
        addObservers()
        if autoplay && !pausedByUser { play() }
    }

    /// Turns the first available caption track on or off.
    func toggleCaptions() {
        guard let item = player.currentItem else { return }
        Task {
            guard let group = try? await item.asset.loadMediaSelectionGroup(for: .legible) else { return }
            if captionsOn {
                item.select(nil, in: group)
                captionsOn = false
            } else {
                // Prefer a track in the reader's own language, else whatever is first.
                let preferred = AVMediaSelectionGroup.mediaSelectionOptions(
                    from: captionOptions, filteredAndSortedAccordingToPreferredLanguages: Locale.preferredLanguages)
                guard let option = preferred.first ?? captionOptions.first else { return }
                item.select(option, in: group)
                captionsOn = true
            }
        }
    }

    private func attachVideoOutput(to item: AVPlayerItem) {
        if let existing = item.outputs.compactMap({ $0 as? AVPlayerItemVideoOutput }).first {
            videoOutput = existing
            return
        }
        let output = AVPlayerItemVideoOutput(pixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: Int(kCVPixelFormatType_32BGRA)
        ])
        item.add(output)
        videoOutput = output
    }

    private func addObservers() {
        guard let item = player.currentItem else { return }
        if endObserver == nil {
            endObserver = NotificationCenter.default.addObserver(
                forName: AVPlayerItem.didPlayToEndTimeNotification, object: item, queue: .main
            ) { [weak self] _ in
                // Hop explicitly — `assumeIsolated` traps if the callback isn't on MainActor.
                Task { @MainActor in
                    guard let self else { return }
                    if self.loops {
                        // Loop. `playing` is intent, so a video you paused at the end stays paused.
                        self.replayFromStart()
                    } else if self.duration > 0, self.duration < 4, !self.shortClipReplayed {
                        // Flow autoscroll: clips under 4s get one free replay before advancing.
                        self.shortClipReplayed = true
                        self.replayFromStart()
                    } else {
                        self.playing = false
                        self.onEnded?()
                    }
                }
            }
        }
        if timeObserver == nil {
            // 30 Hz: the fill has to slide, not step.
            timeObserver = player.addPeriodicTimeObserver(
                forInterval: CMTime(value: 1, timescale: 30), queue: .main
            ) { [weak self] time in
                Task { @MainActor in
                    guard let self else { return }
                    if !self.scrubbing, !self.seekInFlight, time.seconds.isFinite { self.current = time.seconds }
                    if let d = self.player.currentItem?.duration.seconds, d.isFinite, d > 0 {
                        self.duration = d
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
    }

    /// Keep the live player view so "Save frame" can snapshot what is on screen.
    func attachSurface(_ view: PlayerLayerView) {
        surfaceView = view
    }

    private func replayFromStart() {
        player.seek(to: .zero, toleranceBefore: .zero, toleranceAfter: .zero)
        current = 0
        if playing { player.playImmediately(atRate: speed) }
    }

    func play() {
        VideoPlaybackManager.shared.makeCurrent(player)
        player.isMuted = muted
        playing = true
        pausedByUser = false
        // Not `play()`: this starts on whatever is already buffered instead of waiting for
        // the player to decide it has enough.
        player.playImmediately(atRate: speed)
    }

    func pause() {
        player.pause()
        playing = false
        pausedByUser = true
    }

    func togglePlayback() { playing ? pause() : play() }

    // MARK: Scrubbing

    func beginScrub() {
        guard duration > 0, !scrubbing else { return }
        resumeAfterScrub = playing
        scrubbing = true
        player.pause()
    }

    /// Moves the playhead while the finger is down. Sloppy tolerances on purpose — an exact
    /// seek per touch event would drop to a slideshow of key frames.
    func scrub(to seconds: Double) {
        guard duration > 0 else { return }
        current = min(max(seconds, 0), duration)
        enqueueSeek(to: current, tolerance: CMTime(seconds: 0.2, preferredTimescale: 600))
    }

    func endScrub() {
        guard scrubbing else { return }
        scrubbing = false
        enqueueSeek(to: current, tolerance: .zero)
        if resumeAfterScrub { play() }
        resumeAfterScrub = false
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
        player.seek(to: next.time, toleranceBefore: next.tolerance, toleranceAfter: next.tolerance) { _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                seekInFlight = false
                drainSeeks()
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
        if playing { player.rate = value }
    }

    func toggleMuted() {
        setMuted(!muted)
        VideoMute.shared.muted = muted
        // Unmuting should be audible even with the ring switch off, like every video app.
        if !muted {
            try? AVAudioSession.sharedInstance().setCategory(.playback)
            try? AVAudioSession.sharedInstance().setActive(true)
        }
    }

    /// Applies mute without writing the app-wide setting — used when another video flipped it.
    func setMuted(_ value: Bool) {
        muted = value
        player.isMuted = value
    }

    /// The frame under the playhead, for "save this frame" in one-post mode.
    /// Prefer a live snapshot — Bluesky video is HLS, and exact `AVAssetImageGenerator`
    /// seeks usually fail on playlists.
    func currentFrame() async -> UIImage? {
        if let snap = snapshotSurface(), !isMostlyEmpty(snap) { return snap }
        if let buffer = pixelBufferFrame() { return buffer }
        return await generateFrameFromAsset()
    }

    private func snapshotSurface() -> UIImage? {
        guard let view = surfaceView else { return nil }
        let bounds = view.bounds
        guard bounds.width > 1, bounds.height > 1 else { return nil }
        let format = UIGraphicsImageRendererFormat()
        format.scale = view.window?.screen.scale ?? view.traitCollection.displayScale
        format.opaque = true
        let renderer = UIGraphicsImageRenderer(bounds: bounds, format: format)
        let image = renderer.image { _ in
            _ = view.drawHierarchy(in: bounds, afterScreenUpdates: true)
        }
        return image.size.width > 1 ? image : nil
    }

    /// Reject all-black snapshots (common when `drawHierarchy` can't sample AVPlayerLayer).
    private func isMostlyEmpty(_ image: UIImage) -> Bool {
        guard let cg = image.cgImage else { return true }
        let width = min(cg.width, 16)
        let height = min(cg.height, 16)
        guard width > 0, height > 0 else { return true }
        var data = [UInt8](repeating: 0, count: width * height * 4)
        guard let ctx = CGContext(data: &data, width: width, height: height, bitsPerComponent: 8,
                                  bytesPerRow: width * 4,
                                  space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return false }
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: width, height: height))
        var lit = 0
        for i in stride(from: 0, to: data.count, by: 4) {
            if Int(data[i]) + Int(data[i + 1]) + Int(data[i + 2]) > 24 { lit += 1 }
        }
        return lit < max(2, (width * height) / 20)
    }

    private func pixelBufferFrame() -> UIImage? {
        guard let item = player.currentItem else { return nil }
        if videoOutput == nil { attachVideoOutput(to: item) }
        guard let output = videoOutput else { return nil }
        let time = item.currentTime()
        // Host time: copy the buffer that is actually on screen right now.
        let host = CACurrentMediaTime()
        var display: CMTime = .zero
        guard let buffer = output.copyPixelBuffer(forItemTime: time, itemTimeForDisplay: &display)
                ?? output.copyPixelBuffer(forItemTime: output.itemTime(forHostTime: host),
                                          itemTimeForDisplay: &display)
        else { return nil }
        let ci = CIImage(cvPixelBuffer: buffer)
        let context = CIContext(options: nil)
        guard let cg = context.createCGImage(ci, from: ci.extent) else { return nil }
        return UIImage(cgImage: cg)
    }

    private func generateFrameFromAsset() async -> UIImage? {
        guard let item = player.currentItem else { return nil }
        let time = item.currentTime()
        guard time.isNumeric, !time.seconds.isNaN, time.seconds.isFinite else { return nil }
        let generator = AVAssetImageGenerator(asset: item.asset)
        generator.appliesPreferredTrackTransform = true
        // HLS rarely supports exact timestamps; give the generator a window, then any time.
        let slack = CMTime(seconds: 1, preferredTimescale: 600)
        generator.requestedTimeToleranceBefore = slack
        generator.requestedTimeToleranceAfter = slack
        if let cg = try? await generator.image(at: time).image {
            return UIImage(cgImage: cg)
        }
        generator.requestedTimeToleranceBefore = .positiveInfinity
        generator.requestedTimeToleranceAfter = .positiveInfinity
        guard let cg = try? await generator.image(at: time).image else { return nil }
        return UIImage(cgImage: cg)
    }

    func teardown() {
        removeObservers()
        scrubbing = false
        boosting = false
        boostLocked = false
        pendingSeek = nil
        shortClipReplayed = false
        surfaceView = nil
        videoOutput = nil
        VideoPlaybackManager.shared.deactivate(player)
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

    func bind(_ playback: VideoPlayback, url: URL, post: PostView?) {
        self.playback = playback
        self.url = url
        self.post = post
    }

    func unbind(_ playback: VideoPlayback) {
        guard self.playback === playback else { return }
        self.playback = nil
        self.url = nil
        self.post = nil
    }
}

/// Minimal video player: the picture, a scrub line flush with its bottom edge, and one black
/// bar of controls under it — play/pause, time remaining, speed, mute, full screen, Picture
/// in Picture. Used wherever a video is the thing you came to watch (post detail, one-post
/// mode); the masonry feed keeps its silent autoplaying thumbnails.
struct MinimalVideoPlayer: View {
    let url: URL
    let aspect: Double
    /// False while the post's media is still blurred — revealing it starts playback.
    var autoplay = true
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
    /// Full screen and Picture in Picture. Flow is already the whole screen, so there's
    /// nothing for them to do there.
    var showsStageControls = true

    /// When false, the player fires `onEnded` at the end instead of looping (Flow autoscroll).
    var loops = true
    var onEnded: (() -> Void)? = nil
    var exitFlow: (() -> Void)? = nil

    static let barHeight: CGFloat = 52

    @State private var video = VideoPlayback()
    @State private var inlineLayer: AVPlayerLayer?
    @State private var fullScreen = false

    private var clampedAspect: Double { max(0.4, min(aspect, 2.5)) }

    var body: some View {
        VideoStage(video: video, aspect: clampedAspect, fillsHeight: fillsHeight,
                   bottomInset: bottomInset, isFullScreen: false,
                   onFullScreen: exitFlow ?? { fullScreen = true }, showsStageControls: showsStageControls,
                   boostTopInset: boostTopInset, post: post, posterURL: posterURL,
                   onLayer: { inlineLayer = $0 })
        .task(id: url) { video.load(url: url, autoplay: autoplay) }
        .onAppear {
            video.loops = loops
            video.onEnded = onEnded
            ActiveVideo.shared.bind(video, url: url, post: post)
        }
        .onDisappear {
            guard !fullScreen else { return }
            ActiveVideo.shared.unbind(video)
            video.onEnded = nil
            video.teardown()
        }
        .onChange(of: loops) { _, value in
            video.loops = value
            video.onEnded = onEnded
        }
        .onChange(of: autoplay) { _, canPlay in
            if canPlay { video.play() } else { video.pause() }
        }
        .onChange(of: VideoMute.shared.muted) { _, muted in
            video.setMuted(muted)
        }
        .fullScreenCover(isPresented: $fullScreen) {
            MediaCover { motion in
                FullscreenVideo(url: url, aspect: clampedAspect, poster: posterURL, post: post,
                                motion: motion, original: video)
            }
        }
        .onChange(of: fullScreen) { _, on in
            // One AVPlayer only draws into one layer; hand it over and take it back.
            inlineLayer?.player = on ? nil : video.player
        }
    }
}

/// Picture + scrub line + control bar, stacked. Shared by the inline and full-screen
/// presentations. Fullscreen reserves the outer thirds for skipping. A hold
/// on either side runs at 2× in both presentations.
struct VideoStage: View {
    let video: VideoPlayback
    let aspect: Double
    let fillsHeight: Bool
    let bottomInset: CGFloat
    let isFullScreen: Bool
    let onFullScreen: () -> Void
    /// False in one-post mode, which drops full screen from the bar.
    var showsStageControls = true
    /// Clears one-post top chrome (safe area + feed button) when the player fills the page.
    var boostTopInset: CGFloat = 0
    /// The post this video belongs to, for double tap to like.
    var post: PostView? = nil
    /// Stands in over the picture until the player has drawn its first frame.
    var posterURL: URL? = nil
    var onSwipeUp: (() -> Void)? = nil
    var motion: MediaDismissal? = nil
    var onLayer: (AVPlayerLayer) -> Void = { _ in }

    @State private var frameReady = FrameReadiness()

    /// Tall enough to grab without looking, and it straddles the video's bottom edge so most
    /// of it lands on the black bar rather than stealing taps from the picture.
    private static let scrubZoneHeight: CGFloat = 28

    var body: some View {
        ZStack(alignment: .bottom) {
            VStack(spacing: 0) {
                picture
                VideoControlBar(video: video, isFullScreen: isFullScreen,
                                onFullScreen: onFullScreen,
                                showsStageControls: showsStageControls)
                    .opacity(motion?.controlsOpacity ?? 1)
                if bottomInset > 0 { Color.black.frame(height: bottomInset) }
            }
            VideoScrubBar(video: video, zoneHeight: Self.scrubZoneHeight)
                .padding(.bottom, MinimalVideoPlayer.barHeight + bottomInset
                         - Self.scrubZoneHeight / 2)
                .opacity(motion?.controlsOpacity ?? 1)
        }
        .overlay(alignment: .top) { boostChip }
    }

    @ViewBuilder
    private var picture: some View {
        let surface = PlayerSurface(player: video.player, clearLetterbox: isFullScreen) { view in
            frameReady.watch(view.playerLayer)
            video.attachSurface(view)
            onLayer(view.playerLayer)
        }
            .aspectRatio(aspect, contentMode: .fit)
            .overlay(alignment: .bottom) { scrubTime }
            .overlay { poster }

        if fillsHeight {
            // The letterbox belongs to the fullscreen gesture area too. Flow's
            // native vertical pager takes swipe-up and Home handles swipe-right.
            surface
                .scaleEffect(motion?.scale ?? 1)
                .offset(motion?.offset ?? .zero)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(isFullScreen ? Color.clear : Color.black)
                .overlay {
                    FullscreenVideoTouches(video: video, post: post, exit: onFullScreen,
                                           onSwipeUp: isFullScreen ? onSwipeUp : {}, motion: motion)
                }
                .modifier(VideoSpeedZones(video: video))
                .overlay { pauseChrome.opacity(motion?.controlsOpacity ?? 1) }
        } else {
            surface
                .modifier(VideoSpeedZones(video: video))
                .doubleTapToLike(post, enabled: post != nil)
                .onTapGesture {
                    guard !video.scrubbing, !video.boosting else { return }
                    video.togglePlayback()
                }
                .overlay { pauseChrome }
        }
    }

    /// The thumbnail, held over the picture until the layer has actually drawn a frame —
    /// buffering is invisible instead of a black rectangle. Also covers the layer swap
    /// when the full-screen stage takes the player over.
    @ViewBuilder
    private var poster: some View {
        if let posterURL {
            CachedImage(url: posterURL, targetWidth: 600, contentMode: .fit)
                .aspectRatio(aspect, contentMode: .fit)
                .opacity(frameReady.ready ? 0 : 1)
                .animation(.easeOut(duration: 0.12), value: frameReady.ready)
                .allowsHitTesting(false)
        }
    }

    /// Pause sits in the middle of the picture so it's obvious the video isn't running;
    /// mute sits under it, not under the finger that just tapped.
    @ViewBuilder
    private var pauseChrome: some View {
        if video.pausedByUser, !video.playing, !video.scrubbing {
            VStack(spacing: 16) {
                Image(systemName: "pause.fill")
                    .font(.system(size: 52, weight: .semibold))
                    .foregroundStyle(.white)
                    .shadow(color: .black.opacity(0.45), radius: 10)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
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
            }
        }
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

    /// While you drag, the elapsed / total pair floats over the picture — the bar's own time
    /// label steps aside for it.
    @ViewBuilder
    private var scrubTime: some View {
        GeometryReader { geo in
            Text("\(timeLabel(video.current)) / \(timeLabel(video.duration))")
                .font(.system(size: 20, weight: .semibold).monospacedDigit())
                .foregroundStyle(.white)
                .shadow(color: .black.opacity(0.4), radius: 6)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
                .padding(.bottom, min(96, geo.size.height / 2))
        }
        .allowsHitTesting(false)
        .opacity(video.scrubbing ? 1 : 0)
        .animation(.easeOut(duration: 0.12), value: video.scrubbing)
    }
}

/// The line across the bottom of the picture. A hairline while you watch; it swells into a
/// grabbable capsule the moment you touch it, and stays anchored to the video's bottom edge.
private struct VideoScrubBar: View {
    let video: VideoPlayback
    let zoneHeight: CGFloat

    private var barHeight: CGFloat { video.scrubbing ? 12 : 3 }

    var body: some View {
        GeometryReader { geo in
            VStack(spacing: 0) {
                ZStack(alignment: .leading) {
                    Capsule().fill(.white.opacity(0.3))
                    Capsule().fill(.white)
                        .frame(width: max(barHeight, geo.size.width * video.fraction))
                }
                .frame(height: barHeight)
                .frame(height: zoneHeight / 2, alignment: .bottom)
                Color.clear.frame(height: zoneHeight / 2)
            }
            .contentShape(.rect)
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        video.beginScrub()
                        video.scrub(to: value.location.x / geo.size.width * video.duration)
                    }
                    .onEnded { _ in video.endScrub() }
            )
            .animation(.snappy(duration: 0.14), value: video.scrubbing)
        }
        .frame(height: zoneHeight)
        // Scrubbing is a horizontal drag of its own: swipe-back stays out of this strip.
        .swipeToPopExempt()
        .accessibilityElement()
        .accessibilityLabel("Scrub")
        .accessibilityValue("\(timeLabel(video.current)) of \(timeLabel(video.duration))")
        .accessibilityAdjustableAction { direction in
            let step = max(video.duration / 20, 1)
            video.seek(to: video.current + (direction == .increment ? step : -step))
        }
    }
}

/// One black row under the picture: play/pause and time remaining on the left, speed / mute /
/// full screen on the right. Everything fades back while you scrub so the picture and
/// the floating clock have the stage.
private struct VideoControlBar: View {
    let video: VideoPlayback
    let isFullScreen: Bool
    let onFullScreen: () -> Void
    /// Full screen; off where the video already has the whole screen.
    var showsStageControls = true

    /// Every control on the right sits on this pitch, so the row never shifts under a
    /// finger when the speed label grows from "1x" to "1.25x".
    private static let slot: CGFloat = 48

    var body: some View {
        HStack(spacing: 0) {
            Button {
                video.togglePlayback()
            } label: {
                Image(systemName: video.playing ? "pause.fill" : "play.fill")
                    .font(.system(size: 20))
                    .frame(width: Self.slot, height: 44)
                    .contentShape(.rect)
            }
            .accessibilityLabel(video.playing ? "Pause" : "Play")

            Text("-\(timeLabel(video.remaining))")
                .font(.system(size: 14).monospacedDigit())
                .foregroundStyle(.white.opacity(0.62))
                .padding(.leading, 11)
                .opacity(video.scrubbing ? 0 : 1)
                .accessibilityLabel("\(timeLabel(video.remaining)) remaining")

            Spacer(minLength: 8)

            Button {
                video.cycleSpeed()
            } label: {
                Text(speedLabel)
                    .font(.system(size: 20, weight: .bold).monospacedDigit())
                    .frame(height: 44)
                    .padding(.horizontal, 6)
                    .contentShape(.rect)
            }
            .padding(.trailing, 8)
            .accessibilityLabel("Playback speed, \(speedLabel)")

            if video.hasCaptions {
                icon(video.captionsOn ? "captions.bubble.fill" : "captions.bubble",
                     label: video.captionsOn ? "Turn captions off" : "Turn captions on") {
                    video.toggleCaptions()
                }
            }

            icon(video.muted ? "speaker.slash" : "speaker.wave.2",
                 label: video.muted ? "Unmute" : "Mute") { video.toggleMuted() }

            if showsStageControls {
                // Full screen takes the right-hand corner, where a thumb finds it first.
                icon(isFullScreen ? "arrow.up.right.and.arrow.down.left"
                                  : "arrow.down.left.and.arrow.up.right",
                     label: isFullScreen ? "Exit full screen" : "Full screen", action: onFullScreen)
            }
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

    private func icon(_ system: String, label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: system)
                .font(.system(size: 20, weight: .medium))
                .frame(width: Self.slot, height: 44)
                .contentShape(.rect)
        }
        .accessibilityLabel(label)
    }

    private var speedLabel: String {
        let value = video.speed
        return (value == value.rounded() ? String(Int(value)) : String(format: "%g", value)) + "x"
    }
}

/// Both inline and fullscreen pictures support holding a side for 2×.
private struct VideoSpeedZones: ViewModifier {
    let video: VideoPlayback

    func body(content: Content) -> some View {
        content
            .overlay {
                // Two side zones with a gap between them, so the middle of the picture
                // keeps its taps free. They don't take hits themselves — the hold lives
                // on the screen's controller — so a tap can still pause.
                GeometryReader { geo in
                    HStack(spacing: geo.size.width * 0.2) {
                        HoldSpeedZone(video: video)
                            .frame(width: geo.size.width * 0.4)
                        HoldSpeedZone(video: video)
                            .frame(width: geo.size.width * 0.4)
                    }
                }
                .allowsHitTesting(false)
            }
    }
}

/// Press and hold this side of the picture to play at 2×. Keep holding and drag down:
/// past a thumb's worth of travel the speed is locked — release and it stays. Release
/// without the drag and the video drops back to whatever speed it was at.
private struct HoldSpeedZone: View {
    let video: VideoPlayback

    static let boost: Float = 2
    /// How far down the thumb has to travel while holding before the speed locks.
    static let lockDistance: CGFloat = 52

    @State private var active = false
    @State private var locked = false
    @State private var previousSpeed: Float = 1

    var body: some View {
        Color.clear
            // The hold lives on the screen's controller, answering only touches that start in
            // this zone — see `HoldPress` for why it isn't a SwiftUI gesture.
            .background(HoldPress { state, translation in
                switch state {
                case .began:
                    begin()
                case .changed:
                    if active {
                        locked = translation.height > Self.lockDistance
                        video.boostLocked = locked
                    }
                case .ended, .cancelled, .failed:
                    end()
                default:
                    break
                }
            })
            .accessibilityHidden(true)
    }

    private func begin() {
        guard !active, video.playing else { return }
        previousSpeed = video.speed
        locked = false
        active = true
        video.boosting = true
        video.boostLocked = false
        video.setSpeed(Self.boost)
    }

    private func end() {
        guard active else { return }
        active = false
        video.boosting = false
        video.boostLocked = false
        video.setSpeed(locked ? Self.boost : previousSpeed)
        locked = false
    }
}

private func timeLabel(_ seconds: Double) -> String {
    guard seconds.isFinite, seconds >= 0 else { return "0:00" }
    let total = Int(seconds.rounded())
    return String(format: "%d:%02d", total / 60, total % 60)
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
