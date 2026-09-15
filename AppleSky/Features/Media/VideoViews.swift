import SwiftUI
import AVFoundation
import Photos
import AVKit

/// Keeps at most one feed video playing (parity with artsky's videoPlaybackManager).
@MainActor
final class VideoPlaybackManager {
    static let shared = VideoPlaybackManager()
    private weak var current: AVPlayer?

    /// Silences whatever was playing and takes the slot, without touching this player's own
    /// volume or rate — the full player sets those itself.
    func makeCurrent(_ player: AVPlayer) {
        if current !== player { current?.pause() }
        current = player
    }

    func activate(_ player: AVPlayer) {
        makeCurrent(player)
        player.isMuted = true
        player.play()
    }

    func deactivate(_ player: AVPlayer) {
        player.pause()
        if current === player { current = nil }
    }
}

/// Autoplaying, muted, looping HLS video for feed cells (AVPlayer = hardware decode).
///
/// The cell asks `VideoWarmup` for a player the moment it exists, so the stream head is
/// often buffered before the cell is on screen; and whatever the buffering state, the
/// poster frame stays on top until the player layer has actually drawn its first frame —
/// the layer never gets the chance to flash black.
struct FeedVideoView: View {
    let item: PostMedia.Item
    let width: CGFloat
    let blurred: Bool

    @State private var player: AVPlayer?
    @State private var onScreen = false
    @State private var frameReady = FrameReadiness()

    var body: some View {
        ZStack {
            if let player {
                PlayerSurface(player: player) { layer in
                    frameReady.watch(layer)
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
                .foregroundStyle(.white.opacity(player == nil ? 0.85 : 0))
                .shadow(radius: 4)
        }
        .onAppear {
            // Instantiation is the earliest "this video is coming" signal there is.
            if let url = item.playlistURL { VideoWarmup.shared.warm(url) }
        }
        .onScrollVisibilityChange(threshold: 0.7) { visible in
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
            player = nil
        }
        .accessibilityLabel(item.alt ?? "Video")
    }

    private func start() {
        guard let url = item.playlistURL else { return }
        if player == nil {
            let p = VideoWarmup.shared.takePlayer(for: url) ?? AVPlayer(url: url)
            p.actionAtItemEnd = .none
            NotificationCenter.default.addObserver(forName: AVPlayerItem.didPlayToEndTimeNotification,
                                                   object: p.currentItem, queue: .main) { [weak p] _ in
                p?.seek(to: .zero)
                p?.play()
            }
            player = p
        }
        if let player { VideoPlaybackManager.shared.activate(player) }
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
struct MediaLightbox: View {
    let media: PostMedia
    var startIndex: Int = 0
    @Environment(\.dismiss) private var dismiss
    @State private var index = 0
    @State private var saved = false
    @State private var savingVideo = false
    @State private var saveError: String?
    /// Vertical travel of the swipe to close.
    @State private var dismissDrag: CGFloat = 0
    /// A zoomed-in image keeps its drags for panning, not for closing.
    @State private var zoomed = false

    var body: some View {
        NavigationStack {
            ZStack {
                // The black thins out as you drag, so the post shows through on the way out.
                Color.black
                    .opacity(1 - min(abs(dismissDrag) / 500, 0.7))
                    .ignoresSafeArea()

                TabView(selection: $index) {
                    ForEach(Array(media.items.enumerated()), id: \.offset) { i, item in
                        Group {
                            if item.isVideo, let url = item.playlistURL {
                                // Same player as the post detail and one-post mode: scrub,
                                // speed, mute, PiP, full screen — never the bare AVKit one.
                                MinimalVideoPlayer(url: url, aspect: item.aspect,
                                                   autoplay: i == index,
                                                   posterURL: item.thumbURL)
                            } else {
                                ZoomableImage(url: item.fullURL ?? item.thumbURL) { zoomed = $0 }
                            }
                        }
                        .tag(i)
                    }
                }
                .tabViewStyle(.page)
                .offset(y: dismissDrag)
                .simultaneousGesture(dismissGesture)
            }
            .containerBackground(.clear, for: .navigation)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close", systemImage: "xmark") { dismiss() }
                }
                // Down at the bottom, under the thumb, rather than up in the corner.
                ToolbarItem(placement: .bottomBar) {
                    Button {
                        Task { await saveCurrent() }
                    } label: {
                        if savingVideo {
                            ProgressView()
                        } else {
                            Label(saved ? "Saved" : "Save",
                                  systemImage: saved ? "checkmark" : "square.and.arrow.down")
                                .labelStyle(.titleAndIcon)
                        }
                    }
                    .disabled(saved || savingVideo)
                }
            }
            .onAppear { index = startIndex }
            .onChange(of: index) { saved = false; saveError = nil; zoomed = false }
            .overlay(alignment: .bottom) {
                if let saveError {
                    Text(saveError)
                        .font(.caption)
                        .foregroundStyle(.white)
                        .padding(10)
                        .background(.black.opacity(0.7), in: RoundedRectangle(cornerRadius: 10))
                        .padding(.bottom, 60)
                }
            }
        }
        // Clear, so dragging the media away reveals the post it came from.
        .presentationBackground(.clear)
        .preferredColorScheme(.dark)
    }

    /// Swipe up or down to close, the way Photos does: the media follows the finger, and a
    /// long enough drag — or a quick flick — lets it go. A zoomed-in image keeps its drags for
    /// looking around.
    private var dismissGesture: some Gesture {
        DragGesture(minimumDistance: 24)
            .onChanged { value in
                guard !zoomed, abs(value.translation.height) > abs(value.translation.width) else { return }
                dismissDrag = value.translation.height
            }
            .onEnded { value in
                guard dismissDrag != 0 else { return }
                let fling = value.predictedEndLocation.y - value.location.y
                if abs(dismissDrag) > 120 || abs(fling) > 220 {
                    dismiss()
                } else {
                    withAnimation(.spring(response: 0.3, dampingFraction: 0.86)) { dismissDrag = 0 }
                }
            }
    }

    private func saveCurrent() async {
        guard let item = media.items[safe: index] else { return }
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
            saved = true
        } catch {
            saveError = "Couldn't save this video."
        }
        try? FileManager.default.removeItem(at: out)
    }
}

struct ZoomableImage: View {
    let url: URL?
    /// Tells the lightbox when the image is zoomed, so it doesn't close on a pan.
    var onZoomChange: (Bool) -> Void = { _ in }
    @State private var zoom: CGFloat = 1
    @State private var steadyZoom: CGFloat = 1

    var body: some View {
        GeometryReader { geo in
            CachedImage(url: url, targetWidth: geo.size.width * 2, contentMode: .fit)
                .scaleEffect(zoom)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .gesture(
                    MagnifyGesture()
                        .onChanged { v in zoom = max(1, steadyZoom * v.magnification) }
                        .onEnded { _ in steadyZoom = zoom }
                )
                .onTapGesture(count: 2) {
                    withAnimation(.snappy) { zoom = zoom > 1 ? 1 : 2.5; steadyZoom = zoom }
                }
                .onChange(of: zoom > 1) { _, isZoomed in onZoomChange(isZoomed) }
        }
    }
}

extension Array {
    subscript(safe i: Int) -> Element? { indices.contains(i) ? self[i] : nil }
}
