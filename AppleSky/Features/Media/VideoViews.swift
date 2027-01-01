import SwiftUI
import AVFoundation
import Photos
import AVKit

/// Feed cells may play together; a focused player (post detail / Flow) still takes the stage.
@MainActor
final class VideoPlaybackManager {
    static let shared: VideoPlaybackManager = {
        mixWithOtherAudio()
        return VideoPlaybackManager()
    }()

    // Feed cells know their URL. Skip AVFoundation queries for unrelated
    // streams when preloading or opening a post.
    private struct Preview {
        weak var player: AVPlayer?
        let url: URL?
        var parked = false
    }
    private var feedPlayers: [Preview] = []
    /// Full-screen / detail player — while set, feed cells stay paused.
    private weak var exclusive: AVPlayer?
    private weak var audioOwner: AVPlayer?
    private var deactivateAudio: (() -> Void)?
    private var pendingRelease: Task<Void, Never>?

    static func mixWithOtherAudio() {
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playback, mode: .moviePlayback, options: [.mixWithOthers])
    }

    func acquireAudio(for player: AVPlayer, activate: () throws -> Void,
                      deactivate: @escaping () -> Void) throws {
        guard exclusive === player, audioOwner !== player else { return }
        if pendingRelease != nil {
            pendingRelease?.cancel()
            pendingRelease = nil
        } else {
            try activate()
        }
        audioOwner = player
        deactivateAudio = deactivate
    }

    func releaseAudio(for player: AVPlayer, handingOff: Bool = false) {
        guard audioOwner === player else { return }
        if handingOff {
            player.isMuted = true
            audioOwner = nil
            // Give the new page one short window to claim the active session.
            // A photo, a cancelled transition or an exit must return audio.
            pendingRelease = Task { [weak self] in
                do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
                guard !Task.isCancelled else { return }
                self?.finishAudio()
            }
        } else {
            finishAudio()
        }
    }

    private func finishAudio() {
        pendingRelease?.cancel()
        pendingRelease = nil
        audioOwner = nil
        let release = deactivateAudio
        deactivateAudio = nil
        release?()
    }

    func isCurrent(_ player: AVPlayer) -> Bool { exclusive === player }

    /// A tapped preview already has an asset loading. Keep its metadata but
    /// give the next player independent time, quality, buffer and audio settings.
    func makeItem(for url: URL) -> AVPlayerItem {
        if let asset = previewAsset(for: url, includingParked: true) { return AVPlayerItem(asset: asset) }
        return AVPlayerItem(url: url)
    }

    func previewAsset(for url: URL, includingParked: Bool = false) -> AVURLAsset? {
        for entry in feedPlayers where (includingParked || !entry.parked) && (entry.url == nil || entry.url == url) {
            guard let preview = entry.player, let item = preview.currentItem, let asset = item.asset as? AVURLAsset,
                  asset.url == url, item.status != .failed, preview.status != .failed else { continue }
            return asset
        }
        return nil
    }

    /// Focused player (post detail, Flow, lightbox). Pauses every feed cell.
    func makeCurrent(_ player: AVPlayer, audibleReel: Bool = false) {
        // iOS can block setActive(false) for hundreds of milliseconds. Two
        // adjacent audible Reels use the same session, even if the outgoing
        // SwiftUI task detached first. Transfer ownership before its cleanup.
        if !audibleReel && pendingRelease != nil { finishAudio() }
        guard exclusive !== player else { return }
        if let exclusive {
            exclusive.pause()
            exclusive.isMuted = true
            if audibleReel && audioOwner === exclusive { audioOwner = player }
            else { releaseAudio(for: exclusive) }
        } else {
            for entry in feedPlayers where !entry.parked && entry.player !== player { entry.player?.pause() }
        }
        exclusive = player
    }

    /// Feed cell: play alongside other feed videos. Stays paused while an exclusive player owns the stage.
    func activate(_ player: AVPlayer, url: URL? = nil) {
        feedPlayers.removeAll { $0.player == nil || $0.player === player }
        feedPlayers.append(Preview(player: player, url: url))
        player.isMuted = true
        if exclusive == nil { player.playImmediately(atRate: 1) }
    }

    func resumeIfVisible(_ player: AVPlayer) {
        if exclusive == nil, feedPlayers.contains(where: { !$0.parked && $0.player === player }) { player.play() }
    }

    // Retain only a weak registration during the short reversal window.
    // Preloading can still see the buffered stream, but cannot restart it.
    func park(_ player: AVPlayer) {
        player.pause()
        if let index = feedPlayers.firstIndex(where: { $0.player === player }) {
            feedPlayers[index].parked = true
        }
    }

    func forgetPreview(_ player: AVPlayer) {
        feedPlayers.removeAll { $0.player == nil || $0.player === player }
    }

    func deactivate(_ player: AVPlayer, leavingReel: Bool = false) {
        player.pause()
        releaseAudio(for: player, handingOff: leavingReel)
        forgetPreview(player)
        if exclusive === player {
            exclusive = nil
            // During a handoff the next focused clip can claim playback
            // in this same turn. Don't briefly restart every preview.
            guard feedPlayers.count > 0 else { return }
            Task { @MainActor in
                guard self.exclusive == nil else { return }
                for entry in self.feedPlayers where !entry.parked { entry.player?.play() }
            }
        }
    }
}

extension EnvironmentValues {
    @Entry var feedPlaybackActive = true
}

// Observe playback changes in the overlays so buffering and first-frame
// updates don't rebuild the player surface or re-evaluate its startup task.
private struct FeedPlayBadge: View {
    let indicator: FeedPlaybackIndicator

    var body: some View {
        Image(systemName: "play.circle.fill")
            .font(.title)
            .foregroundStyle(.white.opacity(0.85))
            .shadow(radius: 4)
            .opacity(indicator.isPlaying ? 0 : 1)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }
}

private struct FeedPoster: View {
    let thumb: URL?
    let width: CGFloat
    let hasPlayer: Bool
    let frameReady: FrameReadiness

    var body: some View {
        ZStack {
            if let thumb, !hasPlayer || !frameReady.ready {
                CachedImage(url: thumb, targetWidth: width)
                    .transition(.asymmetric(insertion: .identity, removal: .opacity))
            }
        }
        .animation(.easeOut(duration: 0.15), value: frameReady.ready)
        .allowsHitTesting(false)
    }
}

/// Autoplaying, muted, looping HLS video for feed cells (AVPlayer = hardware decode).
///
/// Keep the poster mounted while the card enters the viewport and until
/// the layer has drawn a real frame. Quick flicks never start a stream.
///
/// Several feed videos may play at once. A play glyph sits on top whenever this one isn't
/// actually playing — before the first start, while paused off-screen, or while a focused
/// player (post detail / Flow) has the stage.
struct FeedVideoView: View {
    let item: PostMedia.Item
    let width: CGFloat
    let blurred: Bool
    var profileCard = false
    @Environment(\.feedPlaybackActive) private var playbackActive

    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.displayScale) private var displayScale
    @State private var preview = FeedVideoPreview()

    private var source: FeedVideoPreview.Source? {
        guard playbackActive, scenePhase == .active, !blurred, let url = item.playlistURL else { return nil }
        return .init(url: url, resolution: PreviewResolution.maximum(width: width, scale: displayScale, aspect: item.aspect),
                     profile: profileCard)
    }

    var body: some View {
        ZStack {
            if let player = preview.player {
                PlayerSurface(player: player) { view in
                    preview.frameReady.watch(view.playerLayer)
                }
                .id(ObjectIdentifier(player))
                .allowsHitTesting(false)
            }
            FeedPoster(thumb: item.thumbURL, width: width, hasPlayer: preview.player != nil, frameReady: preview.frameReady)
            FeedPlayBadge(indicator: preview.indicator)
        }
        .onScrollVisibilityChange(threshold: 0.01) { preview.setVisible($0) }
        .onChange(of: source, initial: true) { _, source in preview.configure(source) }
        .onDisappear { preview.stop() }
        .allowsHitTesting(false)
        .accessibilityLabel(item.alt ?? "Video")
    }
}

/// A scroll threshold crossing only changes the pending work. SwiftUI needs
/// to redraw the surface when a player attaches or leaves, not on every flick.
@MainActor @Observable
final class FeedVideoPreview {
    struct Source: Equatable {
        let url: URL
        let resolution: CGSize
        let profile: Bool
    }

    let frameReady = FrameReadiness()
    let indicator = FeedPlaybackIndicator()
    private(set) var player: AVPlayer?
    @ObservationIgnored private var source: Source?
    @ObservationIgnored private var visible = false
    @ObservationIgnored private var pending: Task<Void, Never>?
    @ObservationIgnored private var endObserver: NSObjectProtocol?

    func configure(_ next: Source?) {
        if let source, let next, source.url == next.url {
            if source.resolution != next.resolution { player?.currentItem?.preferredMaximumResolution = next.resolution }
            self.source = next
            return
        }
        release()
        source = next
        if visible { activate() }
    }

    func setVisible(_ value: Bool) {
        guard value != visible else { return }
        visible = value
        pending?.cancel()
        pending = nil
        if value {
            activate()
        } else if let player {
            VideoPlaybackManager.shared.park(player)
            // Allow quick reversals to reuse the paused stream.
            pending = Task { [weak self] in
                do { try await Task.sleep(for: .milliseconds(650)) } catch { return }
                guard !Task.isCancelled else { return }
                self?.release()
            }
        }
    }

    func stop() {
        release()
        visible = false
        source = nil
    }

    private func release() {
        pending?.cancel()
        pending = nil
        guard let player else { return }
        indicator.reset()
        if let endObserver { NotificationCenter.default.removeObserver(endObserver) }
        endObserver = nil
        if visible { VideoPlaybackManager.shared.deactivate(player) }
        else { VideoPlaybackManager.shared.forgetPreview(player) }
        player.replaceCurrentItem(with: nil)
        self.player = nil
        frameReady.reset()
    }

    private func activate() {
        guard let source else { return }
        if player != nil || VideoWarmup.shared.hasPlayer(for: source.url, asPreview: true) {
            start(source.url, resolution: source.resolution)
            return
        }
        pending = Task { [weak self] in
            // Coalesce a fleeting appearance without delaying a cold preview.
            await Task.yield()
            guard !Task.isCancelled, let self, visible, let current = self.source else { return }
            pending = nil
            start(current.url, resolution: current.resolution)
        }
    }

    private func start(_ url: URL, resolution: CGSize) {
        if player == nil {
            let warm = VideoWarmup.shared.takePlayer(for: url, asPreview: true)
            let item = warm?.currentItem ?? VideoPlaybackManager.shared.makeItem(for: url)
            // Apply preview limits before a cold player starts preparing the stream.
            item.preferredMaximumResolution = resolution
            item.preferredForwardBufferDuration = 3
            let p = warm ?? AVPlayer(playerItem: item)
            p.actionAtItemEnd = .none
            endObserver = NotificationCenter.default.addObserver(
                forName: AVPlayerItem.didPlayToEndTimeNotification,
                object: item, queue: .main
            ) { [weak p] _ in
                guard let p else { return }
                p.seek(to: .zero)
                MainActor.assumeIsolated { VideoPlaybackManager.shared.resumeIfVisible(p) }
            }
            player = p
            indicator.watch(p)
        }
        if let player { VideoPlaybackManager.shared.activate(player, url: url) }
    }
}

/// KVO can deliver nil old and new values for AVPlayer.TimeControlStatus.
/// Use notifications only as a signal. Read the current player on the main
/// actor so queued callbacks cannot restore stale state after a pause or reuse.
@MainActor
@Observable
final class FeedPlaybackIndicator {
    private(set) var isPlaying = false
    @ObservationIgnored private weak var player: AVPlayer?
    @ObservationIgnored private var observation: NSKeyValueObservation?

    func watch(_ player: AVPlayer) {
        self.player = player
        observation = player.observe(\.timeControlStatus, options: []) { [weak self] _, _ in
            Task { @MainActor [weak self] in self?.refresh() }
        }
        refresh()
    }

    func reset() {
        observation = nil
        player = nil
        refresh()
    }

    private func refresh() {
        let playing = player?.timeControlStatus == .playing
        if playing != isPlaying { isPlaying = playing }
    }
}

/// Whether an AVPlayerLayer has drawn its first frame yet — KVO on `isReadyForDisplay`,
/// which is the only signal that means "there is a picture on screen now".
@MainActor
@Observable
final class FrameReadiness {
    private(set) var ready = false
    private weak var layer: AVPlayerLayer?
    private var observation: NSKeyValueObservation?

    func reset() {
        observation = nil
        layer = nil
        ready = false
    }

    /// Watches `layer`, switching over when a different one arrives (the full-screen
    /// stage takes the player onto its own layer, and that one starts out not-ready).
    func watch(_ layer: AVPlayerLayer) {
        guard self.layer !== layer else { return }
        self.layer = layer
        observation = nil
        observation = layer.observe(\.isReadyForDisplay, options: [.new]) { [weak self] layer, change in
            guard let ready = change.newValue else { return }
            let identity = ObjectIdentifier(layer)
            Task { @MainActor [weak self] in
                guard let self, let current = self.layer, ObjectIdentifier(current) == identity else { return }
                if self.ready != ready { self.ready = ready }
            }
        }
        let initial = layer.isReadyForDisplay
        if ready != initial { ready = initial }
    }
}

/// Present the tapped slot and its gallery atomically, including on the first tap.
struct LightboxSelection: Identifiable {
    let id = UUID()
    let media: PostMedia
    var index: Int

    let post: PostView?
    init(_ media: PostMedia, start: Int, post: PostView? = nil) {
        self.post = post
        self.media = media
        index = media.items.indices.contains(start) ? start : 0
    }

    var current: PostMedia.Item? {
        media.items.indices.contains(index) ? media.items[index] : nil
    }
}

/// Full-screen media pager with pinch-zoom images, video with controls, and save-to-Photos.
/// Edge-to-edge — no nav/toolbar bars covering the picture. Swipe any direction to leave
/// when the image isn't zoomed; while zoomed, drags pan the picture instead.
struct MediaLightbox: View {
    @State private var selection: LightboxSelection
    let post: PostView?
    private var media: PostMedia { selection.media }
    @State private var savedVideo = false
    @State private var savingPhotos = Set<Int>()
    @State private var savedPhotos = Set<Int>()
    private var saved: Bool { media.isVideo ? savedVideo : savedPhotos.contains(selection.index) }
    private var saving: Bool { savingVideo || savingPhotos.contains(selection.index) }

    init(_ selection: LightboxSelection, post: PostView? = nil) {
        _selection = State(initialValue: selection)
        self.post = post ?? selection.post
    }

    @Environment(Router.self) private var router
    @State private var savingVideo = false
    @State private var saveError: String?
    /// A zoomed-in image keeps its drags for panning, not for closing.
    @State private var zoomed = false
    /// Chrome (close / save) hides while zoomed so nothing covers the picture.
    @State private var showChrome = true
    @GestureState private var dragging = false

    var body: some View {
        MediaCover { motion in
            ZStack {
                if let item = selection.current, item.isVideo, let url = item.playlistURL {
                    FullscreenVideo(url: url, aspect: item.aspect, poster: item.thumbURL,
                                    post: post, motion: motion)
                } else {
                    // Only the picture extends behind the notch and home indicator.
                    GeometryReader { geo in
                        photos(size: geo.size)
                            .frame(width: geo.size.width, height: geo.size.height)
                            .scaleEffect(motion.scale)
                            .offset(motion.offset)
                    }
                    .ignoresSafeArea(.container)
                }
                if showChrome && !zoomed {
                    chrome(motion: motion)
                        .opacity(motion.controlsOpacity)
                        .transition(.opacity)
                }
                if let saveError {
                    Text(saveError)
                        .font(.caption)
                        .foregroundStyle(.white)
                        .padding(10)
                        .background(.black.opacity(0.7), in: RoundedRectangle(cornerRadius: 10))
                        .padding(.bottom, media.isVideo ? ReelControlLayout.trackSpace + 60 : 80)
                        .frame(maxHeight: .infinity, alignment: .bottom)
                        .opacity(motion.controlsOpacity)
                }
            }
            .contentShape(Rectangle())
            .simultaneousGesture(dismissDrag(motion), isEnabled: !media.isVideo && !zoomed)
            .onChange(of: dragging) { if !dragging { motion.cancel() } }
            .onChange(of: zoomed) { if zoomed { motion.cancel() } }
            .onChange(of: selection.index) {
                saveError = nil
                zoomed = false
                motion.cancel()
            }
        }
        .statusBarHidden(!showChrome || zoomed)
        .preferredColorScheme(.dark)
    }

    @ViewBuilder
    private func photos(size: CGSize) -> some View {
        // A single photo has no pager to rubber-band against a sideways exit.
        if media.items.count == 1, let item = media.items.first {
            photo(item, size: size)
        } else {
            TabView(selection: $selection.index) {
                ForEach(media.items.enumerated(), id: \.offset) { i, item in
                    photo(item, size: size).tag(i)
                }
            }
            .tabViewStyle(.page(indexDisplayMode: .never))
            .scrollDisabled(zoomed)
        }
    }

    private func photo(_ item: PostMedia.Item, size: CGSize) -> some View {
        ZoomableImage(url: item.fullURL ?? item.thumbURL, containerSize: size, aspect: item.aspect, gif: item.isGIF,
                      onZoomChange: { zooming in
                          zoomed = zooming
                          if !zooming { withAnimation(.snappy(duration: 0.2)) { showChrome = true } }
                      },
                      onTap: { withAnimation(.snappy(duration: 0.2)) { showChrome.toggle() } })
    }

    /// Close and Save float over the picture — never a solid bar that covers it.
    private func chrome(motion: MediaDismissal) -> some View {
        VStack {
            HStack {
                Button { motion.close() } label: {
                    Image(systemName: "xmark")
                        .font(.body.weight(.semibold))
                        .foregroundStyle(.white)
                        .frame(width: 44, height: 44)
                        .background(.ultraThinMaterial, in: Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Close")
                Spacer()
                if media.items.count > 1 {
                    Text("\(selection.index + 1) / \(media.items.count)")
                        .font(.subheadline.monospacedDigit().weight(.medium))
                        .padding(.horizontal, 12).padding(.vertical, 7)
                        .background(.ultraThinMaterial, in: Capsule())
                        .accessibilityLabel("Image \(selection.index + 1) of \(media.items.count)")
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 16)

            Spacer()

            if let post, !media.isVideo {
                MediaCreditPill(post: post, slot: selection.index, overMedia: true) { source in
                    motion.close()
                    router.open(source)
                }
                .padding(.horizontal, 16)
            }
            Button {
                guard let item = selection.current else { return }
                saveError = nil
                if item.isVideo {
                    Task { await saveVideo(item) }
                } else {
                    let index = selection.index
                    guard savingPhotos.insert(index).inserted else { return }
                    Task { await savePhoto(item, index: index) }
                }
            } label: {
                if saving {
                    ProgressView()
                        .tint(.white)
                        .frame(width: 44, height: 44)
                } else {
                    Label(saved ? "Saved" : "Save",
                          systemImage: saved ? "checkmark" : "square.and.arrow.down")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 10)
                        .background(.ultraThinMaterial, in: Capsule())
                }
            }
            .buttonStyle(.plain)
            .frame(minHeight: 44)
            .disabled(saved || saving)
            .padding(.bottom, media.isVideo ? ReelControlLayout.trackSpace + 8 : 24)
        }
    }

    /// Swipe to leave when not zoomed. One image: any direction. Several: keep horizontal
    /// swipes for paging, and dismiss on a clearly vertical (or diagonal) flick.
    private func dismissDrag(_ motion: MediaDismissal) -> some Gesture {
        DragGesture(minimumDistance: 12, coordinateSpace: .global)
            .updating($dragging) { _, active, _ in active = true }
            .onChanged { value in
                guard MediaSwipe.photoCanDrag(value.translation, count: media.items.count, zoomed: zoomed) else {
                    motion.cancel()
                    return
                }
                motion.track(value.translation)
            }
            .onEnded { value in
                if MediaSwipe.photoCanDrag(value.translation, count: media.items.count, zoomed: zoomed),
                   MediaSwipe.closesPhoto(value.translation, predicted: value.predictedEndTranslation) {
                    motion.close(along: value.translation)
                } else {
                    motion.cancel()
                }
            }
    }

    private func savePhoto(_ item: PostMedia.Item, index: Int) async {
        defer { savingPhotos.remove(index) }
        do {
            guard let url = item.fullURL ?? item.thumbURL else { throw MediaSave.SaveError.noImage }
            let (data, _) = try await URLSession.shared.data(from: url)
            guard let image = UIImage(data: data) else { throw MediaSave.SaveError.noImage }
            try await MediaSave.save(image: image)
            savedPhotos.insert(index)
        } catch {
            guard selection.index == index else { return }
            if case MediaSave.SaveError.photos = error {
                saveError = "Allow AppleSky to add photos in Settings."
            } else {
                saveError = "Couldn’t save this image."
            }
        }
    }

    /// Bluesky serves video as HLS, which Photos won't take directly — export the stream to a
    /// local MP4 first. Some streams refuse export; say so rather than failing silently.
    private func saveVideo(_ item: PostMedia.Item) async {
        guard let url = item.playlistURL else { return }
        savingVideo = true
        defer { savingVideo = false }

        let asset = AVURLAsset(url: url)
        let out = FileManager.default.temporaryDirectory
            .appendingPathComponent("applesky-save-\(UUID().uuidString).mp4")
        guard let export = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetHighestQuality) else {
            saveError = "This video can't be saved."
            return
        }
        do {
            try await export.export(to: out, as: AVFileType.mp4)
            try await PHPhotoLibrary.shared().performChanges {
                PHAssetChangeRequest.creationRequestForAssetFromVideo(atFileURL: out)
            }
            if selection.current == item { savedVideo = true }
        } catch {
            if selection.current == item { saveError = "Couldn't save this video." }
        }
        try? FileManager.default.removeItem(at: out)
    }
}

/// Pinch to zoom, drag to pan while zoomed, double-tap to toggle. The picture is laid out
/// edge-to-edge in the container (aspect-fit, no letterbox chrome on top of it); zooming
/// scales the image itself so it can spill past the screen and be panned.
struct ZoomableImage: View {
    let url: URL?
    let containerSize: CGSize
    let aspect: CGFloat
    var gif = false
    var onZoomChange: (Bool) -> Void = { _ in }
    var onTap: () -> Void = {}

    @State private var zoom = MediaZoom()
    @State private var pinching = false

    var body: some View {
        Group {
            if gif, let url {
                AnimatedGIF(url: url, width: max(containerSize.width, containerSize.height), inScroll: false)
            } else {
                CachedImage(url: url, targetWidth: max(containerSize.width, containerSize.height) * 2,
                            contentMode: .fit, showsPlaceholder: false)
            }
        }
            .frame(width: containerSize.width, height: containerSize.height)
            .scaleEffect(zoom.scale)
            .offset(zoom.offset)
            .frame(width: containerSize.width, height: containerSize.height)
            .modifier(MediaZoomGestures(zoom: $zoom, pinching: $pinching, size: containerSize, aspect: aspect))
            .onTapGesture(count: 2) {
                withAnimation(.snappy(duration: 0.22)) {
                    zoom = zoom.scale > 1 ? MediaZoom() : MediaZoom(scale: 2.5)
                }
            }
            .onTapGesture(count: 1, perform: onTap)
            .onChange(of: zoom.ownsDrag(pinching: pinching)) { _, active in onZoomChange(active) }
            .onChange(of: url) { reset() }
            .onChange(of: containerSize) { reset() }
    }

    private func reset() {
        zoom = MediaZoom()
        pinching = false
    }
}

extension Array {
    subscript(safe i: Int) -> Element? { indices.contains(i) ? self[i] : nil }
}
