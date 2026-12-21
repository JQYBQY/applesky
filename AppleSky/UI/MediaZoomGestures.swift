import SwiftUI
import UIKit

/// Keep both recognizers on a stationary viewport for the lifetime of the picture.
/// Swapping gesture branches mid-pinch can cancel the pinch and lose the zoom notification.
struct MediaZoomGestures: ViewModifier {
    @Binding var zoom: MediaZoom
    @Binding var pinching: Bool
    let size: CGSize
    let aspect: CGFloat
    var topInset: CGFloat = 0
    var enabled = true

    func body(content: Content) -> some View {
        content
            .contentShape(Rectangle())
            .gesture(MediaPinch(zoom: $zoom, pinching: $pinching, size: size,
                                aspect: aspect, topInset: topInset, enabled: enabled))
            .gesture(MediaPan(zoom: $zoom, size: size, aspect: aspect,
                              enabled: enabled && !pinching && zoom.scale > 1))
    }
}

/// While enlarged, own the whole drag even at the edge of the media. Feed scrolling,
/// album paging and interactive dismissal can start again on a fresh touch at 1×.
private struct MediaPan: UIGestureRecognizerRepresentable {
    @Binding var zoom: MediaZoom
    let size: CGSize
    let aspect: CGFloat
    let enabled: Bool

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        func gestureRecognizer(_ gesture: UIGestureRecognizer,
                               shouldBeRequiredToFailBy other: UIGestureRecognizer) -> Bool {
            guard let owner = gesture.view, let parent = other.view,
                  owner === parent || owner.isDescendant(of: parent) else { return false }
            return other is UIPanGestureRecognizer || other is UISwipeGestureRecognizer
        }
    }

    func makeCoordinator(converter: CoordinateSpaceConverter) -> Coordinator { Coordinator() }

    func makeUIGestureRecognizer(context: Context) -> UIPanGestureRecognizer {
        let pan = UIPanGestureRecognizer()
        pan.maximumNumberOfTouches = 1
        pan.delegate = context.coordinator
        pan.isEnabled = enabled
        return pan
    }

    func updateUIGestureRecognizer(_ pan: UIPanGestureRecognizer, context: Context) {
        if pan.isEnabled != enabled { pan.isEnabled = enabled }
    }

    func handleUIGestureRecognizerAction(_ pan: UIPanGestureRecognizer, context: Context) {
        guard enabled, pan.state == .began || pan.state == .changed || pan.state == .ended else { return }
        let delta = pan.translation(in: nil)
        pan.setTranslation(.zero, in: nil)
        zoom = zoom.panned(by: CGSize(width: delta.x, height: delta.y), in: size, aspect: aspect)
    }
}

/// Keep the point between both fingers under the pinch, including two-finger translation.
private struct MediaPinch: UIGestureRecognizerRepresentable {
    @Binding var zoom: MediaZoom
    @Binding var pinching: Bool
    let size: CGSize
    let aspect: CGFloat
    var topInset: CGFloat = 0
    var enabled = true

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                               shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer) -> Bool {
            otherGestureRecognizer is UIPanGestureRecognizer
        }

        var initial = MediaZoom()
        var anchor: CGPoint = .zero
    }

    func makeCoordinator(converter: CoordinateSpaceConverter) -> Coordinator { Coordinator() }

    func makeUIGestureRecognizer(context: Context) -> UIPinchGestureRecognizer {
        let pinch = UIPinchGestureRecognizer()
        pinch.delegate = context.coordinator
        pinch.isEnabled = enabled
        return pinch
    }

    func updateUIGestureRecognizer(_ pinch: UIPinchGestureRecognizer, context: Context) {
        if pinch.isEnabled != enabled { pinch.isEnabled = enabled }
    }

    func handleUIGestureRecognizerAction(_ pinch: UIPinchGestureRecognizer, context: Context) {
        let state = context.coordinator
        var point = context.converter.localLocation
        point.y -= topInset
        switch pinch.state {
        case .began:
            pinching = true
            state.initial = zoom
            state.anchor = point
            fallthrough
        case .changed:
            guard pinch.numberOfTouches == 2 else { return }
            zoom = state.initial.pinched(by: pinch.scale, from: state.anchor,
                                         to: point, in: size, aspect: aspect)
        case .ended, .cancelled, .failed:
            pinching = false
            if zoom.scale < 1.05 { zoom = MediaZoom() }
        default: break
        }
    }
}
