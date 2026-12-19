import SwiftUI
import UniformTypeIdentifiers

/// Use the AppView snapshot. Decline labels we can't fully interpret.
enum PostImagePolicy {
    static func allows(_ post: PostView) -> Bool {
        guard safe(post.author, post.record, post.labels), safeLink(post.embed) else { return false }
        if post.embed?.record != nil || post.record?.embed?.recordUri != nil {
            guard let q = post.embed?.quotedRecord, !q.isBlocked, !q.isNotFound, !q.isDetached,
                  let author = q.author, safe(author, q.value, q.labels),
                  q.embeds?.allSatisfy({ safeLink($0) }) != false else { return false }
        }
        return !post.text.isEmpty || !media(post).isEmpty || post.embed?.quotedRecord != nil || link(post) != nil
    }

    private static func safe(_ author: ProfileViewBasic, _ record: PostRecord?, _ labels: [ATLabel]?) -> Bool {
        record != nil && author.viewer?.blockedBy != true && author.viewer?.blocking == nil &&
        author.viewer?.muted != true && author.labels?.isEmpty != false && labels?.isEmpty != false &&
        record?.labels?.values?.isEmpty != false
    }

    private static func safeLink(_ embed: EmbedView?) -> Bool {
        embed?.external?.labels?.isEmpty != false && embed?.media?.external?.labels?.isEmpty != false
    }

    static func text(_ source: String) -> String {
        guard source.contains("||") else { return source }
        return RichText.spoilerSegments(source).map { $0.isSpoiler ? "████" : $0.text }.joined()
    }

    static func link(_ post: PostView) -> EmbedExternalView? {
        guard let external = post.embed?.external ?? post.embed?.media?.external,
              let url = URL(string: external.uri), let scheme = url.scheme?.lowercased(),
              ["http", "https"].contains(scheme), url.host != nil else { return nil }
        return external
    }

    static func media(_ post: PostView) -> [String] {
        guard let embed = post.embed else { return [] }
        let photos = embed.media?.allImages ?? embed.allImages
        if !photos.isEmpty { return photos.prefix(4).compactMap { $0.thumb ?? $0.fullsize } }
        return [embed.media?.thumbnail ?? embed.thumbnail].compactMap { $0 }
    }
}

private struct PostPNG: Transferable {
    let data: Data
    static var transferRepresentation: some TransferRepresentation {
        DataRepresentation(exportedContentType: .png) { $0.data }.suggestedFileName("AppleSky.png")
    }
}

struct PostImageSheet: View {
    let post: PostView
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var scheme
    @State private var dark = false
    @State private var portrait = false
    @State private var avatar: UIImage?
    @State private var photos: [UIImage] = []
    @State private var preview: UIImage?
    @State private var png: PostPNG?
    @State private var loading = true
    @State private var saving = false
    @State private var message: String?

    var body: some View {
        NavigationStack {
            VStack(spacing: 18) {
                if !PostImagePolicy.allows(post) {
                    ContentUnavailableView("Image sharing unavailable", systemImage: "photo",
                        description: Text("This post or an attachment is restricted or unavailable. You can still share the link."))
                } else if loading {
                    ProgressView().frame(maxHeight: .infinity)
                } else if let preview, let png {
                    Image(uiImage: preview).resizable().scaledToFit()
                        .clipShape(RoundedRectangle(cornerRadius: 14))
                        .frame(maxHeight: .infinity)
                        .accessibilityLabel("Preview by @\(post.author.handle)")
                    Picker("Format", selection: $portrait) {
                        Text("Card").tag(false)
                        Text("Story").tag(true)
                    }.pickerStyle(.segmented)
                    Picker("Appearance", selection: $dark) {
                        Text("Day").tag(false)
                        Text("Night").tag(true)
                    }.pickerStyle(.segmented)
                    HStack {
                        Button("Save", systemImage: "square.and.arrow.down") {
                            saving = true
                            Task {
                                defer { saving = false }
                                do {
                                    try await MediaSave.save(image: preview)
                                    message = "Saved to Photos."
                                } catch { message = "Couldn’t save. Check Photos access and available storage." }
                            }
                        }.disabled(saving).buttonStyle(.bordered)
                        ShareLink(item: png, preview: SharePreview("Post by @\(post.author.handle)", image: Image(uiImage: preview))) {
                            Label("Share image", systemImage: "square.and.arrow.up")
                        }.buttonStyle(.borderedProminent)
                    }
                } else {
                    ContentUnavailableView("Image unavailable", systemImage: "photo", description: Text("Try again or share the post link."))
                }
            }
            .padding()
            .navigationTitle("Share as image").navigationBarTitleDisplayMode(.inline)
            .toolbar { Button("Done") { dismiss() } }
            .alert(message ?? "", isPresented: Binding(get: { message != nil }, set: { if !$0 { message = nil } })) {
                Button("OK") { message = nil }
            }
            .task {
                defer { loading = false }
                guard PostImagePolicy.allows(post) else { return }
                dark = scheme == .dark
                avatar = await load(post.author.avatar, width: 76)
                var images: [UIImage] = []
                for source in PostImagePolicy.media(post) {
                    guard !Task.isCancelled, let image = await load(source, width: 480) else { return }
                    images.append(image)
                }
                guard !Task.isCancelled else { return }
                photos = images
                render()
            }
            .onChange(of: dark) { if !loading { render() } }
            .onChange(of: portrait) { if !loading { render() } }
        }
    }

    private func load(_ source: String?, width: CGFloat) async -> UIImage? {
        guard let source, let url = URL(string: source), url.scheme == "https" else { return nil }
        return await ImageLoader.shared.image(for: url, targetWidth: width)
    }

    private func render() {
        let result = PostImageRenderer(post: post, avatar: avatar, photos: photos,
                                       dark: dark, portrait: portrait).render()
        preview = result?.image
        png = result.map { PostPNG(data: $0.data) }
    }
}

/// Rendering is synchronous and only uses already-loaded images, even when switching styles.
@MainActor
struct PostImageRenderer {
    let post: PostView
    let avatar: UIImage?
    let photos: [UIImage]
    let dark: Bool
    let portrait: Bool

    func render() -> (image: UIImage, data: Data)? {
        guard PostImagePolicy.allows(post), photos.count == PostImagePolicy.media(post).count else { return nil }
        let renderer = ImageRenderer(content: card.environment(\.colorScheme, dark ? .dark : .light)
            .environment(\.dynamicTypeSize, .medium))
        renderer.scale = 3
        guard let snapshot = renderer.uiImage else { return nil }
        let background = LinearGradient(colors: dark ? [Color.indigo, .black] : [Color(red: 0.66, green: 0.91, blue: 1), .indigo],
                                        startPoint: .topLeading, endPoint: .bottomTrailing)
        let art = Image(uiImage: snapshot).resizable().scaledToFit()
            .frame(width: 324, height: portrait ? 604 : snapshot.size.height)
            .padding(18).background(background)
        let output = ImageRenderer(content: art)
        output.scale = 3
        guard let image = output.uiImage, let data = image.pngData() else { return nil }
        return (image, data)
    }

    private var card: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                if let avatar {
                    Image(uiImage: avatar).resizable().scaledToFill().frame(width: 44, height: 44).clipShape(Circle())
                }
                VStack(alignment: .leading) {
                    Text(verbatim: post.author.name).font(.headline)
                    Text(verbatim: "@\(post.author.handle)").font(.subheadline).foregroundStyle(.secondary)
                }
            }
            if !post.text.isEmpty { Text(verbatim: PostImagePolicy.text(post.text)).font(.body) }
            if !photos.isEmpty {
                Grid(horizontalSpacing: 3, verticalSpacing: 3) {
                    ForEach(0..<((photos.count + 1) / 2), id: \.self) { row in
                        GridRow {
                            ForEach(row * 2..<min(row * 2 + 2, photos.count), id: \.self) { index in
                                Image(uiImage: photos[index]).resizable().scaledToFit()
                                    .frame(width: photos.count == 1 ? 286 : 141, height: photos.count == 1 ? 216 : 126)
                            }
                        }
                    }
                }.clipShape(RoundedRectangle(cornerRadius: 10))
            }
            if let link = PostImagePolicy.link(post) {
                VStack(alignment: .leading, spacing: 4) {
                    if let title = link.title, !title.isEmpty {
                        Text(verbatim: PostImagePolicy.text(title)).font(.headline).lineLimit(3)
                    }
                    Text(verbatim: link.uri).font(.footnote).foregroundStyle(.secondary).lineLimit(2)
                }
                .padding(10).frame(maxWidth: .infinity, alignment: .leading)
                .background(.quaternary, in: RoundedRectangle(cornerRadius: 10))
            }
            if let quote = post.embed?.quotedRecord, let author = quote.author {
                VStack(alignment: .leading, spacing: 5) {
                    Text(verbatim: "@\(author.handle)").bold()
                    Text(verbatim: PostImagePolicy.text(quote.value?.text ?? ""))
                    if quote.embeds?.isEmpty == false { Label("Attachment", systemImage: "paperclip") }
                }.font(.subheadline).padding(12).frame(maxWidth: .infinity, alignment: .leading)
                    .overlay(RoundedRectangle(cornerRadius: 12).stroke(.secondary.opacity(0.35)))
            }
            Divider()
            HStack {
                Text("Bluesky").bold()
                Spacer()
                if let raw = post.record?.createdAt, let date = parseISODate(raw) {
                    Text(date.formatted(date: .abbreviated, time: .shortened))
                }
            }.font(.caption).foregroundStyle(.secondary)
        }
        .fixedSize(horizontal: false, vertical: true)
        .padding(18).frame(width: 324, alignment: .leading)
        .foregroundStyle(dark ? Color.white : .black)
        .background(dark ? Color(white: 0.10) : .white, in: RoundedRectangle(cornerRadius: 20))
    }
}
