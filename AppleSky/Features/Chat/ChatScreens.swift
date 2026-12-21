import SwiftUI

struct ConversationInbox {
    enum Page: Hashable { case messages, requests }

    func conversations(on page: Page) -> [ConvoView] {
        switch page {
        case .messages: accepted
        case .requests: requests
        }
    }

    private(set) var requests: [ConvoView] = []
    private(set) var accepted: [ConvoView] = []
    var isEmpty: Bool { requests.isEmpty && accepted.isEmpty }

    init(_ conversations: [ConvoView] = []) {
        for convo in conversations {
            if convo.status == "request" { requests.append(convo) }
            else { accepted.append(convo) }
        }
    }

    mutating func remove(id: String) {
        requests.removeAll { $0.id == id }
        accepted.removeAll { $0.id == id }
    }
}

/// The DM inbox: conversations, message requests waiting to be accepted, a way to start a new
/// one, and the setting that decides who can send you a request in the first place.
struct ChatListScreen: View {
    @Environment(SessionStore.self) private var session
    @Environment(Router.self) private var router
    @State private var convos = ConversationInbox()
    @State private var loading = false
    @State private var error: String?
    @State private var showingNewMessage = false
    /// Picked in the new-message sheet; opened once that sheet is out of the way.
    @State private var pendingConvo: ConvoView?
    @State private var inbox: ConversationInbox.Page = .messages
    @State private var allowIncoming: String?
    /// Requests currently being accepted or deleted.
    @State private var working: Set<String> = []

    var body: some View {
        Group {
            if !session.isLoggedIn {
                SignInPrompt(feature: "Messages")
            } else if let error, convos.isEmpty {
                ErrorRetryView(message: error) { await load() }
            } else {
                list
            }
        }
        .navigationTitle("Messages")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if session.isLoggedIn {
                ToolbarItem(placement: .topBarTrailing) { privacyMenu }
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        showingNewMessage = true
                    } label: {
                        Image(systemName: "square.and.pencil")
                    }
                    .accessibilityLabel("New message")
                }
            }
        }
        .sheet(isPresented: $showingNewMessage) {
            // Pushing while the sheet is still on its way out drops the push.
            if let pending = pendingConvo {
                pendingConvo = nil
                open(pending)
            }
        } content: {
            NewMessageSheet { pendingConvo = $0 }
        }
        .task {
            await load()
            await loadPrivacy()
        }
    }

    private func open(_ convo: ConvoView) {
        router.push(.convo(id: convo.id, title: peerName(convo)))
    }

    private var list: some View {
        VStack(spacing: 0) {
            Picker("Inbox", selection: $inbox) {
                Text("Messages").tag(ConversationInbox.Page.messages)
                Text(convos.requests.isEmpty ? "Requests" : "Requests (\(convos.requests.count))")
                    .tag(ConversationInbox.Page.requests)
            }
            .pickerStyle(.segmented)
            .padding(.horizontal, 16)
            .padding(.bottom, 8)

            GeometryReader { proxy in
                TabView(selection: $inbox) {
                    page(.messages).tag(ConversationInbox.Page.messages)
                    page(.requests).tag(ConversationInbox.Page.requests)
                }
                .tabViewStyle(.page(indexDisplayMode: .never))
                .contentMargins(.bottom, proxy.safeAreaInsets.bottom, for: .scrollContent)
                .scrollEdgeEffectHidden(true, for: .bottom)
                .ignoresSafeArea(.container, edges: .bottom)
            }
        }
    }

    private func page(_ page: ConversationInbox.Page) -> some View {
        // Both pages are visible during a swipe. Each keeps its own rows and scroll position.
        let rows = convos.conversations(on: page)
        return List {
            ForEach(rows) { convo in row(convo) }
        }
        .listStyle(.plain)
        .overlay {
            if rows.isEmpty {
                Group {
                    if loading && convos.isEmpty { ProgressView() }
                    else { emptyState(for: page) }
                }
                .allowsHitTesting(false)
            }
        }
        .refreshable { await load() }
    }

    @ViewBuilder
    private func emptyState(for page: ConversationInbox.Page) -> some View {
        if page == .requests {
            ContentUnavailableView("No message requests", systemImage: "tray",
                                   description: Text("Messages from people you don't follow wait here."))
        } else {
            ContentUnavailableView("No conversations", systemImage: "bubble.left.and.bubble.right",
                                   description: Text("Tap the pencil to message someone, or start from their profile."))
        }
    }

    private func peer(_ convo: ConvoView) -> ProfileViewBasic? {
        convo.members.first { $0.did != session.activeDid } ?? convo.members.first
    }

    private func peerName(_ convo: ConvoView) -> String {
        peer(convo)?.name ?? "Chat"
    }

    private func row(_ convo: ConvoView) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Button {
                open(convo)
            } label: {
                preview(convo)
            }
            .buttonStyle(.plain)
            .accessibilityActions { actions(for: convo) }

            // A request is answered here rather than behind a swipe, the way it is on Instagram.
            if convo.status == "request" {
                HStack(spacing: 10) {
                    Button("Accept") { Task { await accept(convo) } }
                        .buttonStyle(.borderedProminent)
                    Button("Delete") { Task { await leave(convo) } }
                        .buttonStyle(.bordered)
                    if working.contains(convo.id) { ProgressView() }
                    Spacer(minLength: 0)
                }
                .controlSize(.small)
                .padding(.leading, 54)
            }
        }
        // A horizontal gesture anywhere on a row belongs to the inbox pager.
        .contextMenu { actions(for: convo) }
    }

    @ViewBuilder
    private func actions(for convo: ConvoView) -> some View {
        Button("Delete", role: .destructive) { Task { await leave(convo) } }
        Button(convo.muted == true ? "Unmute" : "Mute") {
            Task {
                try? await session.withChatRetry { t in
                    try await BskyAPI.muteConvo(t, convoId: convo.id, mute: convo.muted != true)
                }
                await load()
            }
        }
        if convo.status == "request" {
            Button("Accept") { Task { await accept(convo) } }
        }
    }

    private func preview(_ convo: ConvoView) -> some View {
        HStack(spacing: 10) {
            AvatarView(url: peer(convo)?.avatar, size: 44)
            VStack(alignment: .leading, spacing: 2) {
                HStack {
                    Text(peerName(convo)).font(.subheadline.weight(.medium)).lineLimit(1)
                    if convo.muted == true {
                        Image(systemName: "speaker.slash.fill").font(.caption2).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Text(relativeTime(convo.lastMessage?.sentAt)).font(.caption2).foregroundStyle(.secondary)
                }
                Text(convo.lastMessage?.isDeleted == true ? "Message deleted" : (convo.lastMessage?.text ?? ""))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            if let unread = convo.unreadCount, unread > 0 {
                Text("\(unread)")
                    .font(.caption2.bold())
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(Color.accentColor, in: Capsule())
                    .foregroundStyle(.white)
            }
        }
        .contentShape(Rectangle())
    }

    /// Who can start a conversation with you — what decides whether a message even becomes a
    /// request. It lives on your account, so it follows you to any client.
    private var privacyMenu: some View {
        ScrollingMenu {
            Text("Who can message you").font(.caption).foregroundStyle(.secondary)
            ForEach([("all", "Everyone"), ("following", "People I follow"), ("none", "No one")], id: \.0) { key, title in
                Button { setPrivacy(key) } label: {
                    HStack {
                        Text(title)
                        Spacer()
                        if key == (allowIncoming ?? "following") { Image(systemName: "checkmark") }
                    }
                }
            }
        } label: {
            Image(systemName: "ellipsis.circle").rotationEffect(.degrees(90))
        }
        .accessibilityLabel("Who can message you")
    }

    // MARK: Actions

    private func accept(_ convo: ConvoView) async {
        working.insert(convo.id)
        defer { working.remove(convo.id) }
        do {
            try await session.withChatRetry { t in try await BskyAPI.acceptConvo(t, convoId: convo.id) }
            await load()
        } catch {
            self.error = friendlyError(error)
        }
    }

    private func leave(_ convo: ConvoView) async {
        working.insert(convo.id)
        defer { working.remove(convo.id) }
        do {
            try await session.withChatRetry { t in try await BskyAPI.leaveConvo(t, convoId: convo.id) }
            session.messageReadRevision += 1
        } catch {
            self.error = friendlyError(error)
            return
        }
        convos.remove(id: convo.id)
    }

    private func load() async {
        guard session.isLoggedIn, !loading else { return }
        loading = true
        defer { loading = false }
        do {
            let page = try await session.withChatRetry { t in try await BskyAPI.listConvos(t) }
            convos = ConversationInbox(page.convos)
            error = nil
        } catch {
            self.error = friendlyError(error)
        }
    }

    private func loadPrivacy() async {
        guard let did = session.activeDid else { return }
        let stored = try? await session.withAuthRetry { t in try await BskyAPI.chatAllowIncoming(t, did: did) }
        allowIncoming = stored ?? "following"
    }

    private func setPrivacy(_ value: String) {
        let previous = allowIncoming
        allowIncoming = value
        Task {
            guard let did = session.activeDid else { return }
            do {
                try await session.withAuthRetry { t in
                    try await BskyAPI.setChatAllowIncoming(t, did: did, value: value)
                }
            } catch {
                allowIncoming = previous
                self.error = friendlyError(error)
            }
        }
    }
}

/// Start a new conversation: the people you follow to begin with, anyone you search for after
/// that. Someone whose settings don't allow it says so instead of failing quietly.
struct NewMessageSheet: View {
    let onOpen: (ConvoView) -> Void

    @Environment(SessionStore.self) private var session
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    @State private var follows: [ProfileViewBasic] = []
    @State private var results: [ProfileViewBasic] = []
    @State private var lookup: Task<Void, Never>?
    @State private var opening: String?
    @State private var error: String?

    private var trimmed: String { query.trimmingCharacters(in: .whitespaces) }
    private var shown: [ProfileViewBasic] { trimmed.isEmpty ? follows : results }

    var body: some View {
        NavigationStack {
            List {
                if let error {
                    Label(error, systemImage: "exclamationmark.triangle")
                        .font(.footnote)
                        .foregroundStyle(.red)
                }
                ForEach(shown) { profile in
                    Button {
                        Task { await open(profile) }
                    } label: {
                        HStack(spacing: 10) {
                            AvatarView(url: profile.avatar, size: 40)
                            VStack(alignment: .leading, spacing: 1) {
                                Text(profile.name).font(.subheadline.weight(.medium)).lineLimit(1)
                                Text("@\(profile.handle)").font(.caption).foregroundStyle(.secondary).lineLimit(1)
                            }
                            Spacer(minLength: 0)
                            if opening == profile.did { ProgressView() }
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("new-message-person")
                }
                if shown.isEmpty, !trimmed.isEmpty {
                    Text("No one found").font(.footnote).foregroundStyle(.secondary)
                }
            }
            .listStyle(.plain)
            .searchable(text: $query, prompt: "Search people")
            .navigationTitle("New message")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
            }
            .task { await loadFollows() }
            .onChange(of: query) { _, typed in search(typed) }
            .onDisappear { lookup?.cancel() }
        }
    }

    private func loadFollows() async {
        guard let did = session.activeDid else { return }
        follows = (try? await session.withAuthRetry { t in try await BskyAPI.follows(t, actor: did) })?.follows ?? []
    }

    private func search(_ typed: String) {
        lookup?.cancel()
        let q = typed.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: "@", with: "")
        guard !q.isEmpty else { results = []; return }
        lookup = Task {
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled else { return }
            let found = (try? await BskyAPI.searchActorsTypeahead(session.transport, q: q, limit: 12)) ?? []
            guard !Task.isCancelled else { return }
            results = found.filter { $0.did != session.activeDid }
        }
    }

    private func open(_ profile: ProfileViewBasic) async {
        opening = profile.did
        defer { opening = nil }
        do {
            let convo = try await session.withChatRetry { t in
                try await BskyAPI.convoForMembers(t, members: [profile.did])
            }
            onOpen(convo)
            dismiss()
        } catch {
            self.error = friendlyError(error)
        }
    }
}

/// One conversation: message history + composer, light polling while open.
struct ConvoScreen: View {
    let convoId: String
    let title: String

    @Environment(SessionStore.self) private var session
    @Environment(Router.self) private var router
    @Environment(\.scenePhase) private var scenePhase
    /// Who you're talking to, for the header.
    @State private var peer: ProfileViewBasic?
    @State private var transcript = ChatTranscript()
    private var messages: [MessageView] { transcript.messages }
    @State private var text = ""
    @State private var sending = false
    @State private var error: String?
    /// Message being replied to, shown above the composer until sent or cleared.
    @State private var replyingTo: MessageView?

    /// What Bluesky offers in its own reaction picker. The lexicon allows any single
    /// grapheme, but a short row beats a full emoji keyboard for one-tap use.
    private static let quickReactions = ["👍", "❤️", "😂", "😮", "😢", "🔥"]

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: 6) {
                    ForEach(messages.reversed()) { msg in
                        bubble(msg)
                            .id(msg.id)
                    }
                }
                .padding(12)
            }
            .defaultScrollAnchor(.bottom)
            .onChange(of: messages.count) {
                if let last = messages.first?.id { proxy.scrollTo(last, anchor: .bottom) }
            }
        }
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .principal) { header }
        }
        .safeAreaInset(edge: .bottom) { composer }
        .task(id: scenePhase == .active) {
            guard scenePhase == .active else { return }
            await loadPeer()
            guard !Task.isCancelled, await load(), !Task.isCancelled else { return }
            if (try? await session.withChatRetry({ t in
                try await BskyAPI.updateRead(t, convoId: convoId)
            })) != nil {
                session.messageReadRevision += 1
            }
            // Scene changes cancel the sleep and refresh immediately on return.
            var quietPolls = 0
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(quietPolls >= 3 ? 12 : 6))
                guard !Task.isCancelled else { return }
                let before = messages.count
                guard await load() else { return }
                quietPolls = messages.count > before ? 0 : quietPolls + 1
            }
        }
    }

    /// Their picture and name, in place of the plain title — tapping either opens their profile.
    private var header: some View {
        Button {
            guard let did = peer?.did else { return }
            router.push(.profile(actor: did))
        } label: {
            HStack(spacing: 8) {
                AvatarView(url: peer?.avatar, size: 28)
                Text(peer?.name ?? title)
                    .font(.headline)
                    .lineLimit(1)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(peer == nil)
        .accessibilityLabel(peer.map { "\($0.name), open profile" } ?? title)
    }

    private func loadPeer() async {
        guard peer == nil else { return }
        let convo = try? await session.withChatRetry { t in try await BskyAPI.convo(t, convoId: convoId) }
        peer = convo?.members.first { $0.did != session.activeDid } ?? convo?.members.first
    }

    private func bubble(_ msg: MessageView) -> some View {
        let mine = msg.sender?.did == session.activeDid
        let reactions = msg.groupedReactions(mine: session.activeDid)
        return HStack {
            if mine { Spacer(minLength: 48) }
            VStack(alignment: mine ? .trailing : .leading, spacing: 3) {
                if let replied = repliedMessage(msg) {
                    Text(replied.text ?? "")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .padding(.horizontal, 8)
                        .overlay(alignment: .leading) {
                            Rectangle().fill(.tertiary).frame(width: 2)
                        }
                }

                VStack(alignment: .leading, spacing: 6) {
                    if !(msg.text ?? "").isEmpty || msg.isDeleted {
                        Text(msg.isDeleted ? "Message deleted" : (msg.text ?? ""))
                            .font(.callout)
                            .italic(msg.isDeleted)
                    }
                    // DMs can only carry a quoted post — no image attachments exist in the lexicon.
                    if let embed = msg.embed {
                        QuotedPostCard(record: embed)
                            .frame(maxWidth: 260)
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(mine ? AnyShapeStyle(Color.accentColor.opacity(0.9)) : AnyShapeStyle(.background.secondary),
                            in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                .foregroundStyle(mine ? .white : .primary)

                if !reactions.isEmpty {
                    HStack(spacing: 4) {
                        ForEach(reactions, id: \.value) { reaction in
                            Button {
                                Task { await toggleReaction(msg, value: reaction.value) }
                            } label: {
                                HStack(spacing: 2) {
                                    Text(reaction.value).font(.caption2)
                                    if reaction.count > 1 {
                                        Text("\(reaction.count)").font(.caption2).foregroundStyle(.secondary)
                                    }
                                }
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(reaction.isMine ? AnyShapeStyle(Color.accentColor.opacity(0.2))
                                                            : AnyShapeStyle(.background.secondary),
                                            in: Capsule())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }
            if !mine { Spacer(minLength: 48) }
        }
        .frame(maxWidth: .infinity, alignment: mine ? .trailing : .leading)
        .contextMenu {
            if !msg.isDeleted {
                Button("Reply", systemImage: "arrowshape.turn.up.left") { replyingTo = msg }
                Menu {
                    ForEach(Self.quickReactions, id: \.self) { emoji in
                        Button(emoji) { Task { await toggleReaction(msg, value: emoji) } }
                    }
                } label: {
                    Label("React", systemImage: "face.smiling")
                }
                Button("Copy text", systemImage: "doc.on.doc") {
                    UIPasteboard.general.string = msg.text ?? ""
                }
            }
        }
    }

    /// The message this one replies to, when it's still in the loaded page.
    private func repliedMessage(_ msg: MessageView) -> MessageView? {
        guard let id = msg.replyTo?.messageId else { return nil }
        return transcript.message(id: id)
    }

    private func toggleReaction(_ msg: MessageView, value: String) async {
        let already = msg.groupedReactions(mine: session.activeDid)
            .first { $0.value == value }?.isMine == true
        try? await session.withChatRetry { [convoId, id = msg.id] t in
            if already {
                try await BskyAPI.removeReaction(t, convoId: convoId, messageId: id, value: value)
            } else {
                try await BskyAPI.addReaction(t, convoId: convoId, messageId: id, value: value)
            }
        }
        _ = await load()
    }

    private var composer: some View {
        VStack(spacing: 0) {
            if let replyingTo {
                HStack(spacing: 6) {
                    Image(systemName: "arrowshape.turn.up.left").font(.caption2)
                    Text(replyingTo.text ?? "").font(.caption2).lineLimit(1)
                    Spacer()
                    Button {
                        self.replyingTo = nil
                    } label: {
                        Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                    }
                }
                .foregroundStyle(.secondary)
                .padding(.horizontal, 16)
                .padding(.top, 6)
            }
            composerRow
        }
    }

    private var composerRow: some View {
        HStack(spacing: 8) {
            TextField("Message…", text: $text, axis: .vertical)
                .lineLimit(1...4)
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .glassEffect(in: Capsule())
            Button {
                Task { await send() }
            } label: {
                if sending { ProgressView() } else { Image(systemName: "arrow.up.circle.fill").font(.title2) }
            }
            .disabled(sending || text.trimmingCharacters(in: .whitespaces).isEmpty)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
    }

    /// Stop polling when the service asks us to back off. Reopening resumes the conversation.
    private func load() async -> Bool {
        do {
            let page = try await session.withChatRetry { [convoId] t in
                try await BskyAPI.messages(t, convoId: convoId)
            }
            guard !Task.isCancelled else { return false }
            if messages != page.messages { transcript = ChatTranscript(page.messages) }
            return true
        } catch let failure as XRPCError where failure.status == 429 || failure.status == 503 {
            error = "Chat updates paused. Reopen this conversation later to resume."
            return false
        } catch {
            return !Task.isCancelled
        }
    }

    private func send() async {
        let body = text.trimmingCharacters(in: .whitespaces)
        guard !body.isEmpty else { return }
        sending = true
        defer { sending = false }
        do {
            let sent = try await session.withChatRetry { [convoId, replyId = replyingTo?.id] t in
                try await BskyAPI.sendMessage(t, convoId: convoId, text: body,
                                              quoting: nil, replyTo: replyId)
            }
            if transcript.message(id: sent.id) == nil {
                transcript = ChatTranscript([sent] + messages)
            }
            text = ""
            replyingTo = nil
        } catch {
            self.error = friendlyError(error)
        }
    }
}
