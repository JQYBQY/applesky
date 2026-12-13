import Foundation

/// Geometry shared by the image viewer and the two fullscreen video entry points.
enum MediaSwipe {
    static func progress(_ delta: CGSize) -> CGFloat {
        min(1, hypot(delta.width, delta.height) / 280)
    }

    static func photoCanDrag(_ delta: CGSize, count: Int, zoomed: Bool) -> Bool {
        !zoomed && (count == 1 || abs(delta.width) <= abs(delta.height) + 8)
    }

    static func closesPhoto(_ delta: CGSize, predicted: CGSize) -> Bool {
        let distance = hypot(delta.width, delta.height)
        guard distance > 0 else { return false }
        // A fast reversal shouldn't count as a flick in the original direction.
        let projected = (delta.width * predicted.width + delta.height * predicted.height) / distance
        return distance > 120 || projected > 220
    }

    /// Keep moving on the release vector as the picture fades. Never default
    /// to a downward exit, even when the finger lifted with zero velocity.
    static func continuation(_ delta: CGSize) -> CGSize {
        let distance = hypot(delta.width, delta.height)
        guard distance > 0 else { return .zero }
        let scale = 1 + 220 / distance
        return CGSize(width: delta.width * scale, height: delta.height * scale)
    }
}
