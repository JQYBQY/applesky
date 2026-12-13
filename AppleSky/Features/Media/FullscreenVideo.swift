import SwiftUI

/// The first video can borrow the post's player, so fullscreen keeps the
/// playhead, pause state and speed. Subsequent profile videos have their own
/// player and never replace the item belonging to the post underneath.
struct FullscreenVideo: View {
    let url: URL
    let aspect: Double
    let poster: URL?
    let post: PostView?
    let motion: MediaDismissal
    var original: VideoPlayback? = nil
    var onAdvance: (PostMedia.Item) -> Void = { _ in }

    @Environment(\.profileVideos) private var profileVideos
    @State private var owned: VideoPlayback?
    @State private var advanced: PostView?
    @State private var request: UUID?
    @State private var endNotice = false

    private var current: PostView? { advanced ?? post }
    private var canAdvance: Bool { profileVideos != nil && current != nil }

    var body: some View {
        ZStack {
            if let player = owned ?? original {
                stage(player)
            }
            if request != nil && !motion.closing {
                ProgressView().tint(.white).allowsHitTesting(false)
            } else if endNotice && !motion.closing {
                Text("No more videos here")
                    .font(.subheadline.weight(.medium))
                    .padding(.horizontal, 16).padding(.vertical, 10)
                    .background(.ultraThinMaterial, in: Capsule())
                    .allowsHitTesting(false)
            }
        }
        .environment(\.colorScheme, .dark)
        .onAppear {
            if original == nil, owned == nil { play(url) }
        }
        .onChange(of: VideoMute.shared.muted) { _, muted in owned?.setMuted(muted) }
        .task(id: request) { await loadNext() }
        .task(id: endNotice) {
            guard endNotice else { return }
            try? await Task.sleep(for: .seconds(1.4))
            if !Task.isCancelled { endNotice = false }
        }
        .onDisappear {
            owned?.teardown()
            if owned != nil, let original, original.playing { original.play() }
        }
    }

    private func stage(_ player: VideoPlayback) -> some View {
        let item = advanced.flatMap { PostMedia.from($0)?.items.first }
        let ratio: Double = item?.aspect ?? aspect
        let thumbnail: URL? = advanced == nil ? poster : item?.thumbURL
        let swipe: (() -> Void)? = canAdvance ? { advance() } : nil
        return VideoStage(video: player, aspect: min(2.5, max(0.4, ratio)),
                          fillsHeight: true, bottomInset: 0, isFullScreen: true,
                          onFullScreen: { motion.close() }, post: current, posterURL: thumbnail,
                          onSwipeUp: swipe, motion: motion)
            .id(current?.uri ?? url.absoluteString)
            .transition(.asymmetric(insertion: .move(edge: .bottom), removal: .opacity))
    }

    private func loadNext() async {
        guard let request, let profileVideos, let uri = current?.uri else { return }
        let next = await profileVideos.next(uri)
        guard !Task.isCancelled, !motion.closing, request == self.request else { return }
        self.request = nil
        guard let next, let item = PostMedia.from(next)?.items.first, let url = item.playlistURL else {
            endNotice = true
            return
        }
        onAdvance(item)
        withAnimation(.snappy(duration: 0.24)) {
            advanced = next
            play(url)
        }
    }

    private func advance() {
        guard request == nil else { return }
        endNotice = false
        request = UUID()
    }

    private func play(_ url: URL) {
        let player = VideoPlayback()
        player.load(url: url, autoplay: true)
        owned?.teardown()
        owned = player
    }
}

/// Only the picture handles swipes. The scrubber and control bar stay outside
/// the gesture area. A hold that has already entered 2× owns its whole drag.
struct FullscreenVideoTouches: View {
    let video: VideoPlayback
    let post: PostView?
    let exit: () -> Void
    let onSwipeUp: (() -> Void)?
    let motion: MediaDismissal?
    @GestureState private var dragging = false
    @State private var reservedDrag = false

    var body: some View {
        HStack(spacing: 0) {
            skipZone(.backward)
            Color.clear
                .contentShape(Rectangle())
                .onTapGesture { togglePlayback() }
                .doubleTapToLike(post, enabled: post != nil)
            skipZone(.forward)
        }
        .environment(\.layoutDirection, .leftToRight)
        .simultaneousGesture(
            DragGesture(minimumDistance: 14, coordinateSpace: .global)
                .updating($dragging) { _, active, _ in active = true }
                .onChanged { value in
                    if video.scrubbing || video.boosting { reservedDrag = true }
                    guard let motion else { return }
                    if !reservedDrag, VideoSwipe.direction(value.translation, hasNextSource: onSwipeUp != nil) == .exit {
                        motion.track(value.translation)
                    } else {
                        motion.cancel()
                    }
                }
                .onEnded { value in
                    defer { reservedDrag = false }
                    guard !reservedDrag, !video.scrubbing, !video.boosting else {
                        motion?.cancel()
                        return
                    }
                    switch VideoSwipe.action(translation: value.translation, predicted: value.predictedEndTranslation,
                                             hasNextSource: onSwipeUp != nil, inFlow: motion == nil) {
                    case .exit:
                        if let motion {
                            motion.close(along: value.translation)
                        } else {
                            exit()
                        }
                    case .next:
                        motion?.cancel()
                        onSwipeUp?()
                    case nil:
                        motion?.cancel()
                    }
                }
        )
        .onChange(of: dragging) {
            if !dragging {
                reservedDrag = false
                motion?.cancel()
            }
        }
    }

    private func togglePlayback() {
        guard !video.scrubbing, !video.boosting else { return }
        video.togglePlayback()
    }

    private func skipZone(_ direction: VideoSkip) -> some View {
        VideoSkipZone(video: video, direction: direction, togglePlayback: togglePlayback)
    }
}

private struct VideoSkipZone: View {
    let video: VideoPlayback
    let direction: VideoSkip
    let togglePlayback: () -> Void
    @State private var pulse: UUID?

    var body: some View {
        Color.clear
            .contentShape(Rectangle())
            .gesture(TapGesture(count: 2).exclusively(before: TapGesture()).onEnded { tap in
                switch tap {
                case .first: skip()
                case .second: togglePlayback()
                }
            })
            .overlay {
                if pulse != nil {
                    Image(systemName: direction == .backward ? "gobackward.10" : "goforward.10")
                        .font(.system(size: 30, weight: .semibold))
                        .foregroundStyle(.white)
                        .padding(16)
                        .background(.black.opacity(0.55), in: Circle())
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }
            .task(id: pulse) {
                guard pulse != nil else { return }
                try? await Task.sleep(for: .milliseconds(500))
                if !Task.isCancelled { withAnimation(.easeOut(duration: 0.15)) { pulse = nil } }
            }
            .accessibilityElement()
            .accessibilityLabel(direction == .backward ? "Rewind 10 seconds" : "Forward 10 seconds")
            .accessibilityAddTraits(.isButton)
            .accessibilityAction { skip() }
    }

    private func skip() {
        guard !video.scrubbing, !video.boosting,
              let target = direction.target(from: video.current, duration: video.duration) else { return }
        video.seek(to: target)
        pulse = UUID()
    }
}
