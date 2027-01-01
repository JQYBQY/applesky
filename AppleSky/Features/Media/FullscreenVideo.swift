import SwiftUI

/// A single clip. Borrow the post's player when possible to preserve time, sound and speed.
struct FullscreenVideo: View {
    let url: URL
    let aspect: Double
    let poster: URL?
    let post: PostView?
    let motion: MediaDismissal
    var original: VideoPlayback? = nil
    var context: VideoContext = .fullscreen
    @Environment(Router.self) private var router
    @Environment(AppSettings.self) private var settings
    @Environment(\.scenePhase) private var scenePhase
    @State private var resumeAfterBackground = false
    @State private var owned: VideoPlayback?

    var body: some View {
        ZStack {
            if let player = original ?? owned {
                VideoStage(video: player, aspect: min(2.5, max(0.4, aspect)),
                           fillsHeight: true, bottomInset: 0, isFullScreen: true, context: context,
                           onFullScreen: { motion.close() }, post: post, posterURL: poster, motion: motion)
            }
        }
        .overlay(alignment: .topLeading) {
            // The lightbox supplies its own close button next to its save controls.
            if original != nil {
                Button { motion.close() } label: {
                    Image(systemName: "xmark")
                        .font(.body.weight(.semibold))
                        .foregroundStyle(.white)
                        .frame(width: 44, height: 44)
                        .background(.ultraThinMaterial, in: Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Exit full screen")
                .padding(16)
                .opacity(motion.controlsOpacity)
            }
        }
        .overlay(alignment: .top) {
            if let post, (original ?? owned)?.zoomed != true {
                MediaCreditPill(post: post, slot: 0, overMedia: true) { source in
                    motion.close()
                    router.open(source)
                }
                .padding(.horizontal, 72).padding(.top, 23)
                .opacity(motion.controlsOpacity)
            }
        }
        .environment(\.colorScheme, .dark)
        .onAppear {
            guard original == nil, owned == nil else { return }
            let player = VideoPlayback()
            player.load(url: url, autoplay: context.autoplay(preference: settings.videoAutoplay), post: post)
            owned = player
        }
        .onChange(of: scenePhase) { _, phase in
            guard let player = owned ?? original else { return }
            if phase == .active {
                if resumeAfterBackground { player.play() }
                resumeAfterBackground = false
            } else if player.playing {
                resumeAfterBackground = true
                player.pause()
            }
        }
        .onChange(of: VideoMute.shared.muted) { _, muted in owned?.setMuted(muted) }
        .onDisappear {
            owned?.teardown()
            owned = nil
        }
    }
}

/// Only the picture handles swipes. The scrubber and control bar stay outside
/// the gesture area. A hold that has already entered 2× owns its whole drag.
struct FullscreenVideoTouches: View {
    let video: VideoPlayback
    let post: PostView?
    let motion: MediaDismissal
    @GestureState private var dragging = false
    @State private var reservedDrag = false

    var body: some View {
        VideoPictureTaps(video: video, post: post)
            .simultaneousGesture(
                DragGesture(minimumDistance: 14, coordinateSpace: .global)
                    .updating($dragging) { _, active, _ in active = true }
                    .onChanged { value in
                        if video.scrubbing || video.boosting || video.zoomed { reservedDrag = true }
                        if !reservedDrag, VideoSwipe.tracks(value.translation) {
                            motion.track(value.translation)
                        } else {
                            motion.cancel()
                        }
                    }
                    .onEnded { value in
                        defer { reservedDrag = false }
                        guard !reservedDrag, !video.scrubbing, !video.boosting, !video.zoomed else {
                            motion.cancel()
                            return
                        }
                        if VideoSwipe.dismisses(value.translation, predicted: value.predictedEndTranslation) {
                            motion.close(along: value.translation)
                        } else {
                            motion.cancel()
                        }
                    },
                isEnabled: !video.zoomed
            )
            .onChange(of: dragging) {
                if !dragging {
                    reservedDrag = false
                    motion.cancel()
                }
            }
    }
}

/// Shared by Flow and fullscreen. Only standalone fullscreen adds a drag recognizer.
struct VideoPictureTaps: View {
    let video: VideoPlayback
    let post: PostView?
    var collapseCaption: (() -> Void)? = nil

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
    }

    private func togglePlayback() {
        guard !video.scrubbing, !video.boosting else { return }
        if let collapseCaption { collapseCaption(); return }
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
            .frame(width: 44)
            .contentShape(Rectangle())
            .gesture(TapGesture(count: 2).exclusively(before: TapGesture()).onEnded { tap in
                switch tap {
                case .first: skip()
                case .second: togglePlayback()
                }
            })
            .overlay(alignment: direction == .backward ? .leading : .trailing) {
                if pulse != nil {
                    Image(systemName: direction == .backward ? "gobackward.10" : "goforward.10")
                        .font(.system(size: 30, weight: .semibold))
                        .foregroundStyle(.white)
                        .padding(16)
                        .background(.black.opacity(0.55), in: Circle())
                        .fixedSize()
                        .padding(.horizontal, 12)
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
