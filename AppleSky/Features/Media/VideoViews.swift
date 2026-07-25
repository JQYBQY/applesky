import SwiftUI
import AVKit

/// Keeps at most one feed video playing (parity with artsky's videoPlaybackManager).
@MainActor
final class VideoPlaybackManager {
    static let shared = VideoPlaybackManager()
    private weak var current: AVPlayer?

    func activate(_ player: AVPlayer) {
        if current !== player { current?.pause() }
        current = player
        player.isMuted = true
        player.play()
    }

    func deactivate(_ player: AVPlayer) {
        player.pause()
        if current === player { current = nil }
    }
}

/// Autoplaying, muted, looping HLS video for feed cells (AVPlayer = hardware decode).
struct FeedVideoView: View {
    let item: PostMedia.Item
    let width: CGFloat
    let blurred: Bool

    @State private var player: AVPlayer?
    @State private var looper: Any?

    var body: some View {
        ZStack {
            if let thumb = item.thumbURL {
                CachedImage(url: thumb, targetWidth: width)
            }
            if let player {
                VideoPlayer(player: player)
                    .disabled(true) // taps go to the card; detail view has full controls
            }
            Image(systemName: "play.circle.fill")
                .font(.title)
                .foregroundStyle(.white.opacity(player == nil ? 0.85 : 0))
                .shadow(radius: 4)
        }
        .onScrollVisibilityChange(threshold: 0.7) { visible in
            if visible && !blurred {
                start()
            } else if let player {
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
            let p = AVPlayer(url: url)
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

/// Full-screen media pager with pinch-zoom images, video with controls, and save-to-Photos.
struct MediaLightbox: View {
    let media: PostMedia
    var startIndex: Int = 0
    @Environment(\.dismiss) private var dismiss
    @State private var index = 0
    @State private var saved = false

    var body: some View {
        NavigationStack {
            TabView(selection: $index) {
                ForEach(Array(media.items.enumerated()), id: \.offset) { i, item in
                    Group {
                        if item.isVideo, let url = item.playlistURL {
                            VideoPlayer(player: AVPlayer(url: url))
                        } else {
                            ZoomableImage(url: item.fullURL ?? item.thumbURL)
                        }
                    }
                    .tag(i)
                }
            }
            .tabViewStyle(.page)
            .background(.black)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close", systemImage: "xmark") { dismiss() }
                }
                if let current = media.items[safe: index], !current.isVideo {
                    ToolbarItem(placement: .primaryAction) {
                        Button(saved ? "Saved" : "Save", systemImage: saved ? "checkmark" : "square.and.arrow.down") {
                            Task { await saveCurrent() }
                        }
                        .disabled(saved)
                    }
                }
            }
            .onAppear { index = startIndex }
            .onChange(of: index) { saved = false }
        }
        .preferredColorScheme(.dark)
    }

    private func saveCurrent() async {
        guard let item = media.items[safe: index],
              let url = item.fullURL ?? item.thumbURL,
              let (data, _) = try? await URLSession.shared.data(from: url),
              let img = UIImage(data: data) else { return }
        UIImageWriteToSavedPhotosAlbum(img, nil, nil, nil)
        saved = true
    }
}

struct ZoomableImage: View {
    let url: URL?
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
        }
    }
}

extension Array {
    subscript(safe i: Int) -> Element? { indices.contains(i) ? self[i] : nil }
}
