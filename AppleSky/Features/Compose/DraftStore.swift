import Foundation
import UIKit

/// Unsent posts, kept on disk so closing the composer never loses work.
///
/// Text and flags go in one small JSON file; attached images keep their already-encoded JPEG
/// bytes as sibling files, since base64 inside the JSON would triple the size of the one thing
/// this app is careful about. Drafts live in Application Support (not `Caches/`) — iOS may
/// purge caches at will, and silently eating someone's half-written post is not acceptable.
struct Draft: Codable, Identifiable, Hashable, Sendable {
    var id: UUID = UUID()
    var savedAt: Date = Date()
    var segments: [DraftSegment] = []
    /// Post being replied to / quoted, so the draft comes back in context.
    var replyingToUri: String?
    var quotingUri: String?
    var forum: Bool?
    var community: ForumSpace?
    var communityAccount: String?

    var preview: String {
        let text = segments.first?.text.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !text.isEmpty { return text }
        let images = segments.reduce(0) { $0 + $1.imageFiles.count }
        if images > 0 { return images == 1 ? "1 image" : "\(images) images" }
        return segments.contains { $0.videoFile != nil } ? "Video" : "Empty draft"
    }

    var attachmentCount: Int {
        segments.reduce(0) { $0 + $1.imageFiles.count + ($1.videoFile == nil ? 0 : 1) }
    }
}

struct DraftSegment: Codable, Hashable, Sendable {
    var text = ""
    var hasSpoiler = false
    var mediaSensitive = false
    /// Filenames inside the drafts directory, paired with their alt text.
    var imageFiles: [DraftImage] = []
    var videoFile: String?
    var videoAlt = ""
    var linkURI: String?
    var linkTitle: String?
    var linkDescription: String?
}

struct DraftImage: Codable, Hashable, Sendable {
    var file: String
    var alt = ""
    var width: Int = 0
    var height: Int = 0
}

@MainActor
@Observable
final class DraftStore {
    static let shared = DraftStore()

    private(set) var drafts: [Draft] = []

    private let dir: URL = {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Drafts", isDirectory: true)
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        return base
    }()

    private var indexURL: URL { dir.appendingPathComponent("drafts.json") }

    private init() { reload() }

    func reload() {
        guard let data = try? Data(contentsOf: indexURL),
              let list = try? JSONDecoder().decode([Draft].self, from: data) else { drafts = []; return }
        drafts = list.sorted { $0.savedAt > $1.savedAt }
    }

    func url(for file: String) -> URL { dir.appendingPathComponent(file) }

    /// Writes attachment bytes and returns the filename to store in the draft.
    func writeAttachment(_ data: Data, ext: String) -> String? {
        let name = "\(UUID().uuidString).\(ext)"
        do {
            try data.write(to: dir.appendingPathComponent(name))
            return name
        } catch {
            return nil
        }
    }

    /// Copies a temp video into the drafts directory so it survives the temp dir being cleared.
    func adoptVideo(at url: URL) -> String? {
        let name = "\(UUID().uuidString).mp4"
        do {
            try FileManager.default.copyItem(at: url, to: dir.appendingPathComponent(name))
            return name
        } catch {
            return nil
        }
    }

    func save(_ draft: Draft) {
        var updated = draft
        updated.savedAt = Date()
        drafts.removeAll { $0.id == updated.id }
        drafts.insert(updated, at: 0)
        persist()
    }

    func delete(_ draft: Draft) {
        for segment in draft.segments {
            for image in segment.imageFiles { try? FileManager.default.removeItem(at: url(for: image.file)) }
            if let video = segment.videoFile { try? FileManager.default.removeItem(at: url(for: video)) }
        }
        drafts.removeAll { $0.id == draft.id }
        persist()
    }

    /// Removes attachment files no draft references any more (a draft edited down, then saved).
    func sweepOrphans() {
        let live = Set(drafts.flatMap { d in
            d.segments.flatMap { $0.imageFiles.map(\.file) + [$0.videoFile].compactMap { $0 } }
        })
        guard let files = try? FileManager.default.contentsOfDirectory(atPath: dir.path) else { return }
        for file in files where file != "drafts.json" && !live.contains(file) {
            try? FileManager.default.removeItem(at: url(for: file))
        }
    }

    private func persist() {
        guard let data = try? JSONEncoder().encode(drafts) else { return }
        try? data.write(to: indexURL, options: .atomic)
        sweepOrphans()
    }
}
