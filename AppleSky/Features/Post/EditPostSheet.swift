import SwiftUI

/// A version is keyed by CID. Different edits share the same URI.
struct PostEditPresentation: Identifiable {
    let post: PostView
    let history: Bool
    var id: String { post.cid + (history ? "-history" : "-edit") }
}

struct PostEditMenu: View {
    let post: PostView
    @Environment(Router.self) private var router
    @Environment(SessionStore.self) private var session

    var body: some View {
        let current = InteractionStore.shared.currentVersion(of: post)
        if current.editedAt != nil {
            Button("View edit history", systemImage: "clock.arrow.circlepath") {
                router.postEdit = .init(post: current, history: true)
            }
        } else if PostEditDraft.eligible(current, owner: session.activeDid),
                  !InteractionStore.shared.pendingEdits.contains(post.uri) {
            Button("Edit post", systemImage: "pencil") {
                router.postEdit = .init(post: current, history: false)
            }
        }
    }
}

struct EditedIndicator: View {
    let post: PostView
    @Environment(Router.self) private var router

    var body: some View {
        if post.editedAt != nil {
            Button("Edited") { router.postEdit = .init(post: post, history: true) }
                .buttonStyle(.plain).font(.caption).foregroundStyle(.secondary)
                .accessibilityHint("View edit history")
        }
    }
}

struct EditPostSheet: View {
    let post: PostView
    @Environment(SessionStore.self) private var session
    @Environment(\.dismiss) private var dismiss
    @State private var original: JSONValue?
    @State private var draft: PostEditDraft?
    @State private var saving = false
    @State private var expired = false
    @State private var error: String?
    @State private var request = UUID()
    @State private var saveID: UUID?

    var body: some View {
        NavigationStack {
            Form {
                if let original, let draft {
                    editor(original, draft)
                } else if error == nil {
                    ProgressView()
                }
                if expired {
                    Text("The five-minute edit window has closed.").foregroundStyle(.secondary)
                }
                if let error {
                    Text(error).foregroundStyle(.red)
                    if original == nil && !expired { Button("Try again") { request = UUID() } }
                }
            }
            .disabled(saving)
            .navigationTitle("Edit post")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }.disabled(saving)
                }
                ToolbarItem(placement: .confirmationAction) {
                    if saving { ProgressView() }
                    else {
                        Button("Save") { saving = true; saveID = UUID() }
                            .disabled(!canSave)
                    }
                }
            }
            .interactiveDismissDisabled(saving)
        }
        .task(id: request) { await prepare() }
        .task(id: saveID) { if saveID != nil { await save() } }
        .task {
            guard let date = post.indexedAt.flatMap(parseISODate) else { expired = true; return }
            try? await Task.sleep(for: .seconds(min(300, max(0, date.addingTimeInterval(300).timeIntervalSinceNow))))
            if !Task.isCancelled { expired = true }
        }
        .onChange(of: session.activeDid) { _, _ in dismiss() }
    }

    private var canSave: Bool {
        guard !expired, !saving, let draft, let original, draft != PostEditDraft(record: original),
              !InteractionStore.shared.pendingEdits.contains(post.uri) else { return false }
        return draft.text.count <= 300
    }

    @ViewBuilder
    private func editor(_ original: JSONValue, _ value: PostEditDraft) -> some View {
        if let binding = Binding($draft) {
            Section {
                TextEditor(text: binding.text).frame(minHeight: 112).accessibilityLabel("Post text")
                Text("\(value.text.count)/300").font(.caption).foregroundStyle(.secondary)
            } footer: {
                Text("You can edit once within five minutes. Anyone can see the original and edited versions. Keep links, mentions and hashtags in place.")
            }
            if !value.alts.isEmpty {
                Section("Image descriptions") {
                    ForEach(value.alts.indices, id: \.self) { i in
                        TextField("Image \(i + 1)", text: binding.alts[i], axis: .vertical)
                    }
                }
            }
            Section("Languages") {
                TextField("Language codes, e.g. en, ja", text: binding.languages)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
            }
            if PostEditDraft.allowsWarnings(original) {
                let locked = PostEditDraft(record: original).warnings
                Section("Content warnings") {
                    ForEach(PostEditDraft.labels, id: \.self) { label in
                        Toggle(label.capitalized, isOn: Binding(
                            get: { value.warnings.contains(label) },
                            set: { on in
                                if on { draft?.warnings.insert(label) }
                                else if !locked.contains(label) { draft?.warnings.remove(label) }
                            }))
                            .disabled(locked.contains(label))
                    }
                }
            }
        }
    }

    private func prepare() async {
        error = nil
        let owner = post.author.did
        guard PostEditDraft.eligible(post, owner: session.activeDid) else { expired = true; return }
        do {
            let record = try await session.withAuthRetry { [post] t in
                let profile = try await BskyAPI.profile(t, actor: owner)
                guard PostEditDraft.accountAllowed(profile.createdAt) else { throw PostEditError.tooNew }
                return try await BskyAPI.original(t, post: post, owner: owner)
            }
            guard !Task.isCancelled, session.activeDid == owner else { return }
            original = record
            draft = PostEditDraft(record: record)
        } catch {
            if !Task.isCancelled { self.error = error.localizedDescription }
        }
    }

    private func save() async {
        defer { saving = false }
        guard let draft, let owner = session.activeDid, owner == post.author.did,
              !expired, PostEditDraft.eligible(post, owner: owner) else { expired = true; return }
        error = nil
        let store = InteractionStore.shared
        guard store.pendingEdits.insert(post.uri).inserted else { return }
        var written = false
        do {
            let cid = try await session.withAuthRetry { [post] t in
                try await BskyAPI.edit(t, post: post, owner: owner, draft: draft)
            }
            written = true
            // The PDS accepting a record does not mean AppView accepted the edit.
            for attempt in 0..<15 {
                if attempt > 0 { try await Task.sleep(for: .seconds(1)) }
                guard !Task.isCancelled, session.activeDid == owner else { return }
                let response = try? await session.withAuthRetry { [post] t in
                    try await BskyAPI.posts(t, uris: [post.uri])
                }
                if let fresh = response?.first, fresh.uri == post.uri, fresh.cid == cid,
                   fresh.author.did == owner, fresh.editedAt != nil,
                   session.activeDid == owner, !Task.isCancelled {
                    store.confirmEdit(fresh, replacing: post.cid)
                    dismiss()
                    return
                }
            }
            throw PostEditError.unconfirmed
        } catch {
            guard session.activeDid == owner else { return }
            if !written && (error as? PostEditError) != .unconfirmed { store.pendingEdits.remove(post.uri) }
            if !Task.isCancelled { self.error = written ? PostEditError.unconfirmed.localizedDescription : error.localizedDescription }
        }
    }
}

struct EditHistorySheet: View {
    let post: PostView
    @Environment(SessionStore.self) private var session
    @Environment(\.dismiss) private var dismiss
    @State private var versions: [PostView] = []
    @State private var error: String?

    var body: some View {
        NavigationStack {
            Group {
                if !versions.isEmpty {
                    List(versions.indices, id: \.self) { i in
                        let version = versions[i]
                        VStack(alignment: .leading, spacing: 10) {
                            HStack {
                                AvatarView(url: version.author.avatar, size: 32)
                                Text(version.author.name).font(.headline)
                                Spacer()
                                Text(version.editedAt == nil ? "Original" : "Edited").font(.caption.bold())
                            }
                            if let date = (version.editedAt ?? version.indexedAt).flatMap(parseISODate) {
                                Text(date.formatted(date: .abbreviated, time: .shortened)).font(.caption).foregroundStyle(.secondary)
                            }
                            if i + 1 < versions.count {
                                EditComparison(previous: versions[i + 1], current: version)
                            } else {
                                Text(verbatim: version.text).textSelection(.enabled)
                                if let languages = version.record?.langs, !languages.isEmpty {
                                    Text(languages.joined(separator: ", ")).font(.caption)
                                }
                                if let labels = version.record?.labels?.values, !labels.isEmpty {
                                    Text(labels.map(\.val).joined(separator: ", ")).font(.caption)
                                }
                                let items = PostMedia.from(version)?.items ?? []
                                ForEach(items.indices, id: \.self) { index in
                                    if let alt = items[index].alt, !alt.isEmpty {
                                        Text("Alt \(index + 1) · \(alt)").font(.footnote).foregroundStyle(.secondary)
                                    }
                                }
                            }
                            HStack {
                                Label("\(version.replyCount ?? 0)", systemImage: "bubble.left")
                                Label("\(version.repostCount ?? 0)", systemImage: "arrow.2.squarepath")
                                Label("\(version.likeCount ?? 0)", systemImage: "heart")
                            }.font(.caption).foregroundStyle(.secondary)
                        }.padding(.vertical, 8)
                    }
                } else if let error { ErrorRetryView(message: error) { await load() } }
                else { ProgressView() }
            }
            .navigationTitle("Edit history")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { Button("Done") { dismiss() } }
        }
        .task(id: post.uri) { await load() }
        .onChange(of: session.activeDid) { _, _ in dismiss() }
    }

    private func load() async {
        error = nil
        do {
            let result = try await session.withAuthRetry { [post] t in
                try await BskyAPI.versions(t, uri: post.uri)
            }
            if !Task.isCancelled {
                versions = result.sorted {
                    ($0.editedAt.flatMap(parseISODate) ?? .distantPast) > ($1.editedAt.flatMap(parseISODate) ?? .distantPast)
                }
            }
        } catch {
            if !Task.isCancelled { self.error = friendlyError(error) }
        }
    }
}
