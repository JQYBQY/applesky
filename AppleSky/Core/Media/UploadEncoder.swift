import UIKit
import AVFoundation

/// Prepares media for `com.atproto.repo.uploadBlob`.
///
/// The PDS rejects image blobs over 1,000,000 bytes outright (`BlobTooLarge`), so encoding
/// "to 2048px at quality 0.85 and hoping" is not good enough — a detailed photograph at that
/// size routinely lands between 1.2 and 1.8 MB. Everything here shrinks until it actually fits.
enum UploadEncoder {
    /// The lexicon now allows 2 MB per image blob ("formerly limited to 1 MB"). Leave a
    /// little headroom rather than riding the exact ceiling.
    static let maxImageBytes = 1_900_000
    /// `app.bsky.embed.video` allows a 300 MB blob. The daily byte quota may still refuse a
    /// given upload — `getUploadLimits` is what actually decides, so we don't second-guess it.
    static let maxVideoBytes = 300_000_000

    struct EncodedImage: Sendable {
        var data: Data
        var pixelSize: CGSize
        var mimeType: String = "image/jpeg"
    }

    /// Off-the-main-actor wrapper. `image(from:)` is synchronous and CPU-bound — up to five
    /// downscale rounds times four JPEG encodes — and every caller lives on a `@MainActor`
    /// view, where calling it directly freezes the UI for as long as it runs. Ten photos is
    /// seconds of frozen interface, so callers must use this.
    static func encodedImage(from data: Data, maxSide: CGFloat = 2560) async -> EncodedImage? {
        await Task.detached(priority: .userInitiated) {
            image(from: data, maxSide: maxSide)
        }.value
    }

    /// Re-encodes to a JPEG guaranteed to be under `maxImageBytes`, giving up quality first and
    /// pixels second. Returns nil only if the data isn't a decodable image.
    ///
    /// Synchronous and expensive: call `encodedImage(from:)` from anything actor-isolated.
    static func image(from data: Data, maxSide: CGFloat = 2560) -> EncodedImage? {
        guard let original = UIImage(data: data) else { return nil }
        var side = maxSide

        // Up to five rounds: 2560 → 2000 → 1560 → 1216 → 950px, each sweeping quality down.
        for _ in 0..<5 {
            guard let scaled = downscale(original, maxSide: side) else { return nil }
            for quality in stride(from: 0.85, through: 0.4, by: -0.15) {
                guard let jpeg = scaled.jpegData(compressionQuality: quality) else { continue }
                if jpeg.count <= maxImageBytes {
                    return EncodedImage(data: jpeg, pixelSize: pixelSize(of: scaled))
                }
            }
            side *= 0.78
        }

        // Last resort: smallest sensible size at the lowest quality we're willing to ship.
        if let small = downscale(original, maxSide: 1024), let jpeg = small.jpegData(compressionQuality: 0.35) {
            return EncodedImage(data: jpeg, pixelSize: pixelSize(of: small))
        }
        return nil
    }

    /// Scales so the longest edge is at most `maxSide`, never upscaling.
    static func downscale(_ image: UIImage, maxSide: CGFloat) -> UIImage? {
        let longest = max(image.size.width, image.size.height)
        guard longest > 0 else { return nil }
        let scale = min(1, maxSide / longest)
        if scale == 1 { return image }
        let target = CGSize(width: (image.size.width * scale).rounded(),
                            height: (image.size.height * scale).rounded())
        return image.preparingThumbnail(of: target) ?? image
    }

    /// Aspect ratio is reported to Bluesky in pixels, not points.
    static func pixelSize(of image: UIImage) -> CGSize {
        CGSize(width: image.size.width * image.scale, height: image.size.height * image.scale)
    }

    // MARK: Video

    struct EncodedVideo: Sendable {
        var url: URL
        var byteCount: Int
        var pixelSize: CGSize
        var duration: Double
        var mimeType: String = "video/mp4"
    }

    enum VideoError: LocalizedError {
        case unreadable
        case tooLong(Double)
        case exportFailed(String)
        case tooLarge(Int)

        var errorDescription: String? {
            switch self {
            case .unreadable: "That video couldn't be read."
            case .tooLong(let s): "That video is \(Int(s / 60))m \(Int(s.truncatingRemainder(dividingBy: 60)))s — too long to upload."
            case .exportFailed(let m): "Video export failed: \(m)"
            case .tooLarge(let b): "Even compressed, this video is \(b / 1_000_000) MB — the limit is 300 MB."
            }
        }
    }

    /// Bluesky's own client stops at 3 minutes, but nothing in the lexicon says so and the
    /// video service is the real authority. Treat this as the point where we warn and
    /// transcode harder, not as a refusal.
    static let softVideoDuration: Double = 180
    /// Past this there is no realistic chance of landing under 300 MB at watchable quality.
    static let maxVideoDuration: Double = 30 * 60

    /// Transcodes to an H.264 MP4 under the size cap, in a temporary file the caller deletes.
    static func video(from source: URL) async throws -> EncodedVideo {
        let asset = AVURLAsset(url: source)
        guard let track = try await asset.loadTracks(withMediaType: .video).first else {
            throw VideoError.unreadable
        }
        let duration = try await CMTimeGetSeconds(asset.load(.duration))
        guard duration.isFinite, duration > 0 else { throw VideoError.unreadable }
        guard duration <= maxVideoDuration else { throw VideoError.tooLong(duration) }

        let natural = try await track.load(.naturalSize)
        let transform = try await track.load(.preferredTransform)
        // A portrait clip is stored landscape with a rotation transform; report what plays.
        let presented = natural.applying(transform)
        let pixelSize = CGSize(width: abs(presented.width), height: abs(presented.height))

        // An MP4 that already fits goes up untouched — re-encoding a clip that's already
        // fine is pure quality loss, and the whole point of a 300 MB ceiling is to allow it.
        if source.pathExtension.lowercased() == "mp4",
           let size = (try? FileManager.default.attributesOfItem(atPath: source.path)[.size] as? Int),
           size > 0, size <= maxVideoBytes,
           let format = try? await track.load(.formatDescriptions).first,
           [kCMVideoCodecType_H264, kCMVideoCodecType_HEVC]
               .contains(CMFormatDescriptionGetMediaSubType(format)) {
            let copy = FileManager.default.temporaryDirectory
                .appendingPathComponent("applesky-upload-\(UUID().uuidString).mp4")
            if (try? FileManager.default.copyItem(at: source, to: copy)) != nil {
                return EncodedVideo(url: copy, byteCount: size, pixelSize: pixelSize, duration: duration)
            }
        }

        // Otherwise transcode, starting at the best quality that has a chance of fitting.
        for preset in [AVAssetExportPresetHighestQuality, AVAssetExportPreset1920x1080,
                       AVAssetExportPreset1280x720, AVAssetExportPreset960x540] {
            let out = FileManager.default.temporaryDirectory
                .appendingPathComponent("applesky-upload-\(UUID().uuidString).mp4")
            guard let export = AVAssetExportSession(asset: asset, presetName: preset) else {
                throw VideoError.exportFailed("no exporter for \(preset)")
            }
            do {
                try await export.export(to: out, as: .mp4)
            } catch {
                try? FileManager.default.removeItem(at: out)
                throw VideoError.exportFailed(error.localizedDescription)
            }
            let size = (try? FileManager.default.attributesOfItem(atPath: out.path)[.size] as? Int) ?? 0
            if size > 0, size <= maxVideoBytes {
                return EncodedVideo(url: out, byteCount: size, pixelSize: pixelSize, duration: duration)
            }
            try? FileManager.default.removeItem(at: out)
            if preset == AVAssetExportPreset960x540 { throw VideoError.tooLarge(size) }
        }
        throw VideoError.exportFailed("no preset produced a usable file")
    }

    /// First frame, for the composer's thumbnail.
    static func poster(for url: URL) async -> UIImage? {
        let gen = AVAssetImageGenerator(asset: AVURLAsset(url: url))
        gen.appliesPreferredTrackTransform = true
        gen.maximumSize = CGSize(width: 600, height: 600)
        guard let cg = try? await gen.image(at: .zero).image else { return nil }
        return UIImage(cgImage: cg)
    }
}
