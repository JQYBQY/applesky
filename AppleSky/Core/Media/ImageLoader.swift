import Foundation
import ImageIO
import UIKit
import CryptoKit

/// Image pipeline tuned for old hardware and a tiny disk footprint:
/// - decodes are downsampled with ImageIO straight to the target pixel size
///   (a feed cell never pays for a full-size bitmap),
/// - memory cache is an NSCache costed by bytes (~48 MB, auto-purged under pressure),
/// - disk cache lives in Caches/ (iOS may evict it), LRU-trimmed to 64 MB.
actor ImageLoader {
    static let shared = ImageLoader()

    static let diskCapBytes = 64 * 1024 * 1024

    // NSCache synchronizes its lookups. Only decoded image hits are read
    // synchronously so a new profile can draw the preview's images on frame one.
    private final class DecodedImages: NSCache<NSString, UIImage>, @unchecked Sendable {}
    private nonisolated let memory: DecodedImages = {
        let c = DecodedImages()
        c.totalCostLimit = 48 * 1024 * 1024
        return c
    }()

    private let dir: URL = {
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        let dir = base.appending(path: "ImageCache", directoryHint: .isDirectory)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }()

    private var inFlight: [String: Task<UIImage?, Never>] = [:]

    private static let session: URLSession = {
        let cfg = URLSessionConfiguration.default
        cfg.urlCache = nil                    // we do our own (smaller) caching
        cfg.timeoutIntervalForRequest = 25
        cfg.httpMaximumConnectionsPerHost = 6
        return URLSession(configuration: cfg)
    }()

    /// Fire-and-forget decode, so a tap on a card can start the full-size image before the
    /// post screen asks for it.
    nonisolated func prefetch(_ url: URL, targetWidth: CGFloat) {
        Task { _ = await image(for: url, targetWidth: targetWidth) }
    }

    private nonisolated static func memoryKey(_ url: URL, pixels: Int) -> NSString {
        "\(url.absoluteString)|\(pixels / 128)" as NSString
    }

    nonisolated func cached(_ url: URL, targetWidth: CGFloat) -> UIImage? {
        let pixels = Int(targetWidth * 2)
        if let hit = memory.object(forKey: Self.memoryKey(url, pixels: pixels)) { return hit }
        // A small post avatar can stand in for the larger profile avatar
        // while the full decode runs. Never put it in the larger bucket.
        guard (128..<256).contains(pixels) else { return nil }
        return memory.object(forKey: Self.memoryKey(url, pixels: 0))
    }

    /// Fetch + decode an image at ~`targetWidth` points wide. Deduplicates concurrent requests.
    func image(for url: URL, targetWidth: CGFloat) async -> UIImage? {
        let scale = 2.0 // decode at 2x for crispness without paying 3x cost on Pro-display phones
        let pixelWidth = Int(targetWidth * scale)
        let key = Self.memoryKey(url, pixels: pixelWidth)
        if let hit = memory.object(forKey: key) { return hit }

        let keyStr = key as String
        if let task = inFlight[keyStr] { return await task.value }
        let task = Task<UIImage?, Never> { [dir] in
            let file = dir.appending(path: Self.fileName(for: url))
            var data = try? Data(contentsOf: file)
            if data == nil {
                guard let (fetched, resp) = try? await Self.session.data(from: url),
                      (resp as? HTTPURLResponse).map({ (200..<300).contains($0.statusCode) }) ?? true else { return nil }
                data = fetched
                try? fetched.write(to: file)
            }
            guard let data else { return nil }
            return Self.downsample(data: data, maxPixel: max(pixelWidth, 64))
        }
        inFlight[keyStr] = task
        let img = await task.value
        inFlight[keyStr] = nil
        if let img {
            memory.setObject(img, forKey: key, cost: Int(img.size.width * img.size.height * img.scale * img.scale * 4))
        }
        return img
    }

    nonisolated static func downsample(data: Data, maxPixel: Int) -> UIImage? {
        let srcOpts = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let src = CGImageSourceCreateWithData(data as CFData, srcOpts) else { return nil }
        let opts = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixel,
        ] as CFDictionary
        guard let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, opts) else { return nil }
        return UIImage(cgImage: cg)
    }

    nonisolated static func fileName(for url: URL) -> String {
        let digest = SHA256.hash(data: Data(url.absoluteString.utf8))
        return digest.prefix(12).map { String(format: "%02x", $0) }.joined()
    }

    // MARK: Disk management (Settings parity: usage readout + clear)

    nonisolated static func diskUsageBytes() -> Int {
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appending(path: "ImageCache")
        guard let files = try? FileManager.default.contentsOfDirectory(at: base, includingPropertiesForKeys: [.fileSizeKey]) else { return 0 }
        return files.reduce(0) { $0 + ((try? $1.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) }
    }

    func clearDisk() {
        memory.removeAllObjects()
        let files = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []
        for f in files { try? FileManager.default.removeItem(at: f) }
    }

    /// LRU-trim the disk cache to the cap. Called once per launch, off the critical path.
    func trimDisk() {
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: dir, includingPropertiesForKeys: [.fileSizeKey, .contentAccessDateKey]) else { return }
        var entries = files.compactMap { url -> (URL, Int, Date)? in
            guard let v = try? url.resourceValues(forKeys: [.fileSizeKey, .contentAccessDateKey]) else { return nil }
            return (url, v.fileSize ?? 0, v.contentAccessDate ?? .distantPast)
        }
        var total = entries.reduce(0) { $0 + $1.1 }
        guard total > Self.diskCapBytes else { return }
        entries.sort { $0.2 < $1.2 } // oldest access first
        for (url, size, _) in entries {
            try? FileManager.default.removeItem(at: url)
            total -= size
            if total <= Self.diskCapBytes * 3 / 4 { break }
        }
    }
}

// MARK: - SwiftUI view

import SwiftUI

/// Async image backed by ImageLoader; renders a placeholder tinted rectangle while loading.
struct CachedImage: View {
    let url: URL?
    var targetWidth: CGFloat
    var contentMode: ContentMode = .fill
    /// Off when something is already drawn underneath — e.g. a cached thumbnail standing in
    /// while the full-size decode lands.
    var showsPlaceholder = true

    @State private var loaded: (url: URL, image: UIImage)?

    private var image: UIImage? {
        guard let url else { return nil }
        if let loaded, loaded.url == url { return loaded.image }
        return ImageLoader.shared.cached(url, targetWidth: targetWidth)
    }

    var body: some View {
        ZStack {
            if let image {
                Image(uiImage: image)
                    .resizable()
                    .aspectRatio(contentMode: contentMode)
            } else if showsPlaceholder {
                Rectangle().fill(.quaternary)
            }
        }
        .task(id: url) {
            guard let url else { loaded = nil; return }
            let found = await ImageLoader.shared.image(for: url, targetWidth: targetWidth)
            guard !Task.isCancelled else { return }
            loaded = found.map { (url, $0) }
        }
    }
}
