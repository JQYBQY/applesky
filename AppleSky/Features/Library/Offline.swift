import SwiftUI

enum DownloadPlan: Hashable {
    case board(String, [String])
    case thread(String)
}

struct Download: Codable, Identifiable, Sendable, Hashable {
    var id = UUID()
    var title: String
    var date = Date()
    var count: Int
    var original: String?
}

struct ReadingPage: Codable, Identifiable, Sendable {
    var id: String
    var text: String
    var author: String
    var pictures: [String] = []
}

actor ArchiveFiles {
    static let shared = ArchiveFiles()

    func list(_ folder: URL) throws -> [Download] {
        guard FileManager.default.fileExists(atPath: folder.path) else { return [] }
        return try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
            .compactMap { PrivateFiles.read(Download.self, at: $0.appending(path: "info.json")) }
            .sorted { $0.date > $1.date }
    }
    func matchingContents(_ items: [Download], query: String, folder: URL) throws -> Set<UUID> {
        var hits = Set<UUID>()
        for item in items {
            try Task.checkCancellation()
            guard let pages = try? read(folder.appending(path: item.id.uuidString)) else { continue }
            if pages.contains(where: { CollectionScope.matches($0.author + " " + $0.text, query) }) {
                hits.insert(item.id)
            }
        }
        return hits
    }
    func delete(_ item: Download, from folder: URL) throws {
        try FileManager.default.removeItem(at: folder.appending(path: item.id.uuidString))
    }
    func read(_ directory: URL) throws -> [ReadingPage] {
        try JSONDecoder().decode([ReadingPage].self, from: Data(contentsOf: directory.appending(path: "pages.json")))
    }
    func save(_ item: Download, pages: [ReadingPage], folder: URL) throws {
        let directory = folder.appending(path: item.id.uuidString)
        try PrivateFiles.write(pages, at: directory.appending(path: "pages.json"))
        try PrivateFiles.write(item, at: directory.appending(path: "info.json"))
    }
    func page(_ post: PostView, directory: URL) async throws -> ReadingPage {
        var page = ReadingPage(id: post.uri, text: post.text, author: "@" + post.author.handle)
        if let url = PostLinks.primaryURL(in: post), !page.text.contains(url.absoluteString) {
            page.text += "\n" + url.absoluteString
        }
        for media in PostMedia.from(post)?.items ?? [] {
            try Task.checkCancellation()
            if let alt = media.alt, !alt.isEmpty { page.text += "\n" + alt }
            guard let url = media.thumbURL ?? media.fullURL, url.scheme == "https",
                  let image = await ImageLoader.shared.image(for: url, targetWidth: 420),
                  let bytes = image.jpegData(compressionQuality: 0.82) else { continue }
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let file = UUID().uuidString + ".jpg"
            try bytes.write(to: directory.appending(path: file), options: [.atomic, .completeFileProtection])
            page.pictures.append(file)
        }
        return page
    }
}

@MainActor enum LibraryDownloads {
    static func folder(_ did: String?) -> URL { PrivateFiles.directory(did).appending(path: "Downloads") }

    static func article(url: URL, title: String, text: String, owner: String?) async throws {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw URLError(.zeroByteResource) }
        let item = Download(title: title, count: 1, original: url.absoluteString)
        let page = ReadingPage(id: url.absoluteString, text: text, author: url.host ?? "")
        try await ArchiveFiles.shared.save(item, pages: [page], folder: folder(owner))
    }
}

struct OfflineLibrary: View {
    var query = ""
    @State private var contentHits = Set<UUID>()
    @State private var searched = ""
    private struct Search: Hashable {
        let term: String
        let items: [UUID]
    }
    private var filtered: [Download] {
        downloads.filter { CollectionScope.matches($0.title, query) || (query == searched && contentHits.contains($0.id)) }
    }
    @Environment(SessionStore.self) private var session
    @State private var downloads: [Download] = []
    @State private var error: String?
    @State private var opened: Download?
    var body: some View {
        List {
            if let error { Text(error) }
            let rows = filtered
            if rows.isEmpty && !downloads.isEmpty && !query.isEmpty {
                if searched == query { ContentUnavailableView.search(text: query) }
                else { ProgressView("Searching copies…") }
            }
            ForEach(rows) { item in
                Button { opened = item } label: {
                    VStack(alignment: .leading, spacing: 5) {
                        Text(item.title).lineLimit(2)
                        Text("\(item.count) saved · \(item.date.formatted(date: .numeric, time: .shortened))").font(.caption).foregroundStyle(.secondary)
                    }
                }
            }.onDelete { indices in
                let files = indices.map { rows[$0] }
                let directory = LibraryDownloads.folder(session.activeDid)
                Task {
                    do {
                        for item in files { try await ArchiveFiles.shared.delete(item, from: directory) }
                        await load()
                    } catch { self.error = error.localizedDescription }
                }
            }
        }
        .navigationTitle("Downloads")
        .overlay {
            if downloads.isEmpty && error == nil {
                ContentUnavailableView("Read offline", systemImage: "arrow.down.circle",
                    description: Text("Save a board, discussion or article from its menu. Copies stay on this device until you delete them."))
            }
        }
        .task(id: session.activeDid) { await load() }
        .task(id: Search(term: query, items: downloads.map(\.id))) {
            let term = query
            guard !term.isEmpty, !downloads.isEmpty else { return }
            do {
                try await Task.sleep(for: .milliseconds(220))
                let hits = try await ArchiveFiles.shared.matchingContents(downloads, query: term,
                    folder: LibraryDownloads.folder(session.activeDid))
                try Task.checkCancellation()
                contentHits = hits
                searched = term
            } catch { return }
        }
        .sheet(item: $opened) { item in
            NavigationStack {
                OfflineReader(item: item, directory: LibraryDownloads.folder(session.activeDid).appending(path: item.id.uuidString))
                    .toolbar { Button("Done") { opened = nil } }
            }
        }
    }
    private func load() async {
        do {
            let result = try await ArchiveFiles.shared.list(LibraryDownloads.folder(session.activeDid))
            if !Task.isCancelled { downloads = result }
        } catch { self.error = error.localizedDescription }
    }
}

struct OfflineReader: View {
    let item: Download
    let directory: URL
    @State private var pages: [ReadingPage] = []
    @State private var error: String?
    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 12) {
                if let error { Text(error) }
                ForEach(pages) { page in
                    Text(verbatim: page.author).font(.headline)
                    Text(verbatim: page.text).textSelection(.enabled)
                    ForEach(page.pictures, id: \.self) { path in
                        if let image = UIImage(contentsOfFile: directory.appending(path: path).path) {
                            Image(uiImage: image).resizable().scaledToFit().clipShape(.rect(cornerRadius: 10))
                        }
                    }
                    Divider()
                }
            }.padding()
        }.navigationTitle(item.title).navigationBarTitleDisplayMode(.inline)
        .task {
            do { pages = try await ArchiveFiles.shared.read(directory) }
            catch { self.error = "Couldn’t read this copy." }
        }
    }
}

struct DownloadView: View {
    let plan: DownloadPlan
    @Environment(SessionStore.self) private var session
    @Environment(AppSettings.self) private var settings
    @Environment(Router.self) private var router
    @State private var done = 0
    @State private var total = 0
    @State private var error: String?
    @State private var result: Download?
    @State private var attempt = 0
    var body: some View {
        VStack(spacing: 18) {
            if let result {
                Label("Saved \(result.count) posts", systemImage: "checkmark.circle.fill")
                Button("View downloads") { router.push(.library(.offline)) }.buttonStyle(.borderedProminent)
            } else if let error {
                Text(error)
                Button("Retry") { attempt += 1 }
            } else {
                ProgressView()
                Text(total == 0 ? "Loading posts…" : "Saving \(done) of \(total)")
                Text("Keep this screen open to finish.").font(.caption)
            }
            Text("Saves text and available preview images. Videos, sensitive posts and unavailable posts are skipped or shown as previews.").font(.footnote).foregroundStyle(.secondary)
        }.multilineTextAlignment(.center).padding().navigationTitle("Save offline")
        .task(id: attempt) { if result == nil { await save() } }
    }

    private func save() async {
        let viewer = session.activeDid
        let folder = LibraryDownloads.folder(viewer)
        var item = Download(title: "", count: 0)
        error = nil; done = 0; total = 0
        do {
            let posts: [PostView]
            switch plan {
            case .board(let name, let uris):
                item.title = name
                let fetched = try await session.withAuthRetry { try await BskyAPI.posts($0, uris: uris) }
                let lookup = Dictionary(fetched.map { ($0.uri, $0) }, uniquingKeysWith: { a, _ in a })
                var seen = Set<String>()
                posts = uris.filter { seen.insert($0).inserted }.compactMap { lookup[$0] }
            case .thread(let uri):
                posts = try await DiscoverySearch.conversation(uri, session: session, settings: settings)
                item.title = posts.first?.forumSubject ?? "Discussion"
            }
            guard viewer == session.activeDid, !Task.isCancelled else { throw CancellationError() }
            var pages = [ReadingPage]()
            let policy = ForumVisibility(session.forum?.preferences ?? [])
            total = posts.count
            for p in posts {
                guard viewer == session.activeDid, !Task.isCancelled else { throw CancellationError() }
                if policy.allows(p, settings: settings), !ContentLabels.isNsfw(p) {
                    pages.append(try await ArchiveFiles.shared.page(p, directory: folder.appending(path: item.id.uuidString)))
                }
                done += 1
            }
            guard !pages.isEmpty else { throw URLError(.zeroByteResource) }
            item.count = pages.count
            try Task.checkCancellation()
            try await ArchiveFiles.shared.save(item, pages: pages, folder: folder)
            result = item
        } catch {
            try? await ArchiveFiles.shared.delete(item, from: folder)
            if !Task.isCancelled { self.error = "Couldn’t save this collection. " + error.localizedDescription }
        }
    }
}
