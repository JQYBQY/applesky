import SwiftUI

struct LichenPage: Hashable {
    let owner, wiki: String
    let slug: String?
    var home: URL { URL(string: "https://lichen.wiki")!.appending(component: "@" + owner).appending(component: wiki) }
    var url: URL { slug.map { home.appending(component: $0) } ?? home }

    init?(_ link: URL) {
        guard let parts = ThreadSource.path(link, hosts: ["lichen.wiki"]), (2...3).contains(parts.count),
              parts[0].hasPrefix("@"), parts[0].count > 1 else { return nil }
        owner = String(parts[0].dropFirst())
        wiki = parts[1]
        slug = parts.count == 3 ? parts[2] : nil
    }

    static func note(_ wiki: String, _ slug: String) async throws -> JSONValue {
        let note: JSONValue = try await ThreadSource.lichen.get("wiki.lichen.getNote", params: ["wiki": wiki, "slug": slug])
        guard note.string("wiki") == wiki, note.string("slug") == slug,
              let uri = note.string("uri"), ATUri(uri)?.collection == "wiki.lichen.note" else { throw URLError(.cannotParseResponse) }
        return note
    }

    static func permission(_ wiki: String, did: String) async throws -> Bool {
        let info: JSONValue = try await ThreadSource.lichen.get("wiki.lichen.getWiki", params: ["uri": wiki, "viewer": did])
        return info.string("uri") == wiki && info["viewer"]?.string("did") == did &&
            info["viewer"]?["canWrite"]?.boolValue == true && (info.string("visibility") ?? "public") == "public"
    }

    // A new note and its initial revision share a transaction. The revision must
    // reference its note before the server has seen either record.
    static func newKey() -> String {
        let alphabet = Array("234567abcdefghijklmnopqrstuvwxyz")
        let value = UInt64(Date().timeIntervalSince1970 * 1_000_000) << 10 | UInt64.random(in: 0..<1024)
        return String((0..<13).reversed().map { alphabet[Int((value >> (5 * $0)) & 31)] })
    }

    static func writes(wiki: String, did: String, original: JSONValue?, slug: String,
                       title: String, body: String, now: String) throws -> [JSONValue] {
        var writes: [JSONValue] = []
        let note: String
        var revision: [String: JSONValue] = ["$type": .string("wiki.lichen.noteRevision"), "title": .string(title),
            "diffFormat": .string("full-text"), "diff": .string(body), "createdAt": .string(now)]
        if let original {
            guard let uri = original.string("uri"), let parent = original.string("latestRevisionUri"),
                  original.string("slug") == slug, original.string("wiki") == wiki,
                  ATUri(uri)?.collection == "wiki.lichen.note", ATUri(parent)?.collection == "wiki.lichen.noteRevision"
            else { throw URLError(.badServerResponse) }
            note = uri
            revision["parentRevision"] = .string(parent)
        } else {
            let key = newKey()
            note = "at://\(did)/wiki.lichen.note/\(key)"
            writes.append(.object(["$type": .string("com.atproto.repo.applyWrites#create"), "rkey": .string(key),
                "collection": .string("wiki.lichen.note"), "value": .object(["$type": .string("wiki.lichen.note"),
                    "title": .string(title), "slug": .string(slug), "wikiRef": .string(wiki), "createdAt": .string(now)])]))
        }
        revision["noteRef"] = .string(note)
        writes.append(.object(["$type": .string("com.atproto.repo.applyWrites#create"),
            "collection": .string("wiki.lichen.noteRevision"), "value": .object(revision)]))
        return writes
    }
}

struct LichenSearch: View {
    let root: PostView?
    let add: ((String) -> Void)?
    @State private var query = ""
    @State private var results: [JSONValue] = []
    @State private var status: String?
    var body: some View {
        List {
            if let status { Text(status).foregroundStyle(.secondary) }
            ForEach(results, id: \.self) { wiki in
                if let handle = wiki.string("ownerHandle") ?? wiki.string("did"), let slug = wiki.string("slug"),
                   let link = URL(string: "https://lichen.wiki/@\(handle)/\(slug)"), let page = LichenPage(link) {
                    NavigationLink {
                        LichenReader(page: page, root: root, add: add)
                    } label: {
                        VStack(alignment: .leading, spacing: 5) {
                            Text(verbatim: wiki.string("name") ?? slug).font(.headline)
                            Text(verbatim: "@\(handle) · \(wiki.integer("noteCount") ?? 0) articles").font(.caption)
                            if let about = wiki.string("description") { Text(verbatim: about).lineLimit(2).font(.subheadline) }
                        }
                    }
                }
            }
        }
        .navigationTitle("Lichen wikis")
        .searchable(text: $query, prompt: "Find a public wiki")
        .task(id: query) {
            let q = query
            do {
                try await Task.sleep(for: .milliseconds(300))
                status = "Searching public wikis…"
                let result: JSONValue = try await ThreadSource.lichen.get("wiki.lichen.searchWikis",
                    params: ["q": q.isEmpty ? nil : q, "limit": "50"])
                guard !Task.isCancelled, q == query else { return }
                results = result.array("wikis")
                status = results.isEmpty ? "No matching wikis" : nil
            } catch { if !Task.isCancelled { status = "Couldn’t reach Lichen." } }
        }
    }
}

struct LichenReader: View {
    let page: LichenPage
    let root: PostView?
    let add: ((String) -> Void)?
    @State private var wiki = ""
    @State private var article: JSONValue?
    @State private var notes: [JSONValue] = []
    @State private var cursor: String?
    @State private var revisions: [BskyAPI.RecordResponse] = []
    @State private var previous: String?
    @State private var busy = false
    @State private var failure: String?
    @State private var editor = false
    @State private var shareArticle: URL?
    @State private var query = ""
    var body: some View {
        List {
            Section {
                Link("Open on Lichen", destination: page.url)
                if let add { Button(root == nil ? "Draft community post" : "Link to thread", systemImage: "link") { add("[Wiki] " + page.url.absoluteString) } }
                if !wiki.isEmpty && (page.slug == nil || article != nil) {
                    Button(article == nil ? (root == nil ? "New article" : "New article from thread") : "Edit article", systemImage: "square.and.pencil") { editor = true }
                }
                if busy { ProgressView() }
                if let failure { Text(failure).foregroundStyle(.secondary) }
            }
            if let article {
                Section {
                    Text(verbatim: article.string("title") ?? "").font(.title2.bold())
                    Text(verbatim: article.string("content") ?? "").textSelection(.enabled)
                }
                Section("Revision history") {
                    ForEach(revisions, id: \.uri) { revision in
                        DisclosureGroup {
                            Text(verbatim: revision.value.string("diff") ?? "").font(.footnote.monospaced()).textSelection(.enabled)
                        } label: {
                            VStack(alignment: .leading) {
                                Text(verbatim: revision.value.string("message") ?? "Article revision")
                                if let date = revision.value.string("createdAt").flatMap(parseISODate) {
                                    Text(date, style: .date).font(.caption)
                                }
                                Text(verbatim: ATUri(revision.uri)?.did ?? "").font(.caption2).foregroundStyle(.secondary)
                            }
                        }
                    }
                    if previous != nil { Button("Load revisions") { Task { await history() } }.disabled(busy) }
                }
            } else if page.slug == nil {
                Section("Articles") {
                    TextField("Filter loaded articles", text: $query)
                    ForEach(notes, id: \.self) { note in
                        if let slug = note.string("slug"), let child = LichenPage(page.home.appending(component: slug)),
                           query.isEmpty || (note.string("title") ?? slug).localizedCaseInsensitiveContains(query) {
                            NavigationLink(note.string("title") ?? slug) { LichenReader(page: child, root: root, add: add) }
                        }
                    }
                    if cursor != nil { Button("More articles") { Task { await load(more: true) } }.disabled(busy) }
                }
            }
        }
        .navigationTitle(page.wiki).navigationBarTitleDisplayMode(.inline)
        .task { await load() }.refreshable { await load() }
        .sheet(isPresented: $editor, onDismiss: {
            if let shareArticle { add?("[Wiki] " + shareArticle.absoluteString) }
            shareArticle = nil
        }) {
            LichenEditor(page: page, wiki: wiki, original: article, root: root,
                         linkArticle: add == nil ? nil : { shareArticle = $0 })
        }
    }


    private func load(more: Bool = false) async {
        guard !busy else { return }
        busy = true
        failure = nil
        defer { busy = false }
        do {
            if !more {
                let did = try await ThreadSource.identifier(page.owner)
                wiki = "at://\(did)/wiki.lichen.wiki/\(page.wiki)"
            }
            if let slug = page.slug {
                let note = try await LichenPage.note(wiki, slug)
                article = note
                revisions = []
                previous = note.string("latestRevisionUri")
            } else {
                let result: JSONValue = try await ThreadSource.lichen.get("wiki.lichen.listNotes",
                    params: ["wiki": wiki, "limit": "100", "cursor": more ? cursor : nil])
                notes = (more ? notes : []) + result.array("notes")
                cursor = result.string("cursor")
            }
        } catch { failure = "Couldn’t load this public wiki. Pull to retry or open it on Lichen." }
    }

    private func history() async {
        guard !busy, let note = article?.string("uri") else { return }
        busy = true
        failure = nil
        defer { busy = false }
        do {
            for _ in 0..<5 {
                guard let uri = previous, ATUri(uri)?.collection == "wiki.lichen.noteRevision",
                      !revisions.contains(where: { $0.uri == uri }) else { previous = nil; break }
                let entry: BskyAPI.RecordResponse = try await ThreadSource.resolver.get("blue.microcosm.repo.getRecordByUri",
                    params: ["at_uri": uri])
                guard entry.uri == uri, entry.value.string("noteRef") == note else { throw URLError(.cannotParseResponse) }
                revisions.append(entry)
                previous = entry.value.string("parentRevision")
            }
        } catch { failure = "Some older revisions couldn’t be loaded." }
    }
}

struct LichenEditor: View {
    let page: LichenPage
    let wiki: String
    let original: JSONValue?
    let root: PostView?
    let linkArticle: ((URL) -> Void)?
    @Environment(SessionStore.self) private var session
    @Environment(\.dismiss) private var dismiss
    @State private var title = ""
    @State private var slug = ""
    @State private var content = ""
    @State private var owner: String?
    @State private var error: String?
    @State private var confirmation = false
    @State private var busy = false
    @State private var published: URL?

    private var valid: Bool {
        owner != nil && !busy && !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
        title.count <= 256 && !content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
        content.utf8.count <= 900_000 && !slug.isEmpty && slug.count <= 256 &&
        (original != nil || slug.allSatisfy { $0.isLetter || $0.isNumber || "-_".contains($0) }) &&
        (content != original?.string("content") || title != original?.string("title"))
    }

    var body: some View {
        NavigationStack {
            Form {
                if let published {
                    Section {
                        Text("Revision sent to your public account. Check that it appears on Lichen before sharing.")
                        Link("Check article", destination: published)
                        if let linkArticle {
                            Button(root == nil ? "Draft community post" : "Draft a thread reply with this link") { linkArticle(published); dismiss() }
                        }
                        ShareLink(item: published) { Label("Share", image: "SharePlane") }
                    }
                } else {
                    Section {
                        TextField("Title", text: $title)
                        if original == nil {
                            TextField("Permanent slug", text: $slug).autocorrectionDisabled().textInputAutocapitalization(.never)
                        }
                        TextEditor(text: $content).frame(minHeight: 250)
                    } header: { Text(page.wiki) } footer: {
                        Text("Public Markdown. The wiki owner controls which revisions are accepted. New slugs can contain letters, numbers, dashes and underscores.")
                    }
                    if let error { Text(error).foregroundStyle(.secondary) }
                    if busy { ProgressView() }
                    Button("Publish revision") { confirmation = true }.disabled(!valid)
                }
            }
            .navigationTitle(original == nil ? "New article" : "Edit article")
            .toolbar { Button(published == nil ? "Cancel" : "Done") { dismiss() }.disabled(busy) }
            .interactiveDismissDisabled(busy)
            .alert("Publish publicly to \(page.wiki)?", isPresented: $confirmation) {
                Button("Publish") { Task { await publish() } }
                Button("Cancel", role: .cancel) {}
            } message: { Text("This saves the article revision in your public repository. It will not post a reply.") }
            .task {
                guard let did = session.activeDid else { return }
                title = original?.string("title") ?? String((root?.forumSubject ?? "").prefix(120))
                slug = page.slug ?? ""
                content = original?.string("content") ?? ""
                if original == nil, let root, let at = ATUri(root.uri) {
                    content = "\n\n[Original discussion](https://bsky.app/profile/\(at.did)/post/\(at.rkey))"
                }
                do {
                    if try await LichenPage.permission(wiki, did: did) { owner = did }
                    else { error = "Lichen requires permission from this wiki’s owner to publish." }
                } catch { self.error = "Couldn’t check your editing permissions." }
            }
        }
    }

    private func publish() async {
        guard valid, let did = owner, did == session.activeDid, let watch = session.forum else { return }
        busy = true
        defer { busy = false }
        do {
            guard try await LichenPage.permission(wiki, did: did) else { error = "You no longer have editing access."; return }
            do {
                let current = try await LichenPage.note(wiki, slug)
                guard let original, current.string("uri") == original.string("uri"),
                      current.string("latestRevisionUri") == original.string("latestRevisionUri") else {
                    error = "This slug already exists or the article has changed. Copy your draft and reopen the latest version."
                    return
                }
            } catch let response as XRPCError where response.code == "NotFound" && original == nil {
                // A new page must be absent immediately before publishing.
            }
            let writes = try LichenPage.writes(wiki: wiki, did: did, original: original, slug: slug,
                                               title: title, body: content, now: isoNow())
            let result: JSONValue = try await session.forumRead(for: watch) { t in
                try await t.post("com.atproto.repo.applyWrites", input: JSONValue.object(["repo": .string(did), "writes": .array(writes)]))
            }
            guard let uri = result.array("results").last?.string("uri"), let at = ATUri(uri),
                  at.did == did, at.collection == "wiki.lichen.noteRevision" else { throw URLError(.cannotParseResponse) }
            published = page.home.appending(component: slug)
        } catch { self.error = "Publication wasn’t confirmed. Check Lichen before trying again." }
    }
}
