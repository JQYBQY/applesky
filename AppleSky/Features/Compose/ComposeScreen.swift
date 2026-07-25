import SwiftUI
import PhotosUI

/// Post composer: thread segments, up to 10 images per segment (auto-chunked 4 per post),
/// alt text, ||spoiler|| wrap, sensitive-media self-label, mention typeahead, 300-char ring.
struct ComposeScreen: View {
    var quoting: PostView? = nil

    @Environment(SessionStore.self) private var session
    @Environment(\.dismiss) private var dismiss

    struct Segment: Identifiable {
        let id = UUID()
        var text = ""
        var images: [ComposeImage] = []
        var hasSpoiler = false
        var mediaSensitive = false
    }

    struct ComposeImage: Identifiable {
        let id = UUID()
        var data: Data
        var image: UIImage
        var alt = ""
    }

    static let maxChars = 300
    static let maxImages = 10

    @State private var segments = [Segment()]
    @State private var current = 0
    @State private var pickerItems: [PhotosPickerItem] = []
    @State private var posting = false
    @State private var error: String?
    @State private var mentionSuggestions: [ProfileViewBasic] = []
    @State private var altEditing: ComposeImage?
    @FocusState private var focused: Bool

    private var segment: Segment { segments[current] }
    private var remaining: Int { Self.maxChars - segments[current].text.count }
    private var canPost: Bool {
        !posting && segments.allSatisfy { $0.text.count <= Self.maxChars }
            && segments.contains { !$0.text.trimmingCharacters(in: .whitespaces).isEmpty || !$0.images.isEmpty }
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                if segments.count > 1 { segmentPicker }
                editor
                Divider()
                mediaStrip
                toolbar
            }
            .navigationTitle(quoting != nil ? "Quote post" : "New post")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(posting ? "Posting…" : (segments.count > 1 ? "Post thread" : "Post")) {
                        Task { await post() }
                    }
                    .buttonStyle(.glassProminent)
                    .disabled(!canPost)
                }
            }
            .alert("Alt text", isPresented: Binding(get: { altEditing != nil }, set: { if !$0 { altEditing = nil } })) {
                TextField("Describe this image", text: Binding(
                    get: { altEditing?.alt ?? "" },
                    set: { new in
                        if let editing = altEditing,
                           let i = segments[current].images.firstIndex(where: { $0.id == editing.id }) {
                            segments[current].images[i].alt = new
                            altEditing?.alt = new
                        }
                    }))
                Button("Done") { altEditing = nil }
            }
            .onChange(of: pickerItems) { Task { await loadPicked() } }
        }
        .interactiveDismissDisabled(segments.contains { !$0.text.isEmpty || !$0.images.isEmpty })
    }

    private var segmentPicker: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(Array(segments.enumerated()), id: \.element.id) { i, seg in
                    Button {
                        current = i
                    } label: {
                        Text(seg.text.isEmpty ? "Post \(i + 1)" : String(seg.text.prefix(18)))
                            .font(.caption)
                            .lineLimit(1)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(i == current ? AnyShapeStyle(Color.accentColor.opacity(0.2)) : AnyShapeStyle(.background.secondary),
                                        in: Capsule())
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
        }
    }

    private var editor: some View {
        VStack(alignment: .leading, spacing: 8) {
            TextEditor(text: Binding(get: { segments[current].text }, set: { segments[current].text = $0 }))
                .focused($focused)
                .font(.body)
                .scrollContentBackground(.hidden)
                .frame(maxHeight: .infinity)
                .overlay(alignment: .topLeading) {
                    if segment.text.isEmpty {
                        Text("What's on your easel?")
                            .foregroundStyle(.tertiary)
                            .padding(.top, 8)
                            .padding(.leading, 5)
                            .allowsHitTesting(false)
                    }
                }
                .onChange(of: segments[current].text) { updateMentionSuggestions() }

            if !mentionSuggestions.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(mentionSuggestions) { user in
                            Button {
                                completeMention(with: user)
                            } label: {
                                HStack(spacing: 5) {
                                    AvatarView(url: user.avatar, size: 20)
                                    Text("@\(user.handle)").font(.caption)
                                }
                                .padding(.horizontal, 8)
                                .padding(.vertical, 5)
                                .glassEffect(in: Capsule())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }

            if let quoting {
                QuotedPostCard(record: EmbedRecordView(type: nil, uri: quoting.uri, cid: quoting.cid,
                                                       author: quoting.author, value: quoting.record,
                                                       labels: nil, embeds: quoting.embed.map { [$0] },
                                                       indexedAt: quoting.indexedAt, record: nil))
            }
        }
        .padding(12)
        .onAppear { focused = true }
    }

    private var mediaStrip: some View {
        Group {
            if !segment.images.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(segment.images) { img in
                            ZStack(alignment: .topTrailing) {
                                Image(uiImage: img.image)
                                    .resizable()
                                    .scaledToFill()
                                    .frame(width: 84, height: 84)
                                    .clipShape(RoundedRectangle(cornerRadius: 10))
                                Button {
                                    segments[current].images.removeAll { $0.id == img.id }
                                } label: {
                                    Image(systemName: "xmark.circle.fill")
                                        .foregroundStyle(.white, .black.opacity(0.6))
                                }
                                .padding(3)
                            }
                            .overlay(alignment: .bottomLeading) {
                                Button(img.alt.isEmpty ? "+ALT" : "ALT ✓") {
                                    altEditing = img
                                }
                                .font(.caption2.bold())
                                .padding(3)
                                .background(.black.opacity(0.55), in: Capsule())
                                .foregroundStyle(.white)
                                .padding(3)
                            }
                        }
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                }
            }
        }
    }

    private var toolbar: some View {
        HStack(spacing: 16) {
            PhotosPicker(selection: $pickerItems, maxSelectionCount: Self.maxImages - segment.images.count,
                         matching: .images) {
                Image(systemName: "photo.badge.plus")
            }
            .disabled(segment.images.count >= Self.maxImages)

            Button {
                segments[current].hasSpoiler.toggle()
            } label: {
                Image(systemName: segment.hasSpoiler ? "eye.slash.fill" : "eye.slash")
                    .foregroundStyle(segment.hasSpoiler ? Color.accentColor : .secondary)
            }
            .help("Wrap text in a spoiler")

            Button {
                segments[current].mediaSensitive.toggle()
            } label: {
                Image(systemName: segment.mediaSensitive ? "exclamationmark.triangle.fill" : "exclamationmark.triangle")
                    .foregroundStyle(segment.mediaSensitive ? .orange : .secondary)
            }
            .help("Label media as sensitive")

            Button {
                segments.append(Segment())
                current = segments.count - 1
            } label: {
                Image(systemName: "plus.square.on.square")
            }
            .help("Add a post to the thread")

            Spacer()

            if let error {
                Text(error).font(.caption2).foregroundStyle(.red).lineLimit(1)
            }

            CharCountRing(remaining: remaining, total: Self.maxChars)
        }
        .font(.title3)
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }

    // MARK: Mentions

    private func updateMentionSuggestions() {
        let text = segments[current].text
        guard let at = text.lastIndex(of: "@") else { mentionSuggestions = []; return }
        let partial = String(text[text.index(after: at)...])
        guard !partial.isEmpty, !partial.contains(" "), partial.count >= 2 else { mentionSuggestions = []; return }
        Task {
            mentionSuggestions = (try? await session.withAuthRetry { t in
                try await BskyAPI.searchActorsTypeahead(t, q: partial, limit: 6)
            }) ?? []
        }
    }

    private func completeMention(with user: ProfileViewBasic) {
        var text = segments[current].text
        if let at = text.lastIndex(of: "@") {
            text = String(text[..<at]) + "@\(user.handle) "
            segments[current].text = text
        }
        mentionSuggestions = []
    }

    private func loadPicked() async {
        for item in pickerItems {
            guard segments[current].images.count < Self.maxImages,
                  let data = try? await item.loadTransferable(type: Data.self) else { continue }
            // Re-encode down to ≤2048px JPEG so uploads are fast and under blob limits.
            guard let ui = UIImage(data: data) else { continue }
            let maxSide: CGFloat = 2048
            let scale = min(1, maxSide / max(ui.size.width, ui.size.height))
            let size = CGSize(width: ui.size.width * scale, height: ui.size.height * scale)
            let scaled = ui.preparingThumbnail(of: size) ?? ui
            let jpeg = scaled.jpegData(compressionQuality: 0.85) ?? data
            segments[current].images.append(ComposeImage(data: jpeg, image: scaled))
        }
        pickerItems = []
    }

    // MARK: Posting

    private func post() async {
        guard let did = session.activeDid else { return }
        posting = true
        defer { posting = false }
        error = nil
        var parent: StrongRef? = nil
        var root: StrongRef? = nil
        do {
            for (i, seg) in segments.enumerated() {
                // >4 images auto-chunk into extra thread posts (Bluesky image embeds max out at 4).
                let chunks: [[ComposeImage]] = seg.images.isEmpty ? [[]] :
                    stride(from: 0, to: seg.images.count, by: 4).map { Array(seg.images[$0..<min($0 + 4, seg.images.count)]) }
                for (c, chunk) in chunks.enumerated() {
                    let isFirst = i == 0 && c == 0
                    let text = c == 0 ? seg.text.trimmingCharacters(in: .whitespacesAndNewlines) : ""
                    guard !text.isEmpty || !chunk.isEmpty else { continue }
                    let ref = try await createPost(did: did, segment: seg, text: text, images: chunk,
                                                   root: root, parent: parent,
                                                   quote: isFirst ? quoting : nil)
                    if root == nil { root = ref }
                    parent = ref
                }
            }
            dismiss()
        } catch {
            self.error = friendlyError(error)
        }
    }

    private func createPost(did: String, segment: Segment, text: String, images: [ComposeImage],
                            root: StrongRef?, parent: StrongRef?, quote: PostView?) async throws -> StrongRef {
        let finalText = segment.hasSpoiler && !text.isEmpty ? "||\(text)||" : text
        let transport = session.transport
        let facets = await RichText.detectFacets(in: finalText) { handle in
            try? await BskyAPI.resolveHandle(transport, handle: handle)
        }

        var record: [String: JSONValue] = [
            "$type": .string("app.bsky.feed.post"),
            "text": .string(finalText),
            "createdAt": .string(isoNow()),
        ]
        if !facets.isEmpty, let data = try? JSONEncoder().encode(facets),
           let json = try? JSONDecoder().decode(JSONValue.self, from: data) {
            record["facets"] = json
        }
        if segment.mediaSensitive {
            record["labels"] = .object([
                "$type": .string("com.atproto.label.defs#selfLabels"),
                "values": .array([.object(["val": .string("graphic-media")])]),
            ])
        }
        if let root, let parent {
            record["reply"] = .object([
                "root": .object(["uri": .string(root.uri), "cid": .string(root.cid)]),
                "parent": .object(["uri": .string(parent.uri), "cid": .string(parent.cid)]),
            ])
        }

        // Embeds: images and/or quote.
        var imagesEmbed: JSONValue? = nil
        if !images.isEmpty {
            var arr: [JSONValue] = []
            for img in images {
                let blob = try await session.withAuthRetry { t in
                    try await BskyAPI.uploadBlob(t, data: img.data, mimeType: "image/jpeg")
                }
                arr.append(.object([
                    "image": blob,
                    "alt": .string(img.alt),
                    "aspectRatio": .object(["width": .int(Int(img.image.size.width)), "height": .int(Int(img.image.size.height))]),
                ]))
            }
            imagesEmbed = .object(["$type": .string("app.bsky.embed.images"), "images": .array(arr)])
        }
        if let quote {
            let recordEmbed: JSONValue = .object([
                "$type": .string("app.bsky.embed.record"),
                "record": .object(["uri": .string(quote.uri), "cid": .string(quote.cid)]),
            ])
            if let imagesEmbed {
                record["embed"] = .object([
                    "$type": .string("app.bsky.embed.recordWithMedia"),
                    "record": recordEmbed,
                    "media": imagesEmbed,
                ])
            } else {
                record["embed"] = recordEmbed
            }
        } else if let imagesEmbed {
            record["embed"] = imagesEmbed
        }

        let res = try await session.withAuthRetry { [record] t in
            try await BskyAPI.createRecord(t, repo: did, collection: "app.bsky.feed.post", record: .object(record))
        }
        return StrongRef(uri: res.uri, cid: res.cid)
    }
}

/// Character counter ring (artsky CharacterCountWithCircle).
struct CharCountRing: View {
    let remaining: Int
    let total: Int

    var body: some View {
        ZStack {
            Circle().stroke(.quaternary, lineWidth: 3)
            Circle()
                .trim(from: 0, to: min(1, CGFloat(total - remaining) / CGFloat(total)))
                .stroke(remaining < 0 ? Color.red : (remaining < 30 ? .orange : Color.accentColor),
                        style: StrokeStyle(lineWidth: 3, lineCap: .round))
                .rotationEffect(.degrees(-90))
            if remaining < 30 {
                Text("\(remaining)")
                    .font(.system(size: 9, weight: .bold))
                    .foregroundStyle(remaining < 0 ? .red : .secondary)
            }
        }
        .frame(width: 26, height: 26)
        .accessibilityLabel("\(remaining) characters remaining")
    }
}
