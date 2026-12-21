import Foundation
import ImageIO
import UIKit
import CryptoKit
import Synchronization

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

    private nonisolated let previews = TransitionPreviews()

    private let dir: URL = {
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        let dir = base.appending(path: "ImageCache", directoryHint: .isDirectory)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }()

    private let decodes = SharedImageWork<String, UIImage>()
    private let originals = SharedImageWork<URL, Data>()
    private let writes = ImageDiskWrites()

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
        guard cached(url, targetWidth: targetWidth)?.exact != true else { return }
        Task { _ = await image(for: url, targetWidth: targetWidth) }
    }

    private nonisolated static func memoryKey(_ url: URL, pixels: Int) -> NSString {
        "\(url.absoluteString)|\(pixels / 128)" as NSString
    }

    nonisolated func cached(_ url: URL, targetWidth: CGFloat) -> (image: UIImage, exact: Bool)? {
        let pixels = Int(targetWidth * 2)
        if let hit = memory.object(forKey: Self.memoryKey(url, pixels: pixels)) { return (hit, true) }
        if let image = previews.reusable(for: url, pixels: pixels) { return (image, true) }
        // A small post avatar can stand in for the larger profile avatar
        // while the full decode runs. Never put it in the larger bucket.
        guard (128..<256).contains(pixels) else { return nil }
        return memory.object(forKey: Self.memoryKey(url, pixels: 0)).map { ($0, false) }
    }

    /// A tapped grid or timeline photo is usually decoded at a different
    /// width from the open post. Borrow its existing bitmap only as a
    /// placeholder. Never label that bitmap as the requested full decode.
    nonisolated func transitionPreview(_ url: URL, width: CGFloat) -> UIImage? {
        memory.object(forKey: Self.memoryKey(url, pixels: Int(width * 2))) ?? previews.image(for: url)
    }

    /// Fetch + decode an image at ~`targetWidth` points wide. Deduplicates concurrent requests.
    func image(for url: URL, targetWidth: CGFloat) async -> UIImage? {
        let scale = 2.0 // decode at 2x for crispness without paying 3x cost on Pro-display phones
        let pixelWidth = Int(targetWidth * scale)
        let key = Self.memoryKey(url, pixels: pixelWidth)
        if let hit = memory.object(forKey: key) ?? previews.reusable(for: url, pixels: pixelWidth) { return hit }

        let bucket = key as String
        let generation = writes.generation
        return await decodes.value(for: bucket) { [originals, memory, previews, dir, writes] in
            // The actor hop may have raced a completed decode.
            if let hit = memory.object(forKey: bucket as NSString) ?? previews.reusable(for: url, pixels: pixelWidth) { return hit }
            // A feed thumbnail, a Reel and a prefetch may request different
            // pixel sizes of one URL. Fetch the encoded bytes only once.
            let data = await Self.encoded(url, originals: originals, dir: dir, writes: writes, generation: generation)
            guard !Task.isCancelled, let data,
                  let img = Self.downsample(data: data, maxPixel: max(pixelWidth, 64)) else { return nil }
            memory.setObject(img, forKey: bucket as NSString,
                             cost: Int(img.size.width * img.size.height * img.scale * img.scale * 4))
            if pixelWidth >= 128 { previews.remember(img, for: url, pixels: pixelWidth) }
            return img
        }
    }

    func originalData(for url: URL) async -> Data? {
        await Self.encoded(url, originals: originals, dir: dir, writes: writes, generation: writes.generation)
    }

    private nonisolated static func encoded(_ url: URL, originals: SharedImageWork<URL, Data>,
                                             dir: URL, writes: ImageDiskWrites, generation: Int) async -> Data? {
        await originals.value(for: url) {
            let file = dir.appending(path: Self.fileName(for: url))
            if let cached = writes.pending(file) ?? (try? Data(contentsOf: file)) { return cached }
            guard !Task.isCancelled, let (fetched, resp) = try? await Self.session.data(from: url),
                  (resp as? HTTPURLResponse).map({ (200..<300).contains($0.statusCode) }) ?? true,
                  !Task.isCancelled else { return nil }
            // Do not wait for an atomic disk write before decoding the visible image.
            writes.enqueue(fetched, at: file, generation: generation)
            return fetched
        }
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
        let digits = Array("0123456789abcdef".utf8)
        var name: [UInt8] = []
        name.reserveCapacity(24)
        for byte in digest.prefix(12) {
            name.append(digits[Int(byte >> 4)])
            name.append(digits[Int(byte & 15)])
        }
        return String(decoding: name, as: UTF8.self)
    }

    // MARK: Disk management (Settings parity: usage readout + clear)

    nonisolated static func diskUsageBytes() async -> Int {
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appending(path: "ImageCache")
        guard let files = try? FileManager.default.contentsOfDirectory(at: base, includingPropertiesForKeys: [.fileSizeKey]) else { return 0 }
        return files.reduce(0) { $0 + ((try? $1.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) }
    }

    func clearDisk() {
        memory.removeAllObjects()
        previews.clear()
        writes.clear(directory: dir)
    }

    /// Queue launch maintenance with writes so it cannot stall new image requests.
    func trimDisk() {
        writes.trim(directory: dir, cap: Self.diskCapBytes)
    }
}

/// Look up the image still held by the card or decoded cache without
/// extending its lifetime. NSCache synchronizes access across decode tasks.
final class TransitionPreviews: @unchecked Sendable {
    private final class Ref {
        weak var image: UIImage?
        let pixels: Int
        init(_ image: UIImage, pixels: Int) { self.image = image; self.pixels = pixels }
    }
    private let images = NSCache<NSURL, Ref>()
    init() { images.countLimit = 256 }
    func remember(_ image: UIImage, for url: URL, pixels: Int = 0) {
        images.setObject(Ref(image, pixels: pixels), forKey: url as NSURL)
    }

    /// A decoded timeline image or Reel poster can also serve the grid.
    /// Match the URL exactly and never pin a lightbox-sized bitmap to a tiny cell.
    func reusable(for url: URL, pixels: Int) -> UIImage? {
        guard pixels >= 128, let ref = images.object(forKey: url as NSURL),
              ref.pixels >= pixels, ref.pixels <= pixels * 2 else { return nil }
        return ref.image
    }
    func image(for url: URL) -> UIImage? { images.object(forKey: url as NSURL)?.image }
    func clear() { images.removeAllObjects() }
}

/// Serial writes keep filesystem work off the decode path. A second size
/// can read the same bytes while the file is still being committed. Skip
/// caching under backpressure instead of growing a backlog during a fling.
final class ImageDiskWrites: Sendable {
    private struct State {
        var generation = 0
        var pending: [URL: Data] = [:]
        var bytes = 0
    }

    private let state = Mutex(State())
    private let queue: DispatchQueue
    private let limit: Int

    init(queue: DispatchQueue = DispatchQueue(label: "AppleSky.imageWrites", qos: .utility),
         limit: Int = 8 * 1024 * 1024) {
        self.queue = queue
        self.limit = limit
    }

    var generation: Int { state.withLock { $0.generation } }
    func pending(_ file: URL) -> Data? { state.withLock { $0.pending[file] } }

    func enqueue(_ data: Data, at file: URL, generation: Int) {
        state.withLock { current in
            guard current.generation == generation, current.pending[file] == nil,
                  current.pending.count < 24, data.count <= limit - current.bytes else { return }
            current.pending[file] = data
            current.bytes += data.count
            queue.async { [self] in
                if self.generation == generation { try? data.write(to: file, options: .atomic) }
                state.withLock { current in
                    current.pending[file] = nil
                    current.bytes -= data.count
                }
            }
        }
    }

    func trim(directory: URL, cap: Int) {
        queue.async { Self.trimOldest(in: directory, cap: cap) }
    }

    private static func trimOldest(in dir: URL, cap: Int) {
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: dir, includingPropertiesForKeys: [.fileSizeKey, .contentAccessDateKey]) else { return }
        var entries = files.compactMap { url -> (URL, Int, Date)? in
            guard let v = try? url.resourceValues(forKeys: [.fileSizeKey, .contentAccessDateKey]) else { return nil }
            return (url, v.fileSize ?? 0, v.contentAccessDate ?? .distantPast)
        }
        var total = entries.reduce(0) { $0 + $1.1 }
        guard total > cap else { return }
        entries.sort { $0.2 < $1.2 } // oldest access first
        for (url, size, _) in entries {
            guard (try? FileManager.default.removeItem(at: url)) != nil else { continue }
            total -= size
            if total <= cap * 3 / 4 { break }
        }
    }

    func clear(directory: URL) {
        // Invalidate older requests and drain any write already in progress
        // before deleting files. Never hold the lock while waiting on the queue.
        state.withLock { $0.generation &+= 1 }
        queue.sync {
            let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
            for file in files { try? FileManager.default.removeItem(at: file) }
        }
    }
}

/// Each caller owns one interest in the work. Leaving a lazy stack cancels
/// the download only when the last consumer (including prefetch) goes away.
actor SharedImageWork<Key: Hashable & Sendable, Value: Sendable> {
    private final class Flight: Sendable {
        let task: Task<Value?, Never>
        init(_ work: @escaping @Sendable () async -> Value?) {
            task = Task { await work() }
        }
    }

    private var active: [Key: (flight: Flight, readers: Int)] = [:]

    func readerCount(for key: Key) -> Int { active[key]?.readers ?? 0 }

    func value(for key: Key, work: @escaping @Sendable () async -> Value?) async -> Value? {
        guard !Task.isCancelled else { return nil }
        let flight: Flight
        if let existing = active[key] {
            flight = existing.flight
            active[key]?.readers += 1
        } else {
            flight = Flight(work)
            active[key] = (flight, 1)
        }
        let result = await withTaskCancellationHandler {
            await flight.task.value
        } onCancel: {
            Task { await self.cancel(key, flight: flight) }
        }
        // A cancelled request can finish after a new flight has taken its key.
        if active[key]?.flight === flight { active[key] = nil }
        return Task.isCancelled ? nil : result
    }

    private func cancel(_ key: Key, flight: Flight) {
        guard let entry = active[key], entry.flight === flight else { return }
        if entry.readers > 1 {
            active[key]?.readers -= 1
        } else {
            active[key] = nil
            flight.task.cancel()
        }
    }
}

// MARK: - SwiftUI view

import SwiftUI

/// Pin the exact image for this view across memory cache evictions. A hit
/// is already in this render pass. Only a later decode needs to notify SwiftUI.
@Observable
final class ImageDisplay<Key: Equatable, Bitmap> {
    @ObservationIgnored private var current: Key?
    @ObservationIgnored private var retained: Bitmap?

    func resolve(_ request: Key, lookup: () -> (image: Bitmap, exact: Bool)?) -> (image: Bitmap, exact: Bool)? {
        if current == request, let retained { return (retained, true) }
        current = request
        let hit = lookup()
        if let hit, hit.exact {
            retained = hit.image
        } else {
            retained = nil
            access(keyPath: \.retained)
        }
        return hit
    }

    func finish(_ request: Key, image: Bitmap) {
        guard current == request, retained == nil else { return }
        withMutation(keyPath: \.retained) { retained = image }
    }
}

/// Async image backed by ImageLoader; renders a placeholder tinted rectangle while loading.
struct CachedImage: View {
    let url: URL?
    var targetWidth: CGFloat
    var contentMode: ContentMode = .fill
    /// Off when something is already drawn underneath — e.g. a cached thumbnail standing in
    /// while the full-size decode lands.
    var showsPlaceholder = true

    var body: some View {
        ImageWithFallback(url: url, targetWidth: targetWidth, contentMode: contentMode) {
            if showsPlaceholder { Rectangle().fill(.quaternary) }
        }
    }
}

/// Mount a thumbnail only until the larger image is ready. A warm full
/// image avoids the thumbnail lookup, download, decode and second layer.
struct ProgressivePhoto: View {
    let preview: URL?
    let width: CGFloat
    let full: URL?
    let fullWidth: CGFloat

    var body: some View {
        ImageWithFallback(url: full, targetWidth: fullWidth, contentMode: .fit) {
            if full != nil, let preview, let image = ImageLoader.shared.transitionPreview(preview, width: width) {
                Image(uiImage: image).resizable().aspectRatio(contentMode: .fit)
            } else {
                CachedImage(url: preview, targetWidth: width, contentMode: .fit)
            }
        }
    }
}

private struct ImageWithFallback<Placeholder: View>: View {
    let url: URL?
    let targetWidth: CGFloat
    let contentMode: ContentMode
    @ViewBuilder let placeholder: () -> Placeholder

    private struct Request: Hashable {
        let url: URL?
        let bucket: Int
    }
    private var request: Request { Request(url: url, bucket: Int(targetWidth * 2) / 128) }
    @State private var display = ImageDisplay<Request, UIImage>()

    var body: some View {
        let request = self.request
        let hit = display.resolve(request) {
            url.flatMap { ImageLoader.shared.cached($0, targetWidth: targetWidth) }
        }
        ZStack {
            if let image = hit?.image {
                Image(uiImage: image)
                    .resizable()
                    .aspectRatio(contentMode: contentMode)
            } else {
                placeholder()
            }
        }
        .background {
            if let url, hit?.exact != true {
                Color.clear.task(id: request) {
                    guard !Task.isCancelled,
                          let image = await ImageLoader.shared.image(for: url, targetWidth: targetWidth),
                          !Task.isCancelled else { return }
                    display.finish(request, image: image)
                }
            }
        }
    }
}
