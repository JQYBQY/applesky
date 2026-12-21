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
        var pinchFrame = CGRect.zero

        func enablePanning() {
            guard let shade, let picture else { return }
            // Reveal the whole bitmap, including edges cropped by a square grid tile.
            picture.clipsToBounds = false
            shade.isUserInteractionEnabled = true
            shade.accessibilityViewIsModal = true
            let pan = UIPanGestureRecognizer(target: self, action: #selector(move(_:)))
            pan.maximumNumberOfTouches = 1
            shade.addGestureRecognizer(pan)
            shade.addGestureRecognizer(UIPinchGestureRecognizer(target: self, action: #selector(resize(_:))))
            shade.addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(close)))
            let button = UIButton(type: .system)
            button.setImage(UIImage(systemName: "xmark"), for: .normal)
            button.tintColor = .white
            button.backgroundColor = .black.withAlphaComponent(0.6)
            button.layer.cornerRadius = 22
            button.accessibilityLabel = "Close image"
            button.addTarget(self, action: #selector(close), for: .touchUpInside)
            button.translatesAutoresizingMaskIntoConstraints = false
            shade.addSubview(button)
            NSLayoutConstraint.activate([
                button.widthAnchor.constraint(equalToConstant: 44),
                button.heightAnchor.constraint(equalToConstant: 44),
                button.topAnchor.constraint(equalTo: shade.safeAreaLayoutGuide.topAnchor, constant: 12),
                button.leadingAnchor.constraint(equalTo: shade.safeAreaLayoutGuide.leadingAnchor, constant: 16)
            ])
            constrain(picture.frame)
        }

        func constrain(_ frame: CGRect) {
            guard let shade, let picture else { return }
            picture.frame = FeedZoom.constrained(frame, in: shade.bounds, image: picture.image?.size,
                                                 fit: picture.contentMode == .scaleAspectFit)
        }

        @objc private func close() { finish(animated: true) }

        @objc private func move(_ pan: UIPanGestureRecognizer) {
            guard let shade, let picture else { return }
            let delta = pan.translation(in: shade)
            pan.setTranslation(.zero, in: shade)
            constrain(picture.frame.offsetBy(dx: delta.x, dy: delta.y))
        }

        @objc private func resize(_ pinch: UIPinchGestureRecognizer) {
            guard let shade, let picture else { return }
            if pinch.state == .began {
                start = pinch.location(in: shade)
                pinchFrame = picture.frame
            }
            if pinch.numberOfTouches == 2 {
                resize(from: pinchFrame, scale: pinch.scale, at: pinch.location(in: shade))
            }
            if pinch.state == .ended && picture.frame.width < original.width * 1.05 { close() }
        }

        func resize(from frame: CGRect, scale: CGFloat, at point: CGPoint) {
            guard let shade, frame.width > 0 else { return }
            let width = min(original.width * 6, max(original.width, frame.width * scale))
            let factor = width / frame.width
            let next = CGRect(x: point.x + (frame.minX - start.x) * factor,
                              y: point.y + (frame.minY - start.y) * factor,
                              width: width, height: frame.height * factor)
            shade.backgroundColor = UIColor.black.withAlphaComponent(min(0.84, (width / original.width - 1) * 0.75))
            if shade.isUserInteractionEnabled { constrain(next) }
            else { picture?.frame = next }
        }

        func finish(animated: Bool) {
            fetch?.cancel()
            fetch = nil
            guard let shade, let picture else { return }
            shade.isUserInteractionEnabled = false
            picture.clipsToBounds = true
            shade.subviews.filter { $0 !== picture }.forEach { $0.removeFromSuperview() }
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
            shade.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            let picture = UIImageView(frame: frame)
            picture.clipsToBounds = true
            picture.contentMode = fit ? .scaleAspectFit : .scaleAspectFill
            picture.image = ImageLoader.shared.transitionPreview(url, width: 1000)
                ?? ImageLoader.shared.transitionPreview(thumbnail, width: size.width)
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
            c.resize(from: c.original, scale: pinch.scale, at: point)
        case .ended where (c.picture?.frame.width ?? 0) >= c.original.width * 1.05:
            c.enablePanning()
        default:
            c.finish(animated: true)
        }
    }
}

/// A small lifted photo can move within the window. A larger one can pan
/// from edge to edge without disappearing offscreen.
enum FeedZoom {
    static func constrained(_ frame: CGRect, in bounds: CGRect, image: CGSize?, fit: Bool) -> CGRect {
        var rendered = frame.size
        if let image, image.width > 0, image.height > 0 {
            let x = frame.width / image.width, y = frame.height / image.height
            let scale = fit ? min(x, y) : max(x, y)
            rendered = CGSize(width: image.width * scale, height: image.height * scale)
        }
        func limit(_ position: CGFloat, _ span: CGFloat) -> CGFloat {
            min(max(0, span), max(min(0, span), position))
        }
        let dx = (frame.width - rendered.width) / 2
        let dy = (frame.height - rendered.height) / 2
        return CGRect(x: limit(frame.minX + dx, bounds.width - rendered.width) - dx,
                      y: limit(frame.minY + dy, bounds.height - rendered.height) - dy,
                      width: frame.width, height: frame.height)
    }
}
