import SwiftUI

/// One stationary backdrop per presentation. Only the media moves; controls
/// fade where they are and the presenting screen shows through the cover.
struct MediaCover<Content: View>: View {
    @ViewBuilder let content: (MediaDismissal) -> Content
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var motion = MediaDismissal()

    var body: some View {
        ZStack {
            Color.black.opacity(motion.backdropOpacity).ignoresSafeArea()
            content(motion)
                .opacity(motion.closing ? 0 : 1)
        }
        .allowsHitTesting(!motion.closing)
        .presentationBackground(.clear)
        .interactiveDismissDisabled()
        .accessibilityAction(.escape) { motion.close() }
        .onChange(of: reduceMotion, initial: true) { motion.reduceMotion = reduceMotion }
        .onChange(of: motion.finished) {
            // The cover is now transparent. Don't run UIKit's slide-down
            // transition on top of the directional animation we just finished.
            var transaction = Transaction()
            transaction.disablesAnimations = true
            withTransaction(transaction) { dismiss() }
        }
    }
}

@MainActor @Observable
final class MediaDismissal {
    private(set) var offset: CGSize = .zero
    private(set) var closing = false
    private(set) var finished = false
    var reduceMotion = false

    private var progress: CGFloat { MediaSwipe.progress(offset) }
    var backdropOpacity: Double { closing ? 0 : 1 - progress }
    var controlsOpacity: Double { closing ? 0 : max(0, 1 - progress * 2.5) }
    var scale: CGFloat { reduceMotion ? 1 : 1 - progress * 0.12 }

    func track(_ delta: CGSize) {
        guard !closing else { return }
        offset = delta
    }

    func cancel() {
        guard !closing, offset != .zero else { return }
        withAnimation(reduceMotion ? nil : .snappy(duration: 0.22, extraBounce: 0)) {
            offset = .zero
        }
    }

    func close(along delta: CGSize = .zero) {
        guard !closing else { return }
        let target = reduceMotion ? offset : MediaSwipe.continuation(delta)
        withAnimation(.easeOut(duration: reduceMotion || delta == .zero ? 0.14 : 0.2),
                      completionCriteria: .removed) {
            closing = true
            offset = target
        } completion: {
            self.finished = true
        }
    }
}
