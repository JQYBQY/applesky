import SwiftUI

/// DM conversation list with message requests (artsky ChatModal parity).
struct ChatListScreen: View {
    @Environment(SessionStore.self) private var session
    @Environment(Router.self) private var router
    @Environment(\.dismiss) private var dismiss
    @State private var convos: [ConvoView] = []
    @State private var loading = false
    @State private var error: String?
    @State private var openConvo: ConvoView?

    var body: some View {
        NavigationStack {
            Group {
                if !session.isLoggedIn {
                    SignInPrompt(feature: "Chat")
                } else if let error, convos.isEmpty {
                    ErrorRetryView(message: error) { await load() }
                } else if convos.isEmpty && loading {
                    ProgressView()
                } else if convos.isEmpty {
                    ContentUnavailableView("No conversations", systemImage: "bubble.left.and.bubble.right",
                                           description: Text("Start a chat from someone's profile."))
                } else {
                    list
                }
            }
            .navigationTitle("Chat")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Done") { dismiss() } }
            }
            .navigationDestination(item: $openConvo) { convo in
                ConvoScreen(convoId: convo.id, title: peerName(convo))
            }
            .task { await load() }
        }
    }

    private var requests: [ConvoView] { convos.filter { $0.status == "request" } }
    private var accepted: [ConvoView] { convos.filter { $0.status != "request" } }

    private var list: some View {
        List {
            if !requests.isEmpty {
                Section("Message requests") {
                    ForEach(requests) { convo in row(convo) }
                }
            }
            Section {
                ForEach(accepted) { convo in row(convo) }
            }
        }
        .listStyle(.plain)
        .refreshable { await load() }
    }

    private func peer(_ convo: ConvoView) -> ProfileViewBasic? {
        convo.members.first { $0.did != session.activeDid } ?? convo.members.first
    }

    private func peerName(_ convo: ConvoView) -> String {
        peer(convo)?.name ?? "Chat"
    }

    private func row(_ convo: ConvoView) -> some View {
        Button {
            openConvo = convo
        } label: {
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
        }
        .buttonStyle(.plain)
        .swipeActions {
            Button("Leave", role: .destructive) {
                Task {
                    try? await session.withChatRetry { t in try await BskyAPI.leaveConvo(t, convoId: convo.id) }
                    convos.removeAll { $0.id == convo.id }
                }
            }
            Button(convo.muted == true ? "Unmute" : "Mute") {
                Task {
                    try? await session.withChatRetry { t in
                        try await BskyAPI.muteConvo(t, convoId: convo.id, mute: convo.muted != true)
                    }
                    await load()
                }
            }
            if convo.status == "request" {
                Button("Accept") {
                    Task {
                        try? await session.withChatRetry { t in try await BskyAPI.acceptConvo(t, convoId: convo.id) }
                        await load()
                    }
                }
                .tint(.green)
            }
        }
    }

    private func load() async {
        guard session.isLoggedIn, !loading else { return }
        loading = true
        defer { loading = false }
        do {
            convos = try await session.withChatRetry { t in try await BskyAPI.listConvos(t) }.convos
            error = nil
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
    @State private var messages: [MessageView] = []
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
        .safeAreaInset(edge: .bottom) { composer }
        .task {
            await load()
            try? await session.withChatRetry { t in try await BskyAPI.updateRead(t, convoId: convoId) }
            // Poll for new messages while the conversation is open.
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(6))
                await load()
            }
        }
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
        return messages.first { $0.id == id }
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
        await load()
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

    private func load() async {
        if let page = try? await session.withChatRetry({ [convoId] t in
            try await BskyAPI.messages(t, convoId: convoId)
        }) {
            messages = page.messages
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
            messages.insert(sent, at: 0)
            text = ""
            replyingTo = nil
        } catch {
            self.error = friendlyError(error)
        }
    }
}
