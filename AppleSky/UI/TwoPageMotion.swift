import SwiftUI

/// Only the underline observes the drag. Neither scrolling feed is rebuilt per frame.
@Observable final class TwoPageMotion {
    var progress: CGFloat?

    static func fraction(offset: CGFloat, width: CGFloat) -> CGFloat? {
        guard width > 0, width.isFinite, offset.isFinite else { return nil }
        return min(1, max(0, offset / width))
    }
}

struct TwoPageUnderline: View {
    let motion: TwoPageMotion
    let secondSelected: Bool
    var width: CGFloat? = nil
    @Environment(\.layoutDirection) private var direction

    var body: some View {
        GeometryReader { strip in
            let progress = motion.progress ?? (secondSelected ? 1 : 0)
            let shift = (progress - 0.5) * strip.size.width / 2
            Capsule().fill(.primary).frame(width: width ?? strip.size.width / 2, height: 3)
                .frame(maxWidth: .infinity)
                .offset(x: direction == .rightToLeft ? -shift : shift)
        }
        .frame(height: 3)
        .allowsHitTesting(false)
    }
}
