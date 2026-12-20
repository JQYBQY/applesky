import SwiftUI
import UIKit

extension View {
    @ViewBuilder func feedPinch(_ item: PostMedia.Item, blurred: Bool, fit: Bool = false) -> some View {
        if !item.isVideo, !blurred, let url = item.fullURL ?? item.thumbURL {
            modifier(PhotoPinchSource(url: url, thumbnail: item.thumbURL, fit: fit))
        } else { self }
    }
}

struct PhotoPinchSource: ViewModifier {
    let url: URL
    var thumbnail: URL?
    var fit = false
    @State private var size = CGSize.zero

    func body(content: Content) -> some View {
        content
            .onGeometryChange(for: CGSize.self) { $0.size } action: { size = $0 }
            .gesture(FeedPhotoPinch(url: url, thumbnail: thumbnail ?? url, size: size, fit: fit))
    }
}

/// Lift the touched image above the masonry, carousels and tab bar. Only a
/// two-finger gesture creates the overlay or requests the higher resolution.
private struct FeedPhotoPinch: UIGestureRecognizerRepresentable {
    let url: URL
    let thumbnail: URL
    let size: CGSize
    let fit: Bool

    @MainActor final class Coordinator: NSObject {
        var shade: UIView?
        var picture: UIImageView?
        var start = CGPoint.zero
        var original = CGRect.zero
        var fetch: Task<Void, Never>?

        func finish(animated: Bool) {
            fetch?.cancel()
            fetch = nil
            guard let shade, let picture else { return }
            self.shade = nil
            self.picture = nil
            let frame = original
            UIView.animate(withDuration: animated && !UIAccessibility.isReduceMotionEnabled ? 0.22 : 0,
                           delay: 0, options: [.curveEaseOut, .beginFromCurrentState]) {
                picture.frame = frame
                shade.backgroundColor = .clear
            } completion: { _ in shade.removeFromSuperview() }
        }
    }

    func makeCoordinator(converter: CoordinateSpaceConverter) -> Coordinator { Coordinator() }
    func makeUIGestureRecognizer(context: Context) -> UIPinchGestureRecognizer { UIPinchGestureRecognizer() }
    static func dismantleUIGestureRecognizer(_ gesture: UIPinchGestureRecognizer, coordinator: Coordinator) {
        coordinator.finish(animated: false)
    }

    func handleUIGestureRecognizerAction(_ pinch: UIPinchGestureRecognizer, context: Context) {
        let c = context.coordinator
        guard let window = pinch.view?.window, size.width > 1, size.height > 1 else {
            c.finish(animated: false)
            return
        }
        let point = pinch.location(in: window)
        switch pinch.state {
        case .began:
            c.finish(animated: false)
            let local = context.converter.localLocation
            let frame = CGRect(x: point.x - local.x, y: point.y - local.y, width: size.width, height: size.height)
            let shade = UIView(frame: window.bounds)
            shade.isUserInteractionEnabled = false
            shade.accessibilityElementsHidden = true
            let picture = UIImageView(frame: frame)
            picture.clipsToBounds = true
            picture.contentMode = fit ? .scaleAspectFit : .scaleAspectFill
            picture.image = ImageLoader.shared.cached(url, targetWidth: 1000)?.image
                ?? ImageLoader.shared.cached(thumbnail, targetWidth: size.width)?.image
            let preview = picture.image == nil
                ? window.resizableSnapshotView(from: frame, afterScreenUpdates: false, withCapInsets: .zero) : nil
            if let preview {
                preview.frame = picture.bounds
                preview.autoresizingMask = [.flexibleWidth, .flexibleHeight]
                picture.addSubview(preview)
            }
            shade.addSubview(picture)
            window.addSubview(shade)
            c.shade = shade
            c.picture = picture
            c.original = frame
            c.start = point
            c.fetch = Task { [url, weak picture] in
                let image = await ImageLoader.shared.image(for: url, targetWidth: 1000)
                guard !Task.isCancelled, let image, let picture else { return }
                picture.image = image
                preview?.removeFromSuperview()
            }
            fallthrough
        case .changed:
            guard pinch.numberOfTouches == 2 else { return }
            let scale = min(6, max(1, pinch.scale))
            c.shade?.backgroundColor = UIColor.black.withAlphaComponent(min(0.84, (scale - 1) * 0.75))
            c.picture?.frame = CGRect(x: point.x + (c.original.minX - c.start.x) * scale,
                                      y: point.y + (c.original.minY - c.start.y) * scale,
                                      width: size.width * scale, height: size.height * scale)
        default:
            c.finish(animated: true)
        }
    }
}
