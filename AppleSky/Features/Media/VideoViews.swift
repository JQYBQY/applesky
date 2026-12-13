import SwiftUI
import AVFoundation
import Photos
import AVKit

/// Feed cells may play together; a focused player (post detail / Flow) still takes the stage.
@MainActor
final class VideoPlaybackManager {
    static let shared = VideoPlaybackManager()

    /// Soft references to muted feed cells currently allowed to play.
    private let feedPlayers = NSHashTable<AVPlayer>.weakObjects()
    /// Full-screen / detail player — while set, feed cells stay paused.
    private weak var exclusive: AVPlayer?

    /// Focused player (post detail, Flow, lightbox). Pauses every feed cell.
    func makeCurrent(_ player: AVPlayer) {
        for p in feedPlayers.allObjects where p !== player { p.pause() }
        if exclusive !== player { exclusive?.pause() }
        exclusive = player
    }

    /// Feed cell: play alongside other feed videos. Stays paused while an exclusive player owns the stage.
    func activate(_ player: AVPlayer) {
        feedPlayers.add(player)
        player.isMuted = true
        if exclusive == nil { player.play() }
    }

    func deactivate(_ player: AVPlayer) {
        player.pause()
        feedPlayers.remove(player)
        if exclusive === player {
            exclusive = nil
            // Detail closed — let on-screen feed cells pick back up.
            for p in feedPlayers.allObjects { p.play() }
        }
    }
}

/// Autoplaying, muted, looping HLS video for feed cells (AVPlayer = hardware decode).
///
/// The cell asks `VideoWarmup` for a player the moment it exists, so the stream head is
/// often buffered before the cell is on screen; and whatever the buffering state, the
/// poster frame stays on top until the player layer has actually drawn its first frame —
/// the layer never gets the chance to flash black.
///
/// Several feed videos may play at once. A play glyph sits on top whenever this one isn't
/// actually playing — before the first start, while paused off-screen, or while a focused
/// player (post detail / Flow) has the stage.
struct FeedVideoView: View {
    let item: PostMedia.Item
    let width: CGFloat
    let blurred: Bool

    @State private var player: AVPlayer?
    @State private var onScreen = false
    @State private var frameReady = FrameReadiness()
    @State private var isPlaying = false
    @State private var playObservation: NSKeyValueObservation?
    @State private var endObserver: NSObjectProtocol?

    var body: some View {
        ZStack {
            if let player {
                PlayerSurface(player: player) { view in
                    frameReady.watch(view.playerLayer)
                }
                .allowsHitTesting(false)
                // The poster stands in until the first real frame is on the layer. The
                // feed usually has this thumbnail decoded already, so the swap is
                // invisible rather than black-then-video.
                if let thumb = item.thumbURL {
                    CachedImage(url: thumb, targetWidth: width)
                        .opacity(frameReady.ready ? 0 : 1)
                        .animation(.easeOut(duration: 0.15), value: frameReady.ready)
                        .allowsHitTesting(false)
                }
            } else if let thumb = item.thumbURL {
                CachedImage(url: thumb, targetWidth: width)
            }
            Image(systemName: "play.circle.fill")
                .font(.title)
                .foregroundStyle(.white.opacity(0.85))
                .shadow(radius: 4)
                .opacity(isPlaying ? 0 : 1)
                .animation(.easeOut(duration: 0.15), value: isPlaying)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
        .onAppear {
            // Instantiation is the earliest "this video is coming" signal there is.
            if let url = item.playlistURL { VideoWarmup.shared.warm(url) }
        }
        // Start as soon as a meaningful slice is on screen — warm already ran on appear.
        .onScrollVisibilityChange(threshold: 0.25) { visible in
            onScreen = visible
            if visible && !blurred {
                start()
            } else if let player {
                VideoPlaybackManager.shared.deactivate(player)
            }
        }
        // Revealing sensitive media is the moment you asked to watch it — no second tap.
        .onChange(of: blurred) { _, isBlurred in
            if !isBlurred, onScreen {
                start()
            } else if isBlurred, let player {
                VideoPlaybackManager.shared.deactivate(player)
            }
        }
        .onDisappear {
            if let player { VideoPlaybackManager.shared.deactivate(player) }
            if let endObserver { NotificationCenter.default.removeObserver(endObserver) }
            endObserver = nil
            playObservation = nil
            player = nil
            isPlaying = false
        }
        // Playback is automatic; taps belong to the card (like / open / lightbox).
        .allowsHitTesting(false)
        .accessibilityLabel(item.alt ?? "Video")
    }

    private func start() {
        guard let url = item.playlistURL else { return }
        if player == nil {
            let p = VideoWarmup.shared.takePlayer(for: url) ?? AVPlayer(url: url)
            p.actionAtItemEnd = .none
            if let endObserver { NotificationCenter.default.removeObserver(endObserver) }
            endObserver = NotificationCenter.default.addObserver(
                forName: AVPlayerItem.didPlayToEndTimeNotification,
                object: p.currentItem, queue: .main
            ) { [weak p] _ in
                p?.seek(to: .zero)
                p?.play()
            }
            player = p
            watchPlaying(p)
        }
        if let player { VideoPlaybackManager.shared.activate(player) }
    }

    /// `timeControlStatus` is the truth for "is there motion on screen" — pause, exclusive
    /// takeover, and still-buffering before the first frame all keep the play glyph up.
    private func watchPlaying(_ player: AVPlayer) {
        playObservation = player.observe(\.timeControlStatus, options: [.new, .initial]) { p, _ in
            let playing = p.timeControlStatus == .playing
            Task { @MainActor in isPlaying = playing }
        }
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

    /// Watches `layer`, switching over when a different one arrives (the full-screen
    /// stage takes the player onto its own layer, and that one starts out not-ready).
    func watch(_ layer: AVPlayerLayer) {
        guard self.layer !== layer else { return }
        self.layer = layer
        observation = nil
        ready = layer.isReadyForDisplay
        observation = layer.observe(\.isReadyForDisplay, options: [.new, .initial]) { layer, _ in
            let ready = layer.isReadyForDisplay
            Task { @MainActor in self.ready = ready }
        }
    }
}

/// Full-screen media pager with pinch-zoom images, video with controls, and save-to-Photos.
/// Edge-to-edge — no nav/toolbar bars covering the picture. Swipe any direction to leave
/// when the image isn't zoomed; while zoomed, drags pan the picture instead.
struct MediaLightbox: View {
    let media: PostMedia
    var startIndex: Int = 0
    var post: PostView? = nil
    @State private var advancedVideo: PostMedia.Item?
    @Environment(\.dismiss) private var dismiss
    @State private var index = 0
    @State private var saved = false
    @State private var savingVideo = false
    @State private var saveError: String?
    /// A zoomed-in image keeps its drags for panning, not for closing.
    @State private var zoomed = false
    /// Chrome (close / save) hides while zoomed so nothing covers the picture.
    @State private var showChrome = true
    /// Interactive dismiss: how far the page has been dragged away.
    @State private var dragOffset: CGSize = .zero

    private var dismissProgress: CGFloat {
        let distance = hypot(dragOffset.width, dragOffset.height)
        return min(1, distance / 280)
    }

    var body: some View {
        GeometryReader { geo in
            ZStack {
                Color.black
                    .opacity(1 - dismissProgress * 0.85)
                    .ignoresSafeArea()

                if let item = media.items.first, item.isVideo, let url = item.playlistURL {
                    FullscreenVideo(url: url, aspect: item.aspect, poster: item.thumbURL,
                                    post: post, onAdvance: { next in
                                        advancedVideo = next
                                        saved = false
                                        saveError = nil
                                    }, exit: { dismiss() })
                } else {
                    TabView(selection: $index) {
                        ForEach(Array(media.items.enumerated()), id: \.offset) { i, item in
                            ZoomableImage(url: item.fullURL ?? item.thumbURL,
                                          containerSize: geo.size,
                                          onZoomChange: { zooming in
                                              zoomed = zooming
                                              if !zooming {
                                                  withAnimation(.snappy(duration: 0.2)) {
                                                      showChrome = true
                                                  }
                                              }
                                          },
                                          onTap: { withAnimation(.snappy(duration: 0.2)) {
                                              showChrome.toggle()
                                          } })
                                .tag(i)
                        }
                    }
                    .tabViewStyle(.page(indexDisplayMode: media.items.count > 1 ? .automatic : .never))
                    .scrollDisabled(zoomed)
                    .offset(dragOffset)
                    .scaleEffect(1 - dismissProgress * 0.12)
                }

                if showChrome && !zoomed {
                    chrome(safeTop: geo.safeAreaInsets.top,
                           safeBottom: geo.safeAreaInsets.bottom)
                        .transition(.opacity)
                }

                if let saveError {
                    Text(saveError)
                        .font(.caption)
                        .foregroundStyle(.white)
                        .padding(10)
                        .background(.black.opacity(0.7), in: RoundedRectangle(cornerRadius: 10))
                        .padding(.bottom, geo.safeAreaInsets.bottom + 24)
                        .frame(maxHeight: .infinity, alignment: .bottom)
                }
            }
            .frame(width: geo.size.width, height: geo.size.height)
        }
        .ignoresSafeArea(.container, edges: media.isVideo ? [] : .all)
        .statusBarHidden(!showChrome || zoomed)
        .simultaneousGesture(dismissDrag, isEnabled: !media.isVideo)
        .onAppear { index = startIndex }
        .onChange(of: index) {
            saved = false
            saveError = nil
            zoomed = false
            dragOffset = .zero
        }
        .preferredColorScheme(.dark)
    }

    /// Close and Save float over the picture — never a solid bar that covers it.
    private func chrome(safeTop: CGFloat, safeBottom: CGFloat) -> some View {
        VStack {
            HStack {
                Button { dismiss() } label: {
                    Image(systemName: "xmark")
                        .font(.body.weight(.semibold))
                        .foregroundStyle(.white)
                        .frame(width: 36, height: 36)
                        .background(.ultraThinMaterial, in: Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Close")
                Spacer()
            }
            .padding(.horizontal, 16)
            .padding(.top, safeTop + 8)

            Spacer()

            Button {
                Task { await saveCurrent() }
            } label: {
                if savingVideo {
                    ProgressView()
                        .tint(.white)
                        .frame(width: 36, height: 36)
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
            .disabled(saved || savingVideo)
            .padding(.bottom, safeBottom + (media.isVideo ? MinimalVideoPlayer.barHeight + 26 : 16))
        }
    }

    /// Swipe to leave when not zoomed. One image: any direction. Several: keep horizontal
    /// swipes for paging, and dismiss on a clearly vertical (or diagonal) flick.
    private var dismissDrag: some Gesture {
        DragGesture(minimumDistance: 12)
            .onChanged { value in
                guard !zoomed else { return }
                if media.items.count > 1,
                   abs(value.translation.width) > abs(value.translation.height) + 8 {
                    dragOffset = .zero
                    return
                }
                dragOffset = value.translation
            }
            .onEnded { value in
                guard !zoomed else { return }
                if media.items.count > 1,
                   abs(value.translation.width) > abs(value.translation.height) + 8 {
                    dragOffset = .zero
                    return
                }
                let distance = hypot(value.translation.width, value.translation.height)
                let projected = hypot(value.predictedEndTranslation.width,
                                      value.predictedEndTranslation.height)
                if distance > 120 || projected > 220 {
                    dismiss()
                } else {
                    withAnimation(.spring(response: 0.32, dampingFraction: 0.84)) {
                        dragOffset = .zero
                    }
                }
            }
    }

    private func saveCurrent() async {
        guard let item = advancedVideo ?? media.items[safe: index] else { return }
        saveError = nil
        if item.isVideo {
            await saveVideo(item)
        } else {
            guard let url = item.fullURL ?? item.thumbURL,
                  let (data, _) = try? await URLSession.shared.data(from: url),
                  let img = UIImage(data: data) else {
                saveError = "Couldn't download that image."
                return
            }
            UIImageWriteToSavedPhotosAlbum(img, nil, nil, nil)
            saved = true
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
            if (advancedVideo ?? media.items[safe: index]) == item { saved = true }
        } catch {
            if (advancedVideo ?? media.items[safe: index]) == item { saveError = "Couldn't save this video." }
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
    var onZoomChange: (Bool) -> Void = { _ in }
    var onTap: () -> Void = {}

    @State private var zoom: CGFloat = 1
    @State private var steadyZoom: CGFloat = 1
    @State private var offset: CGSize = .zero
    @State private var steadyOffset: CGSize = .zero
    /// True while a pinch is in progress, so a one-finger drag doesn't also pan.
    @State private var pinching = false

    private var isZoomed: Bool { zoom > 1.01 }

    var body: some View {
        let image = CachedImage(url: url, targetWidth: max(containerSize.width, containerSize.height) * 2,
                    contentMode: .fit, showsPlaceholder: false)
            .frame(width: containerSize.width, height: containerSize.height)
            .scaleEffect(zoom)
            .offset(offset)
            .contentShape(Rectangle())
            .gesture(magnifyGesture)
            .onTapGesture(count: 2, perform: toggleZoom)
            .onTapGesture(count: 1, perform: onTap)
            .onChange(of: isZoomed) { _, zoomed in onZoomChange(zoomed) }
            // Reset when the pager moves to another page (parent bumps identity via index).
            .onChange(of: url?.absoluteString) {
                zoom = 1
                steadyZoom = 1
                offset = .zero
                steadyOffset = .zero
            }

        // Pan only while zoomed — otherwise the drag steals horizontal swipes from the pager.
        if isZoomed {
            image.simultaneousGesture(panGesture)
        } else {
            image
        }
    }

    private var magnifyGesture: some Gesture {
        MagnifyGesture()
            .onChanged { value in
                pinching = true
                zoom = min(4, max(1, steadyZoom * value.magnification))
                offset = clamped(steadyOffset, zoom: zoom)
            }
            .onEnded { _ in
                pinching = false
                if zoom < 1.05 {
                    withAnimation(.snappy(duration: 0.2)) {
                        zoom = 1
                        offset = .zero
                    }
                    steadyZoom = 1
                    steadyOffset = .zero
                } else {
                    steadyZoom = zoom
                    steadyOffset = offset
                }
            }
    }

    private var panGesture: some Gesture {
        DragGesture(minimumDistance: 8)
            .onChanged { value in
                guard isZoomed, !pinching else { return }
                offset = clamped(CGSize(width: steadyOffset.width + value.translation.width,
                                        height: steadyOffset.height + value.translation.height),
                                 zoom: zoom)
            }
            .onEnded { _ in
                guard isZoomed else { return }
                steadyOffset = offset
            }
    }

    private func toggleZoom() {
        withAnimation(.snappy(duration: 0.22)) {
            if isZoomed {
                zoom = 1
                offset = .zero
            } else {
                zoom = 2.5
                offset = .zero
            }
            steadyZoom = zoom
            steadyOffset = offset
        }
    }

    /// Keeps the zoomed picture from being panned so far that empty black fills the screen.
    private func clamped(_ proposed: CGSize, zoom: CGFloat) -> CGSize {
        guard zoom > 1 else { return .zero }
        let maxX = (containerSize.width * (zoom - 1)) / 2
        let maxY = (containerSize.height * (zoom - 1)) / 2
        return CGSize(width: min(maxX, max(proposed.width, -maxX)),
                      height: min(maxY, max(proposed.height, -maxY)))
    }
}

extension Array {
    subscript(safe i: Int) -> Element? { indices.contains(i) ? self[i] : nil }
}
