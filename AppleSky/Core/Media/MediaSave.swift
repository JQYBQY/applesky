import AVFoundation
import Photos
import UIKit

/// Saving a still or a video out of a post into Photos. Used by the lightbox and by
/// one-post mode's menu (plain, or with the author's @ burned in).
enum MediaSave {
    enum SaveError: Error {
        case noImage
        case exportFailed
        case photos
    }

    /// Draws `@handle` in the bottom-leading corner, white on a dark shadow so it reads
    /// on light and dark art.
    static func watermark(_ image: UIImage, handle: String) -> UIImage {
        let size = image.size
        guard size.width > 0, size.height > 0 else { return image }
        let scale = max(image.scale, 1)
        let renderer = UIGraphicsImageRenderer(size: size, format: {
            let f = UIGraphicsImageRendererFormat()
            f.scale = scale
            f.opaque = false
            return f
        }())
        return renderer.image { _ in
            image.draw(in: CGRect(origin: .zero, size: size))
            let text = "@\(handle)" as NSString
            let fontSize = max(14, size.width * 0.045)
            let shadow = NSShadow()
            shadow.shadowBlurRadius = max(4, size.width * 0.008)
            shadow.shadowOffset = CGSize(width: 0, height: 1)
            shadow.shadowColor = UIColor.black.withAlphaComponent(0.85)
            let attrs: [NSAttributedString.Key: Any] = [
                .font: UIFont.systemFont(ofSize: fontSize, weight: .semibold),
                .foregroundColor: UIColor.white,
                .shadow: shadow,
            ]
            let textSize = text.size(withAttributes: attrs)
            let pad = size.width * 0.04
            text.draw(at: CGPoint(x: pad, y: size.height - pad - textSize.height), withAttributes: attrs)
        }
    }

    static func save(image: UIImage) async throws {
        try await ensurePhotoAddAccess()
        try await PHPhotoLibrary.shared().performChanges {
            PHAssetChangeRequest.creationRequestForAsset(from: image)
        }
    }

    /// Bluesky serves video as HLS; Photos wants an MP4. Optional handle burns `@name` into
    /// the picture for the length of the clip, after the stream has been exported — HLS
    /// itself won't take a video composition.
    static func saveVideo(url: URL, handle: String? = nil) async throws {
        try await ensurePhotoAddAccess()
        let asset = AVURLAsset(url: url)
        let raw = FileManager.default.temporaryDirectory
            .appendingPathComponent("applesky-save-\(UUID().uuidString).mp4")
        guard let export = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetHighestQuality) else {
            throw SaveError.exportFailed
        }
        do {
            try await export.export(to: raw, as: .mp4)
        } catch {
            throw SaveError.exportFailed
        }
        let file: URL
        if let handle {
            do {
                file = try await burnHandle(on: raw, handle: handle)
            } catch {
                try? FileManager.default.removeItem(at: raw)
                throw SaveError.exportFailed
            }
            try? FileManager.default.removeItem(at: raw)
        } else {
            file = raw
        }
        do {
            try await PHPhotoLibrary.shared().performChanges {
                PHAssetChangeRequest.creationRequestForAssetFromVideo(atFileURL: file)
            }
        } catch {
            try? FileManager.default.removeItem(at: file)
            throw SaveError.photos
        }
        try? FileManager.default.removeItem(at: file)
    }

    private static func ensurePhotoAddAccess() async throws {
        let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        guard status == .authorized || status == .limited else { throw SaveError.photos }
    }

    private static func burnHandle(on url: URL, handle: String) async throws -> URL {
        let asset = AVURLAsset(url: url)
        let out = FileManager.default.temporaryDirectory
            .appendingPathComponent("applesky-wm-\(UUID().uuidString).mp4")
        guard let export = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetHighestQuality) else {
            throw SaveError.exportFailed
        }
        export.videoComposition = try await watermarkedComposition(asset: asset, handle: handle)
        try await export.export(to: out, as: .mp4)
        return out
    }

    private static func watermarkedComposition(asset: AVAsset, handle: String) async throws -> AVVideoComposition {
        let tracks = try await asset.loadTracks(withMediaType: .video)
        guard let track = tracks.first else { throw SaveError.exportFailed }
        let natural = try await track.load(.naturalSize)
        let transform = try await track.load(.preferredTransform)
        let size = natural.applying(transform)
        let render = CGSize(width: abs(size.width), height: abs(size.height))
        let duration = try await asset.load(.duration)

        let text = CATextLayer()
        text.string = "@\(handle)"
        text.font = UIFont.systemFont(ofSize: max(18, render.width * 0.045), weight: .semibold)
        text.fontSize = max(18, render.width * 0.045)
        text.foregroundColor = UIColor.white.cgColor
        text.shadowOpacity = 0.9
        text.shadowRadius = 4
        text.shadowOffset = CGSize(width: 0, height: 1)
        text.contentsScale = 2
        text.alignmentMode = .left
        let pad = render.width * 0.04
        let textHeight = max(24, render.width * 0.06)
        // Video layers are flipped relative to UIKit: y=pad sits on the bottom edge.
        text.frame = CGRect(x: pad, y: pad, width: render.width - pad * 2, height: textHeight)

        let parent = CALayer()
        parent.frame = CGRect(origin: .zero, size: render)
        parent.isGeometryFlipped = true
        let videoLayer = CALayer()
        videoLayer.frame = parent.bounds
        parent.addSublayer(videoLayer)
        parent.addSublayer(text)

        let composition = AVMutableVideoComposition()
        composition.renderSize = render
        composition.frameDuration = CMTime(value: 1, timescale: 30)
        composition.animationTool = AVVideoCompositionCoreAnimationTool(
            postProcessingAsVideoLayer: videoLayer, in: parent)

        let instruction = AVMutableVideoCompositionInstruction()
        instruction.timeRange = CMTimeRange(start: .zero, duration: duration)
        let layer = AVMutableVideoCompositionLayerInstruction(assetTrack: track)
        layer.setTransform(transform, at: .zero)
        instruction.layerInstructions = [layer]
        composition.instructions = [instruction]
        return composition
    }
}
