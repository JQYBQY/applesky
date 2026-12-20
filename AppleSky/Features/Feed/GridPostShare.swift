import SwiftUI

struct GridShareRequest: Identifiable {
    let post: PostView
    let url: URL
    let owner: String?
    let version: Int
    var id: String { post.uri }
}

struct GridPostShare: View {
    let request: GridShareRequest
    @Environment(SessionStore.self) private var session
    @Environment(Router.self) private var router
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var size
    @State private var people: [GridPeer]

    init(request: GridShareRequest, people: [GridPeer] = []) {
        self.request = request
        _people = State(initialValue: people)
    }

    @State private var selected: GridPeer?
    @State private var search = ""
    @State private var note = ""
    @State private var sending = false
    @State private var sendError = false
    @State private var loading = true
    @State private var incomplete = false
    @State private var attempt = 0
    @State private var image = false
    @State private var board = false

    private var current: Bool {
        session.activeDid == request.owner && session.generation == request.version &&
        !InteractionStore.shared.isHidden(request.post.uri)
    }
    private var matches: [GridPeer] {
        GridPeer.filter(people, query: search)
    }
    var body: some View {
        VStack(spacing: 0) {
            if current {
                if let selected {
                    composer(selected)
                } else {
                    VStack(spacing: 0) {
                        VStack(spacing: 12) { picker }
                        ShareActionRow(url: request.url, post: request.post, onImage: { image = true },
                                       onBoard: { board = true }, onSimilar: {
                            guard current else { return }
                            dismiss()
                            router.showRelated(request.post, account: request.owner)
                        })
                    }
                    // The floating sheet already clears the home indicator.
                    .ignoresSafeArea(.container, edges: .bottom)
                }
            }
        }
        .padding(.top, 26)
        .presentationBackground(Color(uiColor: .systemBackground))
        .presentationDetents([.fraction(0.62), .large])
        .presentationDragIndicator(.visible)
        .presentationCornerRadius(32)
        .interactiveDismissDisabled(sending)
        .onChange(of: current, initial: true) { _, valid in if !valid { dismiss() } }
        .sheet(isPresented: $image) {
            if current { PostImageSheet(post: request.post) }
        }
        .sheet(isPresented: $board) {
            if current {
                if session.isLoggedIn {
                    SaveToBoardSheet(post: request.post).presentationDetents([.medium, .large])
                } else {
                    LoginScreen()
                }
            }
        }
        .task(id: attempt) {
            guard current else { return }
            loading = true; incomplete = false
            do {
                try await router.gridShareDirectory.load(session) { rows in
                    guard current else { return }
                    people = GridPeer.keepingOrder(people, refreshed: rows)
                }
            } catch {
                guard !Task.isCancelled else { return }
                incomplete = true
            }
            loading = false
        }
    }

    @ViewBuilder private var picker: some View {
        HStack {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
            TextField("Search", text: $search).textInputAutocapitalization(.never).autocorrectionDisabled()
            if !search.isEmpty {
                Button { search = "" } label: { Image(systemName: "xmark.circle.fill") }.accessibilityLabel("Clear search")
            }
        }
        .padding(.horizontal, 16).frame(minHeight: 44).background(Color(uiColor: .secondarySystemFill), in: Capsule())
        .padding(.horizontal, 16)
        ScrollView {
            let rows = matches
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(minimum: 0), spacing: 12, alignment: .top), count: size.isAccessibilitySize ? 2 : 3), spacing: 20) {
                ForEach(rows) { peer in
                    Button { selected = peer; sendError = false } label: {
                        VStack(spacing: 7) {
                            AvatarView(url: peer.profile.avatar, size: 72)
                            Text(verbatim: peer.profile.name).font(.caption).lineLimit(2, reservesSpace: true).multilineTextAlignment(.center)
                        }.frame(maxWidth: .infinity).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(Text(verbatim: "\(peer.profile.name), @\(peer.profile.handle)"))
                    .accessibilityHint("Review before sending")
                }
            }.padding(.horizontal, 16).padding(.vertical, 10)
            if loading && people.isEmpty { ProgressView("Loading people…") }
            else if incomplete { Button("Couldn’t load all people. Retry") { attempt += 1 } }
            else if rows.isEmpty && !loading {
                Text(request.owner == nil ? "Sign in to share by message." : (people.isEmpty ? "People you message will appear here." : "No matches"))
                    .foregroundStyle(.secondary).padding()
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .scrollDismissesKeyboard(.interactively)
    }

    private func composer(_ peer: GridPeer) -> some View {
        ScrollView {
            VStack(spacing: 16) {
                Button("Back to people") { selected = nil; note = "" }.disabled(sending)
                AvatarView(url: peer.profile.avatar, size: 68)
                Text(verbatim: "Send to @\(peer.profile.handle)").font(.headline)
                Text(verbatim: request.url.absoluteString).font(.caption).foregroundStyle(.secondary).lineLimit(3)
                TextField("Add a message (optional)", text: $note, axis: .vertical)
                    .textFieldStyle(.roundedBorder).lineLimit(1...5).disabled(sending)
                if sendError { Text("Couldn’t confirm delivery. Check the conversation before retrying.").foregroundStyle(.secondary) }
                Button {
                    guard !sending, current else { return }
                    sending = true
                    Task { await send(peer) }
                } label: {
                    if sending { ProgressView() } else { Text("Send post") }
                }.buttonStyle(.borderedProminent).disabled(sending || !current)
            }.padding()
        }
    }

    private func send(_ peer: GridPeer) async {
        defer { sending = false }
        guard current, let owner = request.owner, session.isLoggedIn else { return }
        sendError = false
        do {
            let live = try await session.withChatRetry { t in try await BskyAPI.convo(t, convoId: peer.conversation) }
            guard current, live.id == peer.conversation, GridPeer.direct(live, owner: owner)?.id == peer.id else {
                sendError = true; return
            }
            let comment = note.trimmingCharacters(in: .whitespacesAndNewlines)
            let link = request.url.absoluteString
            let embed = request.post.viewer?.embeddingDisabled != true && !comment.isEmpty
            let quote = embed ? StrongRef(uri: request.post.uri, cid: request.post.cid) : nil
            let body = embed ? comment : (comment.isEmpty ? link : comment + "\n" + link)
            _ = try await session.withChatRetry { t in
                try await BskyAPI.sendMessage(t, convoId: peer.conversation, text: body, quoting: quote, replyTo: nil)
            }
            if current { router.gridShareDirectory.invalidate(peer); dismiss() }
        } catch { sendError = true }
    }
}

/// Keep actions pinned below the scrolling recipients.
struct ShareActionRow: View {
    let url: URL
    let post: PostView
    let onImage: () -> Void
    let onBoard: () -> Void
    let onSimilar: () -> Void
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var copied = false
    @State private var saving = false
    @State private var message: String?

    var body: some View {
        VStack(spacing: 0) {
            Divider()
            if typeSize > .xLarge {
                ScrollView(.horizontal) { actions.fixedSize() }.scrollIndicators(.hidden)
            } else {
                actions
            }
        }
        .interactiveDismissDisabled(saving)
        .alert(message ?? "", isPresented: Binding(get: { message != nil }, set: { if !$0 { message = nil } })) {
            Button("OK") { message = nil }
        }
        .task(id: copied) {
            guard copied else { return }
            try? await Task.sleep(for: .seconds(2))
            if !Task.isCancelled { copied = false }
        }
    }

    private var actions: some View {
        HStack(alignment: .top, spacing: 4) {
            ShareLink(item: url) {
                actionLabel("Share as link", "SharePlane")
            }
            Button(action: onImage) {
                actionLabel("Share as image", "photo")
            }
            Button {
                UIPasteboard.general.url = url
                copied = true
            } label: {
                actionLabel(copied ? "Copied" : "Copy link", copied ? "checkmark" : "doc.on.doc")
            }
            .accessibilityIdentifier("share-copy-link")
            .sensoryFeedback(.success, trigger: copied) { _, new in new }
            if let media = PostDownload(post) {
                Button { save(media) } label: {
                    actionLabel(saving ? "Saving…" : "Download", saving ? "hourglass" : "arrow.down.to.line")
                }
                .disabled(saving)
                .accessibilityIdentifier("share-download-media")
                .accessibilityHint("Save to Photos with @\(post.author.handle) on the media")
            }
            Button(action: onBoard) {
                actionLabel("Save to Board", BoardsStore.shared.membership.contains(post.uri) ? "bookmark.fill" : "bookmark")
            }
            .accessibilityIdentifier("share-save-board")
            if InteractionStore.shared.matches.canFindRelated(post) {
                Button(action: onSimilar) {
                    actionLabel("Find Similar", "rectangle.and.text.magnifyingglass")
                }
                .accessibilityIdentifier("share-find-similar")
            }
        }
        .buttonStyle(.plain)
        .foregroundStyle(.primary)
        .padding(.horizontal, 8)
        .padding(.top, 8)
        .padding(.bottom, 11)
    }

    private func save(_ media: PostDownload) {
        guard !saving else { return }
        saving = true
        Task {
            defer { saving = false }
            do {
                try await MediaSave.download(media, handle: post.author.handle)
                message = "Saved to Photos with @\(post.author.handle)"
            } catch MediaSave.SaveError.photos {
                message = "Allow AppleSky to add photos in Settings, then try again."
            } catch {
                message = "Couldn’t save this media. Check your connection and available storage."
            }
        }
    }

    private func actionLabel(_ title: LocalizedStringKey, _ symbol: String) -> some View {
        VStack(spacing: 4) {
            Image.actionIcon(symbol)
                .font(.system(size: 21, weight: .medium))
                .frame(width: 44, height: 44)
                .background(Color.primary.opacity(0.065), in: Circle())
            Text(title)
                .font(.caption2)
                .lineLimit(2, reservesSpace: true)
                .minimumScaleFactor(0.78)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(minWidth: 44, maxWidth: .infinity)
        .contentShape(Rectangle())
    }
}
