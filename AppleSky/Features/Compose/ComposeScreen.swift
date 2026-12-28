import SwiftUI
import PhotosUI
import CoreTransferable
import UniformTypeIdentifiers

/// What the composer was opened for. Replies, quotes, drafts and content shared in from other
/// apps all land here, so there is exactly one composer in the app rather than a full one for
/// new posts and a cut-down one for replies.
struct ComposeRequest: Identifiable, Equatable {
    let id = UUID()
    var replyingTo: PostView? = nil
    var quoting: PostView? = nil
    var initialText = ""
    var watchNewTopic = false
    var community: ForumSpace?
    var forumReply = false
    /// Images handed over by the share extension, already JPEG-encoded.
    var sharedImages: [Data] = []
    var sharedVideo: URL? = nil
    var draft: Draft? = nil

    static func == (l: ComposeRequest, r: ComposeRequest) -> Bool { l.id == r.id }
}

/// A movie picked from Photos, copied somewhere we control before we touch it.
struct PickedMovie: Transferable {
    let url: URL

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(contentType: .movie) { movie in
            SentTransferredFile(movie.url)
        } importing: { received in
            let copy = FileManager.default.temporaryDirectory
                .appendingPathComponent("applesky-pick-\(UUID().uuidString).mov")
            try? FileManager.default.removeItem(at: copy)
            try FileManager.default.copyItem(at: received.file, to: copy)
            return PickedMovie(url: copy)
        }
    }
}

/// Post composer: thread segments, up to 10 images in one post, video, link cards,
/// ||spoiler|| wrap, sensitive-media self-label, reply controls, drafts, 300-char ring.
@MainActor
struct ComposeScreen: View {
    var request: ComposeRequest

    @Environment(SessionStore.self) private var session
    @Environment(\.dismiss) private var dismiss

    struct Segment: Identifiable {
        let id = UUID()
        // Keep the plan with its inputs. All SwiftUI consumers read the same
        // partition, including when a draft is restored or a mention is completed.
        private(set) var plan: ForumPostPlan
        var text: String {
            didSet { plan = ForumPostPlan(text, spoiler: hasSpoiler) }
        }
        var hasSpoiler: Bool {
            didSet { plan = ForumPostPlan(text, spoiler: hasSpoiler) }
        }

        init(text: String = "", hasSpoiler: Bool = false, mediaSensitive: Bool = false) {
            self.text = text
            self.hasSpoiler = hasSpoiler
            self.mediaSensitive = mediaSensitive
            plan = ForumPostPlan(text, spoiler: hasSpoiler)
        }

        var images: [ComposeImage] = []
        var video: ComposeVideo?
        /// Auto-detected link card for the first link in the text.
        var link: LinkCard?
        /// Links the user explicitly removed, so detection doesn't put them straight back.
        var refusedLinks: Set<String> = []
        var mediaSensitive = false

        /// Bluesky allows one kind of media per post.
        var hasMedia: Bool { !images.isEmpty || video != nil }

        func charactersRemaining(autoThread: Bool) -> Int {
            let count = autoThread ? (plan.parts.last?.count ?? text.count) : text.count
            return ForumPostPlan.limit - count - (hasSpoiler && count > 0 ? 4 : 0)
        }

        // Count without allocating attachment-bearing segments or UUIDs. Manual
        // mode keeps even an invalid, unsplittable draft as one editable post.
        func postCount(autoThread: Bool) -> Int {
            if plan.parts.isEmpty { return autoThread ? 0 : 1 }
            if plan.parts.count == 1 && plan.parts[0].isEmpty && !hasMedia && link == nil { return 0 }
            return autoThread ? plan.parts.count : 1
        }
    }

    struct ComposeImage: Identifiable {
        let id = UUID()
        var data: Data
        var image: UIImage
        var pixelSize: CGSize
        var alt = ""
        /// Set when the image came from a draft, so re-saving reuses the file.
        var draftFile: String?
    }

    struct ComposeVideo: Identifiable {
        let id = UUID()
        var url: URL
        var poster: UIImage?
        var pixelSize: CGSize
        var duration: Double
        var byteCount: Int
        var alt = ""
        var draftFile: String?
        /// WebVTT subtitle tracks, keyed by language.
        var captions: [ComposeCaption] = []
        /// `presentation: "gif"` — tells clients to loop it silently like a GIF instead of
        /// showing player controls. Right for a short soundless clip, wrong for a video.
        var loopsLikeGif = false
    }

    struct ComposeCaption: Identifiable, Equatable {
        let id = UUID()
        var lang: String
        var filename: String
        var data: Data
    }

    static let maxChars = ForumPostPlan.limit
    /// `embed.gallery` allows 20, but its own description tells authoring clients to hold
    /// at 10, and that's what every other Bluesky client offers.
    static let maxImages = 10

    @State private var segments = [Segment()]
    @State private var current = 0
    @State private var pickerItems: [PhotosPickerItem] = []
    @State private var videoItem: PhotosPickerItem?
    @State private var posting = false
    @State private var community: ForumSpace?
    @State private var forumDraft = false
    @State private var confirmed: [StrongRef] = []
    @State private var publishingAccount: String?
    @State private var pending: [Segment] = []
    @State private var closePartial = false
    @State private var reviewingBreaks = false
    @State private var busyMessage: String?
    @State private var uploadProgress: Double = 0
    @State private var error: String?
    @State private var toolbarNotice: String?
    @State private var mentionSuggestions: [ProfileViewBasic] = []
    @State private var altEditing: AltTarget?
    @State private var altDraft = ""
    @State private var importingCaptions = false
    @State private var showingDrafts = false
    @State private var showingReplyControls = false
    @State private var confirmDiscard = false
    @State private var gate = ReplyGate()
    @State private var quotesDisabled = false
    @State private var languages = PostLanguages.current
    @State private var draftId = UUID()
    @State private var linkTask: Task<Void, Never>?
    @FocusState private var focused: Bool

    /// Which attachment's alt text the sheet is editing.
    enum AltTarget: Identifiable, Equatable {
        case image(UUID)
        case video
        var id: String { if case .image(let id) = self { "image-\(id)" } else { "video" } }
    }

    private var segment: Segment { segments[current] }
    private var autoThread: Bool { request.watchNewTopic || request.forumReply || forumDraft || community != nil }
    private var postCount: Int { segments.reduce(0) { $0 + $1.postCount(autoThread: autoThread) } }
    private var remaining: Int { segment.charactersRemaining(autoThread: autoThread) }
    private func expanded(_ seg: Segment) -> [Segment] {
        let parts = seg.plan.parts
        let cardIndex = seg.link.flatMap { card in parts.firstIndex { $0.contains(card.uri) } } ?? 0
        return parts.enumerated().map { i, text in
            var result = i == 0 ? seg : Segment(hasSpoiler: seg.hasSpoiler)
            result.text = text
            result.link = i == cardIndex ? seg.link : nil
            return result
        }
    }
    private var outgoing: [Segment] {
        segments.flatMap { autoThread ? expanded($0) : [$0] }.filter {
            !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || $0.hasMedia || $0.link != nil
        }
    }
    private var isReply: Bool { request.replyingTo != nil }
    private var hasContent: Bool {
        segments.contains { !$0.text.trimmingCharacters(in: .whitespaces).isEmpty || $0.hasMedia || $0.link != nil }
    }
    private var canPost: Bool {
        !posting && postCount > 0 && segments.allSatisfy {
            let result = $0.plan
            return result.issue == nil && (autoThread || result.parts.count == 1)
        }
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                if segments.count > 1 { segmentPicker }
                editor
                if autoThread && postCount > 1 {
                    Button { focused = false; reviewingBreaks = true } label: {
                        Label("Review \(postCount) Bluesky posts", systemImage: "text.insert")
                            .font(.subheadline.bold()).frame(maxWidth: .infinity, minHeight: 40)
                    }.foregroundStyle(.blue).background(.blue.opacity(0.07))
                }
                Divider()
                attachments
                if let busyMessage { progressBar(busyMessage) }
                toolbar
            }
            .disabled(posting || !confirmed.isEmpty)
            .navigationTitle(title)
            .alert("Stop publishing?", isPresented: $closePartial) {
                Button("Keep open", role: .cancel) {}
                Button("Close", role: .destructive) { dismiss() }
            } message: {
                Text("The first \(confirmed.count) posts are already public. Closing discards the remaining unsent text.")
            }
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { toolbarItems }
            .sheet(isPresented: $reviewingBreaks) {
                NavigationStack {
                    ScrollView {
                        let parts = outgoing
                        LazyVStack(alignment: .leading, spacing: 12) {
                            ForEach(parts.indices, id: \.self) { index in
                                let item = parts[index]
                                let content = item.hasSpoiler && !item.text.isEmpty ? "||\(item.text)||" : item.text
                                previewPart(content, number: index + 1, total: parts.count)
                                if item.hasMedia { Label("Attached media", systemImage: "photo.on.rectangle").font(.caption) }
                                if let link = item.link { Label(link.uri, systemImage: "link").font(.caption) }
                            }
                        }.padding()
                    }
                    .navigationTitle("Bluesky post breaks").navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .confirmationAction) { Button("Done") { reviewingBreaks = false } }
                    }
                }
            }
            .sheet(item: $altEditing) { target in
                AltTextSheet(text: $altDraft) { setAltText(altDraft, for: target) }
            }
            .fileImporter(isPresented: $importingCaptions,
                          allowedContentTypes: [.init(filenameExtension: "vtt") ?? .plainText],
                          allowsMultipleSelection: true) { result in
                importCaptions(result)
            }
            .sheet(isPresented: $showingDrafts) {
                DraftsSheet { draft in restore(draft) }
            }
            .sheet(isPresented: $showingReplyControls) {
                ReplyControlsSheet(gate: $gate, quotesDisabled: $quotesDisabled)
            }
            .confirmationDialog("Discard this post?", isPresented: $confirmDiscard, titleVisibility: .visible) {
                Button("Save draft") { saveDraft(); dismiss() }
                Button("Discard", role: .destructive) { dismiss() }
                Button("Keep editing", role: .cancel) {}
            }
            .onChange(of: pickerItems) { Task { await loadPickedImages() } }
            .onChange(of: videoItem) { Task { await loadPickedVideo() } }
            .task { await setUp() }
        }
        .interactiveDismissDisabled(hasContent)
    }

    private var title: String {
        if isReply { return "Reply" }
        if request.quoting != nil { return "Quote post" }
        return segments.count > 1 ? "Thread" : "New post"
    }

    @ToolbarContentBuilder
    private var toolbarItems: some ToolbarContent {
        ToolbarItem(placement: .cancellationAction) {
            Button("Cancel") {
                if !confirmed.isEmpty { closePartial = true }
                else if hasContent { confirmDiscard = true } else { dismiss() }
            }.disabled(posting)
        }
        ToolbarItem(placement: .confirmationAction) {
            Button(posting ? "Posting…" : (!confirmed.isEmpty ? "Resume" : (postCount > 1 ? "Post \(postCount)" : (isReply ? "Reply" : "Post")))) {
                Task { await post() }
            }
            .buttonStyle(.glassProminent)
            .disabled(!canPost)
        }
    }

    // MARK: Setup

    private func setUp() async {
        community = request.community
        if let draft = request.draft {
            restore(draft)
        } else {
            segments[0].text = request.initialText
            for data in request.sharedImages {
                guard let encoded = await UploadEncoder.encodedImage(from: data),
                      let ui = UIImage(data: encoded.data) else { continue }
                segments[0].images.append(ComposeImage(data: encoded.data, image: ui, pixelSize: encoded.pixelSize))
            }
            if let video = request.sharedVideo { await attachVideo(from: video) }
            if !request.initialText.isEmpty { detectLink() }
        }
        focused = true
    }

    // MARK: Editor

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
                if segments.count > 1 {
                    Button(role: .destructive) {
                        removeSegment()
                    } label: {
                        Image(systemName: "trash").font(.caption)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
        }
    }

    private var editor: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 8) {
                if let replying = request.replyingTo {
                    replyingHeader(replying)
                    if request.forumReply && replying.discussionChannel != nil {
                        Text("Public reply in this community’s Bluesky discussion.").font(.footnote).foregroundStyle(.secondary)
                    }
                }
                else {
                    destinationPicker
                    if autoThread && current == 0 {
                        RelatedDraftDiscussions(text: segment.text)
                    }
                }
                if !confirmed.isEmpty {
                    Text("\(confirmed.count) of \(pending.count) published. Resume to send the rest.").font(.callout.bold())
                }

                TextEditor(text: Binding(get: { segments[current].text }, set: { segments[current].text = $0 }))
                    .focused($focused)
                    .font(.body)
                    .scrollContentBackground(.hidden)
                    .frame(minHeight: 120)
                    .overlay(alignment: .topLeading) {
                        if segment.text.isEmpty {
                            Text(isReply ? "Write a reply…" : "What's on your easel?")
                                .foregroundStyle(.tertiary)
                                .padding(.top, 8)
                                .padding(.leading, 5)
                                .allowsHitTesting(false)
                        }
                    }
                    .onChange(of: segments[current].text) {
                        updateMentionSuggestions()
                        detectLink()
                    }

                if !mentionSuggestions.isEmpty { mentionRow }
                if autoThread { breakPreview }
                else if remaining >= 0 && (segment.plan.issue != nil || segment.plan.parts.count > 1) {
                    Text("Over Bluesky’s byte limit. Split this post using +.").foregroundStyle(.red)
                }

                if let quoting = request.quoting {
                    QuotedPostCard(record: EmbedRecordView(type: nil, uri: quoting.uri, cid: quoting.cid,
                                                           author: quoting.author, value: quoting.record,
                                                           labels: nil, embeds: quoting.embed.map { [$0] },
                                                           indexedAt: quoting.indexedAt, record: nil))
                }
            }
            .padding(12)
        }
    }

    @ViewBuilder private var destinationPicker: some View {
        let saved = session.activeDid.map(ForumSpaceBookmarks.list) ?? []
        let groups = saved.filter { $0.network == .groups && $0.did != request.community?.did }
        if autoThread || !groups.isEmpty || request.community != nil {
            Menu {
                Button("No community") { community = nil }
                if let space = request.community { Button("@" + space.handle) { community = space } }
                ForEach(groups) { space in Button("@" + space.handle) { community = space } }
            } label: {
                Label(community.map { "@" + $0.handle } ?? "No community", systemImage: "person.3")
                    .font(.subheadline.bold()).foregroundStyle(.blue)
            }
            if community != nil {
                Text("Public on Bluesky. Anyone can read this discussion, including people outside the group.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder private func previewPart(_ content: String, number: Int, total: Int) -> some View {
        if number > 1 {
            HStack {
                Rectangle().frame(height: 1)
                Text("Bluesky post break").fixedSize()
                Rectangle().frame(height: 1)
            }.font(.caption.bold()).foregroundStyle(.blue)
        }
        Text("Post \(number) of \(total) · \(content.count)/300")
            .font(.caption.bold()).foregroundStyle(.blue)
        Text(verbatim: content).fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder private var breakPreview: some View {
        let preview = segment.plan
        if let issue = preview.issue {
            Label(issue, systemImage: "exclamationmark.triangle").font(.callout).foregroundStyle(.red)
        } else if preview.parts.count > 1 {
            let offset = segments.prefix(current).reduce(0) { $0 + $1.postCount(autoThread: autoThread) }
            let total = postCount
            VStack(alignment: .leading, spacing: 10) {
                Label("Bluesky thread preview", systemImage: "text.alignleft").font(.headline)
                Text("Add a paragraph break to move a split, or edit these posts separately. Each post replies to the previous one.")
                    .font(.footnote).foregroundStyle(.secondary)
                if preview.forcedBreak {
                    Text("A long stretch of text has no word break. Check the split below.").foregroundStyle(.orange).font(.footnote)
                }
                Button("Edit as separate posts", systemImage: "scissors") {
                    let parts = expanded(segment)
                    segments.replaceSubrange(current...current, with: parts)
                }.font(.subheadline.bold())
                ForEach(Array(preview.parts.enumerated()), id: \.offset) { index, part in
                    let content = segment.hasSpoiler ? "||\(part)||" : part
                    previewPart(content, number: offset + index + 1, total: total)
                }
            }
            .padding(12).background(.blue.opacity(0.06), in: RoundedRectangle(cornerRadius: 14))
            .accessibilityIdentifier("forum-thread-preview")
        } else {
            Text("Bluesky · \(Self.maxChars - remaining)/300 · Longer text splits into a thread automatically.")
                .font(.footnote).foregroundStyle(remaining < 30 ? Color.blue : .secondary)
        }
    }

    private func replyingHeader(_ post: PostView) -> some View {
        HStack(alignment: .top, spacing: 8) {
            AvatarView(url: post.author.avatar, size: 26)
            VStack(alignment: .leading, spacing: 2) {
                Text("Replying to \(post.author.name)").font(.caption).foregroundStyle(.secondary)
                if !post.text.isEmpty {
                    Text(post.text).font(.caption).foregroundStyle(.secondary).lineLimit(3)
                }
            }
            Spacer()
        }
        .padding(.bottom, 4)
    }

    private var mentionRow: some View {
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

    // MARK: Attachments

    @ViewBuilder
    private var attachments: some View {
        if !segment.images.isEmpty { imageStrip }
        if let video = segment.video { videoRow(video) }
        if let link = segment.link { linkRow(link) }
    }

    private var imageStrip: some View {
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
                            altDraft = img.alt
                            altEditing = .image(img.id)
                        }
                        .font(.caption2.bold())
                        .padding(3)
                        .background(.black.opacity(0.55), in: Capsule())
                        .foregroundStyle(img.alt.isEmpty ? .white : .green)
                        .padding(3)
                    }
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
        }
    }

    private func videoRow(_ video: ComposeVideo) -> some View {
        HStack(spacing: 10) {
            ZStack {
                if let poster = video.poster {
                    Image(uiImage: poster).resizable().scaledToFill()
                } else {
                    Rectangle().fill(.quaternary)
                }
                Image(systemName: "play.circle.fill").font(.title2).foregroundStyle(.white)
            }
            .frame(width: 84, height: 84)
            .clipShape(RoundedRectangle(cornerRadius: 10))

            VStack(alignment: .leading, spacing: 4) {
                Text("Video · \(Int(video.duration))s · \(formatBytes(video.byteCount))")
                    .font(.caption)
                Button(video.alt.isEmpty ? "Add alt text" : "Alt text ✓") {
                    altDraft = video.alt
                    altEditing = .video
                }
                    .font(.caption2.bold())
            }
            Spacer()
            Button {
                if let url = segments[current].video?.url { try? FileManager.default.removeItem(at: url) }
                segments[current].video = nil
            } label: {
                Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }

    private func linkRow(_ link: LinkCard) -> some View {
        HStack(spacing: 10) {
            if let data = link.thumbData, let ui = UIImage(data: data) {
                Image(uiImage: ui).resizable().scaledToFill()
                    .frame(width: 56, height: 56)
                    .clipShape(RoundedRectangle(cornerRadius: 8))
            } else {
                RoundedRectangle(cornerRadius: 8).fill(.quaternary)
                    .frame(width: 56, height: 56)
                    .overlay(Image(systemName: "link").foregroundStyle(.secondary))
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(link.title).font(.caption.bold()).lineLimit(1)
                Text(link.host).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer()
            Button {
                segments[current].refusedLinks.insert(link.uri)
                segments[current].link = nil
            } label: {
                Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
            }
        }
        .padding(10)
        .background(.background.secondary, in: RoundedRectangle(cornerRadius: 12))
        .padding(.horizontal, 12)
        .padding(.bottom, 8)
    }

    private func progressBar(_ message: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                if posting { SendingIndicator() }
                else { ProgressView().controlSize(.small) }
                Text(message).font(.subheadline.weight(.medium))
            }
            if uploadProgress > 0 { ProgressView(value: uploadProgress) }
        }
        .padding(.horizontal, 14)
        .padding(.bottom, 4)
    }

    // MARK: Toolbar

    private var toolbar: some View {
        HStack(spacing: 14) {
            PhotosPicker(selection: $pickerItems,
                         maxSelectionCount: Self.maxImages - segment.images.count,
                         matching: .images) {
                Image(systemName: "photo.badge.plus")
            }
            .disabled(segment.images.count >= Self.maxImages || segment.video != nil)

            PhotosPicker(selection: $videoItem, matching: .videos) {
                Image(systemName: "video.badge.plus")
            }
            .disabled(segment.hasMedia)

            labelButton("Text spoiler", icon: "eye.slash", setting: \.hasSpoiler,
                        tint: .accentColor, hint: "Wrap text in a spoiler")
            labelButton("Sensitive media", icon: "exclamationmark.triangle", setting: \.mediaSensitive,
                        tint: .orange, hint: "Label this post as graphic media")

            Button {
                segments.append(Segment())
                current = segments.count - 1
            } label: {
                Image(systemName: "plus.square.on.square")
            }
            .help("Add a post to the thread")

            Spacer()

            overflowMenu

            CharCountRing(remaining: remaining, total: Self.maxChars)
        }
        .font(.title3)
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .overlay(alignment: .top) {
            VStack(spacing: 4) {
                if let error {
                    Text(error)
                        .font(.caption2)
                        .foregroundStyle(.red)
                        .lineLimit(2)
                        .padding(.horizontal, 14)
                }
                if let toolbarNotice {
                    Text(toolbarNotice)
                        .font(.subheadline.weight(.semibold))
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .background(.regularMaterial, in: Capsule())
                        .accessibilityHidden(true)
                }
            }
            .fixedSize(horizontal: false, vertical: true)
            .alignmentGuide(.top) { $0[.bottom] + 6 }
            .allowsHitTesting(false)
        }
        .onChange(of: segment.id) { toolbarNotice = nil }
        .task(id: toolbarNotice) {
            guard toolbarNotice != nil else { return }
            do { try await Task.sleep(for: .seconds(2)) } catch { return }
            toolbarNotice = nil
        }
    }

    private func labelButton(_ name: String, icon: String, setting: WritableKeyPath<Segment, Bool>,
                             tint: Color, hint: String) -> some View {
        let enabled = segment[keyPath: setting]
        return Button {
            segments[current][keyPath: setting].toggle()
            toolbarNotice = name + (segment[keyPath: setting] ? " · On" : " · Off")
        } label: {
            Image(systemName: enabled ? icon + ".fill" : icon)
                .foregroundStyle(enabled ? tint : .secondary)
        }
        .accessibilityLabel(name)
        .accessibilityValue(enabled ? "On" : "Off")
        .accessibilityHint(hint)
        .help(hint)
    }

    private var overflowMenu: some View {
        ScrollingMenu {
            if !isReply {
                Button {
                    showingReplyControls = true
                } label: {
                    Label("Reply controls: \(gate.summary)", systemImage: "bubble.left.and.exclamationmark.bubble.right")
                }
            }
            ActionSubmenu {
                ForEach(PostLanguages.choices, id: \.code) { choice in
                    Button {
                        languages = [choice.code]
                        PostLanguages.remember(languages)
                    } label: {
                        if languages.first == choice.code {
                            Label(choice.name, systemImage: "checkmark")
                        } else {
                            Text(choice.name)
                        }
                    }
                }
            } label: {
                Label("Language: \(PostLanguages.name(for: languages.first ?? "en"))", systemImage: "globe")
            }
            Divider()
            Button { saveDraft(); dismiss() } label: { Label("Save as draft", systemImage: "tray.and.arrow.down") }
            Button { showingDrafts = true } label: { Label("Drafts", systemImage: "tray.full") }
        } label: {
            Image(systemName: "ellipsis.circle").rotationEffect(.degrees(90))
        }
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

    // MARK: Link cards

    /// Offers a card for the first link in the text, once the typing settles. Media wins:
    /// a post with images or video can't also carry an external embed.
    private func detectLink() {
        linkTask?.cancel()
        let index = current
        let source = segments[index]
        guard !source.hasMedia else { return }
        // Clear a stale attachment immediately. For plain typing, wait until
        // the user pauses before scanning the draft for a link.
        if let existing = source.link {
            if RichText.firstLink(in: source.text)?.absoluteString == existing.uri { return }
            segments[index].link = nil
        }
        guard !source.text.isEmpty else { return }
        linkTask = Task {
            try? await Task.sleep(for: .milliseconds(600))
            guard !Task.isCancelled, index < segments.count, segments[index].id == source.id,
                  !segments[index].hasMedia, segments[index].text == source.text,
                  let url = RichText.firstLink(in: source.text),
                  !segments[index].refusedLinks.contains(url.absoluteString),
                  let card = await LinkCardFetcher.card(for: url) else { return }
            guard !Task.isCancelled, index < segments.count, segments[index].id == source.id,
                  segments[index].text == source.text, !segments[index].hasMedia,
                  !segments[index].refusedLinks.contains(card.uri) else { return }
            segments[index].link = card
        }
    }

    // MARK: Picking media

    private func loadPickedImages() async {
        let items = pickerItems
        pickerItems = []
        guard !items.isEmpty else { return }
        busyMessage = "Preparing images…"
        uploadProgress = 0
        defer { busyMessage = nil }

        for (i, item) in items.enumerated() {
            guard segments[current].images.count < Self.maxImages,
                  let data = try? await item.loadTransferable(type: Data.self),
                  let encoded = await UploadEncoder.encodedImage(from: data),
                  let ui = UIImage(data: encoded.data) else { continue }
            segments[current].images.append(
                ComposeImage(data: encoded.data, image: ui, pixelSize: encoded.pixelSize))
            uploadProgress = Double(i + 1) / Double(items.count)
        }
        // Media and link cards are mutually exclusive in the lexicon.
        if segments[current].hasMedia { segments[current].link = nil }
    }

    private func loadPickedVideo() async {
        guard let item = videoItem else { return }
        videoItem = nil
        busyMessage = "Compressing video…"
        uploadProgress = 0
        defer { busyMessage = nil }
        guard let movie = try? await item.loadTransferable(type: PickedMovie.self) else {
            error = "That video couldn't be loaded."
            return
        }
        await attachVideo(from: movie.url)
        try? FileManager.default.removeItem(at: movie.url)
    }

    private func attachVideo(from source: URL) async {
        do {
            let encoded = try await UploadEncoder.video(from: source)
            // The service's daily quota, not the file size, is what usually refuses a big
            // upload — better to say so now than after a 200 MB transfer.
            if let limits = await VideoUpload.limits(session) {
                if limits.canUpload == false {
                    error = limits.message ?? "Your daily video limit is used up."
                    try? FileManager.default.removeItem(at: encoded.url)
                    return
                }
                if let remaining = limits.remainingDailyBytes, remaining < encoded.byteCount {
                    error = "That video is \(encoded.byteCount / 1_000_000) MB but only \(remaining / 1_000_000) MB is left in today's quota."
                    try? FileManager.default.removeItem(at: encoded.url)
                    return
                }
            }
            let poster = await UploadEncoder.poster(for: encoded.url)
            segments[current].images = []
            segments[current].link = nil
            segments[current].video = ComposeVideo(url: encoded.url, poster: poster,
                                                   pixelSize: encoded.pixelSize,
                                                   duration: encoded.duration,
                                                   byteCount: encoded.byteCount)
        } catch {
            self.error = friendlyError(error)
        }
    }

    /// One WebVTT file per language. The language comes from the filename when it looks like
    /// `something.en.vtt`, since a .vtt file doesn't declare its own language.
    private func importCaptions(_ result: Result<[URL], Error>) {
        guard case .success(let urls) = result else { return }
        for url in urls {
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            guard let data = try? Data(contentsOf: url), !data.isEmpty else { continue }
            let parts = url.deletingPathExtension().lastPathComponent.split(separator: ".")
            let lang = parts.count > 1 ? String(parts.last!) : (PostLanguages.current.first ?? "en")
            segments[current].video?.captions.removeAll { $0.lang == lang }
            segments[current].video?.captions.append(
                ComposeCaption(lang: lang, filename: url.lastPathComponent, data: data))
        }
    }

    private func removeSegment() {
        guard segments.count > 1 else { return }
        if let url = segments[current].video?.url { try? FileManager.default.removeItem(at: url) }
        segments.remove(at: current)
        current = min(current, segments.count - 1)
    }

    // MARK: Alt text

    private func setAltText(_ text: String, for target: AltTarget) {
        switch target {
        case .image(let id):
            if let i = segments[current].images.firstIndex(where: { $0.id == id }) {
                segments[current].images[i].alt = text
            }
        case .video:
            segments[current].video?.alt = text
        }
    }

    // MARK: Drafts

    private func saveDraft() {
        let store = DraftStore.shared
        var draft = Draft(id: draftId,
                          replyingToUri: request.replyingTo?.uri,
                          quotingUri: request.quoting?.uri, forum: autoThread,
                          community: community, communityAccount: session.activeDid)
        for seg in segments {
            var d = DraftSegment(text: seg.text, hasSpoiler: seg.hasSpoiler, mediaSensitive: seg.mediaSensitive)
            for img in seg.images {
                let file = img.draftFile ?? store.writeAttachment(img.data, ext: "jpg")
                guard let file else { continue }
                d.imageFiles.append(DraftImage(file: file, alt: img.alt,
                                               width: Int(img.pixelSize.width), height: Int(img.pixelSize.height)))
            }
            if let video = seg.video {
                d.videoFile = video.draftFile ?? store.adoptVideo(at: video.url)
                d.videoAlt = video.alt
            }
            if let link = seg.link {
                d.linkURI = link.uri
                d.linkTitle = link.title
                d.linkDescription = link.description
            }
            draft.segments.append(d)
        }
        store.save(draft)
    }

    private func restore(_ draft: Draft) {
        let store = DraftStore.shared
        draftId = draft.id
        forumDraft = draft.forum == true
        community = !isReply && draft.communityAccount == session.activeDid ? draft.community : nil
        var restored: [Segment] = []
        for d in draft.segments {
            var seg = Segment(text: d.text, hasSpoiler: d.hasSpoiler, mediaSensitive: d.mediaSensitive)
            for image in d.imageFiles {
                guard let data = try? Data(contentsOf: store.url(for: image.file)),
                      let ui = UIImage(data: data) else { continue }
                seg.images.append(ComposeImage(data: data, image: ui,
                                               pixelSize: CGSize(width: image.width, height: image.height),
                                               alt: image.alt, draftFile: image.file))
            }
            if let file = d.videoFile {
                let url = store.url(for: file)
                if FileManager.default.fileExists(atPath: url.path) {
                    seg.video = ComposeVideo(url: url, poster: nil, pixelSize: .zero, duration: 0,
                                             byteCount: 0, alt: d.videoAlt, draftFile: file)
                }
            }
            if let uri = d.linkURI {
                seg.link = LinkCard(uri: uri, title: d.linkTitle ?? "", description: d.linkDescription ?? "")
            }
            restored.append(seg)
        }
        segments = restored.isEmpty ? [Segment()] : restored
        current = 0
        // Draft videos come back without their poster frame; fill them in off the main path.
        Task {
            for (i, seg) in segments.enumerated() {
                guard let url = seg.video?.url else { continue }
                let poster = await UploadEncoder.poster(for: url)
                if i < segments.count { segments[i].video?.poster = poster }
            }
        }
    }

    // MARK: Posting

    private func post() async {
        guard let did = session.activeDid else { error = "Sign in to post."; return }
        guard canPost else { return }
        guard confirmed.isEmpty || publishingAccount == did else { error = "Switch back to the original account to resume."; return }
        if confirmed.isEmpty {
            pending = outgoing
            publishingAccount = did
        }
        posting = true
        uploadProgress = 0
        busyMessage = request.replyingTo == nil ? "Publishing post…" : "Sending reply…"
        defer { posting = false; busyMessage = nil }
        error = nil

        // A reply continues the thread it's replying to.
        var root: StrongRef? = request.replyingTo.map {
            $0.record?.reply?.root ?? StrongRef(uri: $0.uri, cid: $0.cid)
        }
        var parent: StrongRef? = request.replyingTo.map { StrongRef(uri: $0.uri, cid: $0.cid) }
        let watchTicket = request.replyingTo.flatMap { session.forum?.ticket($0.forumRoot) }
        let firstNewPostIsRoot = request.replyingTo == nil
        var createdRoot = confirmed.first
        root = root ?? createdRoot
        parent = confirmed.last ?? parent

        do {
            if let community, firstNewPostIsRoot && confirmed.isEmpty {
                busyMessage = "Verifying community…"
                let group = try await AtmosphereDirectory.lookup(community.did, verify: true)
                guard group.handle == community.handle else {
                    error = "This community changed its handle. Reopen it before posting."
                    return
                }
            }
            for (i, seg) in pending.enumerated().dropFirst(confirmed.count) {
                guard session.activeDid == did else { throw CancellationError() }
                if pending.count > 1 { busyMessage = "Publishing post \(i+1) of \(pending.count)…" }
                let isFirst = i == 0
                let text = seg.text.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !text.isEmpty || seg.hasMedia || seg.link != nil else { continue }
                let sentAt = Date()
                let ref = try await createPost(did: did, segment: seg, text: text, images: seg.images,
                                               video: seg.video, link: seg.link,
                                               root: root, parent: parent,
                                               quote: isFirst ? request.quoting : nil)
                confirmed.append(ref)
                if createdRoot == nil {
                    createdRoot = ref
                    if firstNewPostIsRoot { community?.rememberTopic(ref.uri, owner: did) }
                    if request.watchNewTopic || forumDraft || community != nil, firstNewPostIsRoot, session.activeDid == did, let watch = session.forum {
                        watch.setWatched(true, for: watch.ticket(ref.uri),
                                         baseline: ForumActivity(reply: ref.uri, at: sentAt))
                    }
                    session.watchAfterReply(watchTicket, account: did, reply: ref.uri, sentAt: sentAt)
                }
                if root == nil { root = ref }
                parent = ref
            }

            // Reply controls apply to the thread you started, not to a reply inside someone else's.
            if firstNewPostIsRoot, let created = createdRoot {
                busyMessage = "Applying reply controls…"
                try? await session.withAuthRetry { t in
                    try await BskyAPI.setThreadgate(t, did: did, postUri: created.uri,
                                                    gate: gate.everybody ? nil : gate)
                }
                if quotesDisabled {
                    try? await session.withAuthRetry { t in
                        try await BskyAPI.setQuotesDisabled(t, did: did, postUri: created.uri, disabled: true)
                    }
                }
            }

            if let saved = DraftStore.shared.drafts.first(where: { $0.id == draftId }) {
                DraftStore.shared.delete(saved)
            }
            cleanUpTempVideos()
            dismiss()
        } catch {
            self.error = friendlyError(error)
        }
    }

    private func cleanUpTempVideos() {
        for seg in segments where seg.video?.draftFile == nil {
            if let url = seg.video?.url { try? FileManager.default.removeItem(at: url) }
        }
    }

    private func createPost(did: String, segment: Segment, text: String, images: [ComposeImage],
                            video: ComposeVideo?, link: LinkCard?,
                            root: StrongRef?, parent: StrongRef?, quote: PostView?) async throws -> StrongRef {
        let finalText = segment.hasSpoiler && !text.isEmpty ? "||\(text)||" : text
        guard ForumPostPlan.fits(finalText) else { throw URLError(.dataLengthExceedsMaximum) }
        let transport = session.transport
        let facets = await RichText.detectFacets(in: finalText) { handle in
            try? await BskyAPI.resolveHandle(transport, handle: handle)
        }

        var record: [String: JSONValue] = [
            "$type": .string("app.bsky.feed.post"),
            "text": .string(finalText),
            "createdAt": .string(isoNow()),
            // Without langs, this post is invisible to anyone filtering their feed by language.
            "langs": .array(languages.map { .string($0) }),
        ]
        if let channel = community?.channel ?? (request.forumReply ? request.replyingTo?.discussionChannel : nil) {
            record["tags"] = .array([.string(channel)])
        }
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

        let media = try await mediaEmbed(images: images, video: video, link: link)
        if let quote {
            let recordEmbed: JSONValue = .object([
                "$type": .string("app.bsky.embed.record"),
                "record": .object(["uri": .string(quote.uri), "cid": .string(quote.cid)]),
            ])
            if let media {
                record["embed"] = .object([
                    "$type": .string("app.bsky.embed.recordWithMedia"),
                    "record": recordEmbed,
                    "media": media,
                ])
            } else {
                record["embed"] = recordEmbed
            }
        } else if let media {
            record["embed"] = media
        }

        guard session.activeDid == did else { throw CancellationError() }
        let res = try await session.withAuthRetry { [record] t in
            try await BskyAPI.createRecord(t, repo: did, collection: "app.bsky.feed.post", record: .object(record))
        }
        let ref = StrongRef(uri: res.uri, cid: res.cid)
        if let author = session.active, author.did == did {
            session.liveReplies.confirm(ref, record: record, author: author)
        }
        return ref
    }

    /// Exactly one of images / video / external, per the lexicon.
    private func mediaEmbed(images: [ComposeImage], video: ComposeVideo?, link: LinkCard?) async throws -> JSONValue? {
        if let video {
            busyMessage = "Uploading video…"
            uploadProgress = 0
            let blob = try await VideoUpload.upload(session, file: video.url,
                                                    filename: video.url.lastPathComponent) { p in
                uploadProgress = p
            }
            busyMessage = request.replyingTo == nil ? "Publishing post…" : "Sending reply…"
            uploadProgress = 0
            var embed: [String: JSONValue] = [
                "$type": .string("app.bsky.embed.video"),
                "video": blob,
            ]
            if !video.alt.isEmpty { embed["alt"] = .string(video.alt) }
            if video.loopsLikeGif { embed["presentation"] = .string("gif") }
            if !video.captions.isEmpty {
                var tracks: [JSONValue] = []
                for caption in video.captions.prefix(20) {
                    guard let blob = try? await session.withAuthRetry({ t in
                        try await BskyAPI.uploadBlob(t, data: caption.data, mimeType: "text/vtt")
                    }) else { continue }
                    tracks.append(.object(["lang": .string(caption.lang), "file": blob]))
                }
                if !tracks.isEmpty { embed["captions"] = .array(tracks) }
            }
            if video.pixelSize.width > 0, video.pixelSize.height > 0 {
                embed["aspectRatio"] = .object(["width": .int(Int(video.pixelSize.width)),
                                                "height": .int(Int(video.pixelSize.height))])
            }
            return .object(embed)
        }

        if !images.isEmpty {
            busyMessage = "Uploading images…"
            var blobs: [(JSONValue, ComposeImage)] = []
            for (i, img) in images.enumerated() {
                let blob = try await session.withAuthRetry { t in
                    try await BskyAPI.uploadBlob(t, data: img.data, mimeType: "image/jpeg")
                }
                blobs.append((blob, img))
                uploadProgress = Double(i + 1) / Double(images.count)
            }
            busyMessage = request.replyingTo == nil ? "Publishing post…" : "Sending reply…"
            uploadProgress = 0

            func ratio(_ img: ComposeImage) -> JSONValue {
                let w = max(Int(img.pixelSize.width), 1)
                let h = max(Int(img.pixelSize.height), 1)
                return .object(["width": .int(w), "height": .int(h)])
            }

            // `embed.images` tops out at 4. Anything more goes in a gallery, which holds up
            // to 20 (10 by the lexicon's own advice to authoring clients) — so ten images
            // are one post now, not a thread of three.
            if images.count > 4 {
                let items: [JSONValue] = blobs.map { blob, img in
                    .object([
                        "$type": .string("app.bsky.embed.gallery#image"),
                        "image": blob,
                        "alt": .string(img.alt),
                        "aspectRatio": ratio(img),
                    ])
                }
                return .object(["$type": .string("app.bsky.embed.gallery"), "items": .array(items)])
            }

            let arr: [JSONValue] = blobs.map { blob, img in
                .object(["image": blob, "alt": .string(img.alt), "aspectRatio": ratio(img)])
            }
            return .object(["$type": .string("app.bsky.embed.images"), "images": .array(arr)])
        }

        if let link {
            var external: [String: JSONValue] = [
                "uri": .string(link.uri),
                "title": .string(link.title),
                "description": .string(link.description),
            ]
            if let thumb = link.thumbData,
               let blob = try? await session.withAuthRetry({ t in
                   try await BskyAPI.uploadBlob(t, data: thumb, mimeType: "image/jpeg")
               }) {
                external["thumb"] = blob
            }
            return .object(["$type": .string("app.bsky.embed.external"),
                            "external": .object(external)])
        }

        return nil
    }
}

// MARK: - Alt text

private struct AltTextSheet: View {
    @Binding var text: String
    var onCommit: () -> Void

    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 12) {
                TextEditor(text: $text)
                    .frame(minHeight: 140)
                    .padding(6)
                    .background(.background.secondary, in: RoundedRectangle(cornerRadius: 10))
                Text("Describe what's in the image for people using a screen reader, and for anyone whose connection didn't load it.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
            }
            .padding()
            .navigationTitle("Alt text")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { onCommit(); dismiss() }
                }
            }
        }
        .presentationDetents([.medium])
    }
}

// MARK: - Reply controls

struct ReplyGateOptions: View {
    @Binding var gate: ReplyGate
    let existingThread: Bool

    var body: some View {
        Section("Who can reply") {
            Toggle("Everybody", isOn: Binding(
                get: { gate.everybody },
                set: { on in
                    gate.everybody = on
                    if on { gate.mentioned = false; gate.following = false; gate.followers = false; gate.lists = [] }
                }))
            if !gate.everybody {
                Toggle("People I mention", isOn: $gate.mentioned)
                Toggle("People I follow", isOn: $gate.following)
                Toggle("My followers", isOn: $gate.followers)
                if gate.nobody {
                    Label(existingThread ? "Nobody new will be able to reply." : "Nobody will be able to reply.", systemImage: "info.circle")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }
}

private struct ReplyControlsSheet: View {
    @Binding var gate: ReplyGate
    @Binding var quotesDisabled: Bool

    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                ReplyGateOptions(gate: $gate, existingThread: false)
                Section {
                    Toggle("Let others quote this post", isOn: Binding(
                        get: { !quotesDisabled }, set: { quotesDisabled = !$0 }))
                } footer: {
                    Text("Stops new quote posts. Quotes that already exist stay up — detach those individually from the post itself.")
                }
            }
            .navigationTitle("Reply controls")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
        }
        .presentationDetents([.medium])
    }
}

// MARK: - Drafts

private struct DraftsSheet: View {
    var onPick: (Draft) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var store = DraftStore.shared

    var body: some View {
        NavigationStack {
            List {
                ForEach(store.drafts) { draft in
                    Button {
                        onPick(draft)
                        dismiss()
                    } label: {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(draft.preview).lineLimit(2).foregroundStyle(.primary)
                            HStack(spacing: 6) {
                                Text(relativeTime(draft.savedAt))
                                if draft.attachmentCount > 0 {
                                    Label("\(draft.attachmentCount)", systemImage: "paperclip")
                                }
                                if draft.replyingToUri != nil { Label("Reply", systemImage: "arrowshape.turn.up.left") }
                            }
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                        }
                    }
                }
                .onDelete { offsets in
                    for i in offsets { store.delete(store.drafts[i]) }
                }
            }
            .overlay {
                if store.drafts.isEmpty {
                    ContentUnavailableView("No drafts", systemImage: "tray",
                                           description: Text("Posts you save instead of sending show up here."))
                }
            }
            .navigationTitle("Drafts")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Close") { dismiss() } }
            }
        }
    }
}

// MARK: - Post language

/// The language a post is written in (`langs`). Feeds and the "translate" affordance in other
/// clients rely on it, and an untagged post is filtered out for anyone using a language filter.
enum PostLanguages {
    private static let key = "postLanguage"

    struct Choice: Sendable { var code: String; var name: String }

    /// Device languages first, then the usual suspects, deduped.
    static var choices: [Choice] {
        let device = Locale.preferredLanguages.compactMap { Locale(identifier: $0).language.languageCode?.identifier }
        let common = ["en", "ja", "es", "pt", "fr", "de", "ko", "zh", "it", "nl", "ru", "tr", "pl", "id"]
        var seen = Set<String>()
        return (device + common).compactMap { code in
            guard seen.insert(code).inserted else { return nil }
            return Choice(code: code, name: name(for: code))
        }
    }

    static func name(for code: String) -> String {
        Locale.current.localizedString(forLanguageCode: code) ?? code.uppercased()
    }

    static var current: [String] {
        if let saved = UserDefaults.standard.stringArray(forKey: key), !saved.isEmpty { return saved }
        let device = Locale.preferredLanguages.prefix(2)
            .compactMap { Locale(identifier: $0).language.languageCode?.identifier }
        return device.isEmpty ? ["en"] : Array(Set(device)).sorted()
    }

    static func remember(_ langs: [String]) {
        UserDefaults.standard.set(langs, forKey: key)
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
            Text(verbatim: String(remaining))
                .font(.system(size: 12, weight: .semibold, design: .rounded))
                .monospacedDigit()
                .lineLimit(1)
                .minimumScaleFactor(0.5)
                .frame(width: 24)
                .foregroundStyle(remaining < 0 ? Color.red : .primary)
        }
        .frame(width: 30, height: 30)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(remaining < 0 ? "\(-remaining) characters over the limit" : "\(remaining) characters remaining")
    }
}
