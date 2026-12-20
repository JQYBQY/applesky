import AVFoundation
import CoreImage.CIFilterBuiltins
import Photos
import UIKit

/// Resolve attachments on this post only. A quoted post, link preview or external
/// GIF must never be credited to the person who shared it.
enum PostDownload: Equatable, Sendable {
    case photos([URL])
    case video(did: String, cid: String)

    init?(_ post: PostView) {
        guard !post.author.handle.isEmpty, PostImagePolicy.allows(post), let embed = post.embed else { return nil }
        let photos = embed.media?.allImages ?? embed.allImages
        if !photos.isEmpty {
            let urls = photos.compactMap { image -> URL? in
                guard let raw = image.fullsize, let url = URL(string: raw),
                      url.scheme == "https", url.host != nil else { return nil }
                return url
            }
            guard urls.count == photos.count else { return nil }
            self = .photos(urls)
        } else if PostMedia.source(post.embed)?.isVideo == true,
                  let cid = post.record?.embed?.media?.video?.ref?.link, !cid.isEmpty {
            self = .video(did: post.author.did, cid: cid)
        } else {
            return nil
        }
    }
}

/// Saving a still or a video out of a post into Photos. Used by the lightbox and by
/// one-post mode's menu (plain, or with the author's @ burned in).
enum MediaSave {
    enum SaveError: Error {
        case noImage
        case exportFailed
        case photos
    }

    /// Use the same fitted, high-contrast credit as full video downloads.
    static func watermark(_ image: UIImage, handle: String) throws -> UIImage {
        guard !handle.isEmpty, let frame = CIImage(image: image) else { throw SaveError.noImage }
        let marked = applying(try credit(handle), to: frame)
        guard let cg = CIContext().createCGImage(marked, from: marked.extent) else { throw SaveError.exportFailed }
        return UIImage(cgImage: cg, scale: image.scale, orientation: .up)
    }

    static func frame(from asset: AVAsset, at time: CMTime) async throws -> UIImage {
        guard time.isNumeric else { throw SaveError.noImage }
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.requestedTimeToleranceBefore = CMTime(value: 1, timescale: 30)
        generator.requestedTimeToleranceAfter = generator.requestedTimeToleranceBefore
        return UIImage(cgImage: try await generator.image(at: time).image)
    }

    static func originalFrame(did: String, cid: String, at time: CMTime) async throws -> UIImage {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".mp4")
        defer { try? FileManager.default.removeItem(at: file) }
        try await fetchVideo(did: did, cid: cid, to: file)
        return try await frame(from: AVURLAsset(url: file), at: time)
    }

    private static func fetchVideo(did: String, cid: String, to file: URL) async throws {
        let pds = try await BskyAPI.pdsForDid(did)
        let url = pds.appending(path: "xrpc/com.atproto.sync.getBlob")
            .appending(queryItems: [URLQueryItem(name: "did", value: did), URLQueryItem(name: "cid", value: cid)])
        try await fetch(url, to: file)
    }

    static func save(image: UIImage) async throws {
        try await ensurePhotoAddAccess()
        try await PHPhotoLibrary.shared().performChanges {
            PHAssetChangeRequest.creationRequestForAsset(from: image)
        }
    }

    /// Prepare the entire album before adding anything to Photos. Keep the files
    /// on disk so a gallery doesn't require several decoded images in memory.
    static func download(_ media: PostDownload, handle: String) async throws {
        try await ensurePhotoAddAccess()
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }

        let files: [URL]
        let kind: PHAssetResourceType
        switch media {
        case .photos(let urls):
            kind = .photo
            let stamp = try credit(handle)
            let context = CIContext()
            var prepared: [URL] = []
            for (i, url) in urls.enumerated() {
                let raw = folder.appendingPathComponent("photo-\(i).jpg")
                try await fetch(url, to: raw)
                guard let frame = CIImage(contentsOf: raw, options: [.applyOrientationProperty: true]) else {
                    throw SaveError.noImage
                }
                let marked = folder.appendingPathComponent("credit-\(i).jpg")
                try context.writeJPEGRepresentation(of: applying(stamp, to: frame), to: marked,
                                                    colorSpace: CGColorSpaceCreateDeviceRGB())
                prepared.append(marked)
            }
            files = prepared
        case .video(let did, let cid):
            kind = .video
            // Fetch the uploaded file. AVAssetExportSession can't reliably export
            // a remote HLS playlist and the currently playing post may be different.
            let raw = folder.appendingPathComponent("video.mp4")
            try await fetchVideo(did: did, cid: cid, to: raw)
            let output = folder.appendingPathComponent("credit.mp4")
            try await burnHandle(on: raw, handle: handle, to: output)
            files = [output]
        }

        try Task.checkCancellation()
        try await PHPhotoLibrary.shared().performChanges {
            for file in files {
                PHAssetCreationRequest.forAsset().addResource(with: kind, fileURL: file, options: nil)
            }
        }
    }

    private static func fetch(_ url: URL, to destination: URL) async throws {
        let (temp, response) = try await URLSession.shared.download(from: url)
        guard (response as? HTTPURLResponse)?.statusCode == 200, response.url?.scheme == "https" else {
            throw SaveError.exportFailed
        }
        try FileManager.default.moveItem(at: temp, to: destination)
    }

    private static func ensurePhotoAddAccess() async throws {
        let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        guard status == .authorized || status == .limited else { throw SaveError.photos }
    }

    private static func burnHandle(on url: URL, handle: String, to out: URL) async throws {
        let asset = AVURLAsset(url: url)
        guard let export = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetHighestQuality) else {
            throw SaveError.exportFailed
        }
        export.videoComposition = try await watermarkedComposition(asset: asset, handle: handle)
        try await export.export(to: out, as: .mp4)
    }

    // Build the credit once at high resolution, then scale it to the displayed frame.
    private static func credit(_ handle: String) throws -> CIImage {
        let filter = CIFilter.attributedTextImageGenerator()
        filter.text = NSAttributedString(string: "@\(handle)", attributes: [
            .font: UIFont.systemFont(ofSize: 96, weight: .semibold),
            .foregroundColor: UIColor.white
        ])
        guard let text = filter.outputImage, !text.extent.isEmpty else { throw SaveError.exportFailed }
        let background = CIImage(color: CIColor(red: 0, green: 0, blue: 0, alpha: 0.60))
            .cropped(to: text.extent.insetBy(dx: -30, dy: -12))
        return text.composited(over: background)
    }

    private static func applying(_ stamp: CIImage, to frame: CIImage) -> CIImage {
        let bounds = frame.extent
        let scale = min(bounds.width * 0.00045, bounds.width * 0.92 / stamp.extent.width,
                        bounds.height * 0.12 / stamp.extent.height)
        let inset = min(bounds.width, bounds.height) * 0.04
        let scaled = stamp.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        let placed = scaled.transformed(by: CGAffineTransform(
            translationX: bounds.minX + inset - scaled.extent.minX,
            y: bounds.minY + inset - scaled.extent.minY))
        return placed.composited(over: frame).cropped(to: bounds)
    }

    private static func watermarkedComposition(asset: AVAsset, handle: String) async throws -> AVVideoComposition {
        let stamp = try credit(handle)
        return try await AVVideoComposition(applyingFiltersTo: asset) { request in
            AVCIImageFilteringResult(resultImage: applying(stamp, to: request.sourceImage), ciContext: nil)
        }
    }
}
