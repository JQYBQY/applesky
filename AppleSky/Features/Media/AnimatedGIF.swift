import ImageIO
import SwiftUI

/// Incremental playback. ImageIO owns the compressed data, never a
/// UIImage.animatedImage array containing every full-size frame.
actor GIFDecoder {
    struct Frame: Sendable {
        let image: UIImage
        let delay: Duration
    }

    private let source: CGImageSource
    private let options: CFDictionary
    private let count: Int
    private var index = 0
    private var frames: [Frame] = []
    private var bytes = 0
    private var cacheLoop = false
    private static let budget = 4 * 1024 * 1024

    init?(data: Data, width: CGFloat) {
        guard let source = CGImageSourceCreateWithData(data as CFData,
                [kCGImageSourceShouldCache: false] as CFDictionary),
              CGImageSourceGetCount(source) > 1 else { return nil }
        self.source = source
        count = CGImageSourceGetCount(source)
        options = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: min(1280, max(128, Int(width * 2)))
        ] as CFDictionary
    }

    static func open(url: URL, width: CGFloat) async -> GIFDecoder? {
        guard let data = await ImageLoader.shared.originalData(for: url), !Task.isCancelled else { return nil }
        return GIFDecoder(data: data, width: width)
    }

    static func delay(_ seconds: Double?) -> Duration {
        // Zero and sub-centisecond delays commonly mean an unspecified
        // delay. Bound the refresh rate for high frame rate uploads.
        guard let seconds, seconds.isFinite, seconds >= 0.01 else { return .milliseconds(100) }
        return .seconds(min(655.35, max(1.0 / 50, seconds)))
    }

    func next() -> Frame? {
        guard !Task.isCancelled else { return nil }
        defer { index = (index + 1) % count }
        if frames.count == count { return frames[index] }
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, index, options) else { return nil }
        let properties = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any]
        let gif = properties?[kCGImagePropertyGIFDictionary] as? [CFString: Any]
        let delay = gif?[kCGImagePropertyGIFUnclampedDelayTime] ?? gif?[kCGImagePropertyGIFDelayTime]
        let frame = Frame(image: UIImage(cgImage: image), delay: Self.delay((delay as? NSNumber)?.doubleValue))
        if index == 0 && image.bytesPerRow * image.height <= Self.budget / count {
            cacheLoop = true
            frames.reserveCapacity(count)
        }
        // Cache a complete small loop or stream one frame ahead. Never
        // retain a partial loop for large files.
        if cacheLoop {
            bytes += image.bytesPerRow * image.height
            if bytes <= Self.budget { frames.append(frame) }
            else { cacheLoop = false; frames.removeAll() }
        }
        return frame
    }
}

/// The clock and frame changes stay local to this view, away from feed
/// layout, post actions, and the video playback manager.
struct AnimatedGIF: View {
    let url: URL
    let width: CGFloat
    var enabled = true
    var inScroll = true
    @Environment(\.scenePhase) private var phase
    @Environment(\.feedPlaybackActive) private var playbackActive
    @State private var visible = false
    @State private var bitmap: UIImage?
    @State private var displayedURL: URL?

    private struct Request: Equatable {
        let url: URL
        let width: Int
    }

    var body: some View {
        let animate = enabled && playbackActive && phase == .active && (!inScroll || visible)
        let request = animate ? Request(url: url, width: Int(width)) : nil
        ZStack {
            if let bitmap, displayedURL == url {
                Image(uiImage: bitmap).resizable().scaledToFit()
            } else {
                CachedImage(url: url, targetWidth: width, contentMode: .fit)
            }
        }
        .onScrollVisibilityChange(threshold: 0.05) { visible = $0 }
        .task(id: request) {
            guard let request else { bitmap = nil; displayedURL = nil; return }
            guard let decoder = await GIFDecoder.open(url: request.url, width: width) else { return }
            var deadline = ContinuousClock.now
            while !Task.isCancelled, let frame = await decoder.next() {
                do { try await Task.sleep(until: deadline, clock: .continuous) } catch { return }
                guard !Task.isCancelled else { return }
                if displayedURL != request.url { displayedURL = request.url }
                bitmap = frame.image
                deadline = .now + frame.delay
            }
        }
    }
}

struct PostThumbnail: View {
    let item: PostMedia.Item
    let width: CGFloat
    let blurred: Bool
    var mode: ContentMode = .fill

    var body: some View {
        if item.isGIF, !blurred, let url = item.fullURL ?? item.thumbURL {
            AnimatedGIF(url: url, width: width)
        } else {
            CachedImage(url: item.thumbURL ?? item.fullURL, targetWidth: width,
                        contentMode: item.isGIF ? .fit : mode)
        }
    }
}
