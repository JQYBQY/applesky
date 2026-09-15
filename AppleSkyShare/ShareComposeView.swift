import SwiftUI

/// The composer inside the share sheet: text, the shared images with alt text, and Post.
/// Deliberately smaller than the in-app composer — threads, video and reply controls belong
/// in the app, and this needs to open instantly on a memory-capped extension budget.
struct ShareComposeView: View {
    let payload: SharePayload
    var onDone: () -> Void
    var onCancel: () -> Void

    @State private var session = SessionStore()
    @State private var text = ""
    @State private var images: [ShareImage] = []
    @State private var alts: [UUID: String] = [:]
    @State private var posting = false
    @State private var error: String?
    @State private var preparing = true
    @State private var altEditing: ShareImage?
    @State private var languages = PostLanguages.current

    struct ShareImage: Identifiable, Equatable {
        let id = UUID()
        var data: Data
        var image: UIImage
        var pixelSize: CGSize
    }

    private var remaining: Int { 300 - text.count }
    private var canPost: Bool {
        !posting && session.isLoggedIn && remaining >= 0
            && (!text.trimmingCharacters(in: .whitespaces).isEmpty || !images.isEmpty)
    }

    var body: some View {
        NavigationStack {
            Group {
                if !session.isLoggedIn {
                    signedOut
                } else {
                    composer
                }
            }
            .navigationTitle("Share to AppleSky")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { onCancel() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button(posting ? "Posting…" : "Post") { Task { await post() } }
                        .disabled(!canPost)
                }
            }
            .sheet(item: $altEditing) { image in
                AltSheet(text: Binding(
                    get: { alts[image.id] ?? "" },
                    set: { alts[image.id] = $0 }))
            }
            .task { await prepare() }
        }
    }

    private var signedOut: some View {
        ContentUnavailableView {
            Label("Not signed in", systemImage: "person.crop.circle.badge.exclamationmark")
        } description: {
            Text("Open AppleSky and sign in first. If you're already signed in, this build was signed without the Keychain Sharing entitlement, which sharing needs.")
        }
    }

    private var composer: some View {
        VStack(spacing: 0) {
            TextEditor(text: $text)
                .font(.body)
                .padding(8)
                .overlay(alignment: .topLeading) {
                    if text.isEmpty {
                        Text("Say something…")
                            .foregroundStyle(.tertiary)
                            .padding(.top, 16)
                            .padding(.leading, 13)
                            .allowsHitTesting(false)
                    }
                }

            if preparing {
                ProgressView("Preparing images…").padding()
            } else if !images.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(images) { img in
                            ZStack(alignment: .topTrailing) {
                                Image(uiImage: img.image)
                                    .resizable()
                                    .scaledToFill()
                                    .frame(width: 84, height: 84)
                                    .clipShape(RoundedRectangle(cornerRadius: 10))
                                Button {
                                    images.removeAll { $0.id == img.id }
                                } label: {
                                    Image(systemName: "xmark.circle.fill")
                                        .foregroundStyle(.white, .black.opacity(0.6))
                                }
                                .padding(3)
                            }
                            .overlay(alignment: .bottomLeading) {
                                Button((alts[img.id] ?? "").isEmpty ? "+ALT" : "ALT ✓") { altEditing = img }
                                    .font(.caption2.bold())
                                    .padding(3)
                                    .background(.black.opacity(0.55), in: Capsule())
                                    .foregroundStyle(.white)
                                    .padding(3)
                            }
                        }
                    }
                    .padding(.horizontal, 12)
                }
                .frame(height: 100)
            }

            HStack {
                if let error {
                    Text(error).font(.caption2).foregroundStyle(.red).lineLimit(2)
                } else if let handle = session.active?.handle {
                    Text("Posting as @\(handle)").font(.caption2).foregroundStyle(.secondary)
                }
                Spacer()
                Text("\(remaining)")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(remaining < 0 ? .red : .secondary)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
        }
    }

    private func prepare() async {
        text = payload.text
        for data in payload.images.prefix(4) {
            guard let encoded = await UploadEncoder.encodedImage(from: data),
                  let ui = UIImage(data: encoded.data) else { continue }
            images.append(ShareImage(data: encoded.data, image: ui, pixelSize: encoded.pixelSize))
        }
        preparing = false
    }

    private func post() async {
        guard let did = session.activeDid else { return }
        posting = true
        defer { posting = false }
        error = nil
        do {
            let transport = session.transport
            let body = text.trimmingCharacters(in: .whitespacesAndNewlines)
            let facets = await RichText.detectFacets(in: body) { handle in
                try? await BskyAPI.resolveHandle(transport, handle: handle)
            }
            var record: [String: JSONValue] = [
                "$type": .string("app.bsky.feed.post"),
                "text": .string(body),
                "createdAt": .string(isoNow()),
                "langs": .array(languages.map { .string($0) }),
            ]
            if !facets.isEmpty, let data = try? JSONEncoder().encode(facets),
               let json = try? JSONDecoder().decode(JSONValue.self, from: data) {
                record["facets"] = json
            }
            if !images.isEmpty {
                var arr: [JSONValue] = []
                for img in images {
                    let blob = try await session.withAuthRetry { t in
                        try await BskyAPI.uploadBlob(t, data: img.data, mimeType: "image/jpeg")
                    }
                    arr.append(.object([
                        "image": blob,
                        "alt": .string(alts[img.id] ?? ""),
                        "aspectRatio": .object(["width": .int(Int(img.pixelSize.width)),
                                                "height": .int(Int(img.pixelSize.height))]),
                    ]))
                }
                record["embed"] = .object(["$type": .string("app.bsky.embed.images"),
                                           "images": .array(arr)])
            }
            _ = try await session.withAuthRetry { [record] t in
                try await BskyAPI.createRecord(t, repo: did, collection: "app.bsky.feed.post",
                                               record: .object(record))
            }
            onDone()
        } catch let e as XRPCError {
            self.error = e.message ?? e.code ?? "Couldn't post."
        } catch {
            self.error = error.localizedDescription
        }
    }
}

private struct AltSheet: View {
    @Binding var text: String
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            VStack {
                TextEditor(text: $text)
                    .frame(minHeight: 120)
                    .padding(6)
                    .background(.background.secondary, in: RoundedRectangle(cornerRadius: 10))
                Spacer()
            }
            .padding()
            .navigationTitle("Alt text")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
        }
        .presentationDetents([.medium])
    }
}

/// The extension writes `langs` too, for the same reason the app does. It can't see the
/// app's saved choice (extensions get their own defaults, and sharing a suite would mean an
/// App Group entitlement this deliberately avoids), so it goes by the device language.
enum PostLanguages {
    static var current: [String] {
        if let saved = UserDefaults.standard.stringArray(forKey: "postLanguage"), !saved.isEmpty { return saved }
        let device = Locale.preferredLanguages.prefix(2)
            .compactMap { Locale(identifier: $0).language.languageCode?.identifier }
        return device.isEmpty ? ["en"] : Array(Set(device)).sorted()
    }
}
