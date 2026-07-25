import SwiftUI
import PhotosUI

/// Any user's profile: header, stats, tabs (Posts / Media / Videos / Likes), boards link.
struct ProfileScreen: View {
    let actor: String

    @Environment(SessionStore.self) private var session
    @Environment(AppSettings.self) private var settings
    @Environment(Router.self) private var router
    @State private var profile: ProfileViewDetailed?
    @State private var error: String?
    @State private var tab: ProfileTab = .posts
    @State private var items: [FeedViewPost] = []
    @State private var cursor: String?
    @State private var loading = false
    @State private var interactions = InteractionStore.shared
    @State private var showingEdit = false
    @State private var containerWidth: CGFloat = 390

    enum ProfileTab: String, CaseIterable {
        case posts = "Posts", media = "Media", videos = "Videos", likes = "Likes"
        var filter: String? {
            switch self {
            case .posts: "posts_and_author_threads"
            case .media: "posts_with_media"
            case .videos: "posts_with_video"
            case .likes: nil
            }
        }
    }

    private var isMe: Bool { profile?.did == session.activeDid }

    var body: some View {
        Group {
            if let profile {
                content(profile)
            } else if let error {
                ErrorRetryView(message: error) { await loadProfile() }
            } else {
                ProgressView()
            }
        }
        .navigationTitle(profile?.name ?? "")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if let profile {
                ToolbarItem(placement: .primaryAction) {
                    Menu {
                        profileMenu(profile)
                    } label: {
                        Image(systemName: "ellipsis.circle")
                    }
                }
            }
        }
        .sheet(isPresented: $showingEdit) {
            if let profile { EditProfileSheet(profile: profile) { updated in self.profile = updated } }
        }
        .task(id: actor) {
            await loadProfile()
            await loadFeed(reset: true)
        }
    }

    private func content(_ p: ProfileViewDetailed) -> some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0, pinnedViews: [.sectionHeaders]) {
                header(p)
                Section {
                    feedGrid
                } header: {
                    Picker("Tab", selection: $tab) {
                        ForEach(availableTabs, id: \.self) { Text($0.rawValue).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    .padding(8)
                    .background(.bar)
                }
            }
        }
        .refreshable {
            await loadProfile()
            await loadFeed(reset: true)
        }
        .onChange(of: tab) { Task { await loadFeed(reset: true) } }
    }

    private var availableTabs: [ProfileTab] {
        isMe ? ProfileTab.allCases : [.posts, .media, .videos]
    }

    private func header(_ p: ProfileViewDetailed) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            ZStack(alignment: .bottomLeading) {
                if let banner = p.banner.flatMap(URL.init(string:)) {
                    CachedImage(url: banner, targetWidth: 500)
                        .frame(height: 120)
                        .clipped()
                } else {
                    Rectangle().fill(.quaternary).frame(height: 120)
                }
                AvatarView(url: p.avatar, size: 76)
                    .overlay(Circle().strokeBorder(.background, lineWidth: 3))
                    .offset(x: 14, y: 38)
            }
            .padding(.bottom, 38)

            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(p.name).font(.title3.weight(.bold))
                        Text("@\(p.handle)").font(.subheadline).foregroundStyle(.secondary)
                    }
                    Spacer()
                    if isMe {
                        Button("Edit") { showingEdit = true }
                            .buttonStyle(.glass)
                    } else if session.isLoggedIn {
                        followButton(p)
                    }
                }

                if p.viewer?.blockedBy == true {
                    Label("This account has blocked you", systemImage: "hand.raised")
                        .font(.caption).foregroundStyle(.secondary)
                }

                HStack(spacing: 16) {
                    Button { router.push(.followers(actor: p.did)) } label: {
                        statText(p.followersCount, "followers")
                    }
                    Button { router.push(.following(actor: p.did)) } label: {
                        statText(p.followsCount, "following")
                    }
                    statText(p.postsCount, "posts")
                }
                .buttonStyle(.plain)
                .font(.subheadline)

                if let desc = p.description, !desc.isEmpty {
                    PostTextView(text: desc, facets: nil, font: .subheadline)
                }

                Button {
                    router.push(.boardsOf(actor: p.did))
                } label: {
                    Label("View boards", systemImage: "rectangle.stack")
                        .font(.subheadline)
                }
                .buttonStyle(.glass)
            }
            .padding(.horizontal, 14)
        }
    }

    private func statText(_ n: Int?, _ label: String) -> some View {
        HStack(spacing: 4) {
            Text(compactCount(n ?? 0)).font(.subheadline.weight(.semibold))
            Text(label).foregroundStyle(.secondary)
        }
    }

    private func followButton(_ p: ProfileViewDetailed) -> some View {
        let following = interactions.followUri(for: p.basic) != nil
        return Button(following ? "Following" : "Follow") {
            Task { await interactions.toggleFollow(profile: p.basic, session: session) }
        }
        .buttonStyle(.glassProminent)
        .tint(following ? .secondary : .accentColor)
    }

    @ViewBuilder
    private func profileMenu(_ p: ProfileViewDetailed) -> some View {
        if let url = bskyAppUrl(forProfile: p.handle) {
            ShareLink(item: url) { Label("Share profile", systemImage: "square.and.arrow.up") }
            Button { UIPasteboard.general.url = url } label: { Label("Copy link", systemImage: "link") }
            Link(destination: url) { Label("Open in Bluesky", systemImage: "safari") }
        }
        if session.isLoggedIn && !isMe {
            Divider()
            if let profile, profile.associated?.chat != nil || true {
                Button {
                    Task { await openChat(p) }
                } label: {
                    Label("Message", systemImage: "bubble.left")
                }
            }
            Button {
                Task {
                    if p.viewer?.muted == true {
                        try? await session.withAuthRetry { t in try await BskyAPI.unmuteActor(t, actor: p.did) }
                    } else {
                        try? await session.withAuthRetry { t in try await BskyAPI.muteActor(t, actor: p.did) }
                    }
                    await loadProfile()
                }
            } label: {
                Label(p.viewer?.muted == true ? "Unmute account" : "Mute account", systemImage: "speaker.slash")
            }
            Button(role: .destructive) {
                Task {
                    if let blockUri = p.viewer?.blocking {
                        try? await session.withAuthRetry { t in try await BskyAPI.deleteRecord(t, atUri: blockUri) }
                    } else if let did = session.activeDid {
                        _ = try? await session.withAuthRetry { t in try await BskyAPI.block(t, did: did, subject: p.did) }
                    }
                    await loadProfile()
                }
            } label: {
                Label(p.viewer?.blocking != nil ? "Unblock account" : "Block account", systemImage: "hand.raised")
            }
        }
    }

    private func openChat(_ p: ProfileViewDetailed) async {
        guard let convo = try? await session.withChatRetry({ t in
            try await BskyAPI.convoForMembers(t, members: [p.did])
        }) else { return }
        router.push(.convo(id: convo.id, title: p.name))
    }

    private var feedGrid: some View {
        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 8), count: 2), spacing: 8) {
            ForEach(items.filter { !interactions.isHidden($0.post.uri) }) { item in
                PostCardView(item: item, width: (containerWidth - 24) / 2)
            }
            if cursor != nil && !items.isEmpty {
                ProgressView().onAppear { Task { await loadFeed(reset: false) } }
            }
        }
        .padding(8)
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { containerWidth = $0 }
    }

    // MARK: Data

    private func loadProfile() async {
        do {
            profile = try await session.withAuthRetry { [actor] t in try await BskyAPI.profile(t, actor: actor) }
            error = nil
        } catch {
            self.error = friendlyError(error)
        }
    }

    private func loadFeed(reset: Bool) async {
        guard !loading else { return }
        loading = true
        defer { loading = false }
        if reset { items = []; cursor = nil }
        do {
            let page: BskyAPI.FeedPage = try await session.withAuthRetry { [actor, tab, cursor] t in
                if tab == .likes {
                    return try await BskyAPI.actorLikes(t, actor: actor, cursor: cursor)
                }
                return try await BskyAPI.authorFeed(t, actor: actor, filter: tab.filter, cursor: cursor)
            }
            let existing = Set(items.map(\.id))
            items += page.feed.filter { !existing.contains($0.id) }
            cursor = page.feed.isEmpty ? nil : page.cursor
        } catch {
            if reset { self.error = friendlyError(error) }
            cursor = nil
        }
    }
}

/// Profile tab root: my profile or a sign-in prompt; includes settings + account switcher.
struct MyProfileScreen: View {
    @Environment(SessionStore.self) private var session
    @Environment(Router.self) private var router

    var body: some View {
        Group {
            if let account = session.active {
                ProfileScreen(actor: account.did)
            } else {
                SignInPrompt(feature: "Your profile")
            }
        }
        .toolbar {
            ToolbarItem(placement: .topBarLeading) {
                NavigationLink {
                    SettingsScreen()
                } label: {
                    Label("Settings", systemImage: "gearshape")
                }
            }
            ToolbarItem(placement: .topBarTrailing) {
                accountMenu
            }
        }
    }

    private var accountMenu: some View {
        Menu {
            ForEach(session.accounts) { account in
                Button {
                    session.setActive(account.did)
                    InteractionStore.shared.reset()
                    BoardsStore.shared.reset()
                } label: {
                    if account.did == session.activeDid {
                        Label("@\(account.handle)", systemImage: "checkmark")
                    } else {
                        Text("@\(account.handle)")
                    }
                }
            }
            Divider()
            Button("Add account", systemImage: "plus") { router.showingLogin = true }
            if let did = session.activeDid {
                Button(role: .destructive) {
                    Task {
                        await session.logout(did: did)
                        InteractionStore.shared.reset()
                        BoardsStore.shared.reset()
                    }
                } label: {
                    Label("Sign out", systemImage: "rectangle.portrait.and.arrow.right")
                }
            }
        } label: {
            Label("Accounts", systemImage: "person.crop.circle.badge.checkmark")
        }
    }
}

/// Edit display name / bio / avatar / banner (artsky EditProfileModal).
struct EditProfileSheet: View {
    let profile: ProfileViewDetailed
    let onSaved: (ProfileViewDetailed) -> Void

    @Environment(SessionStore.self) private var session
    @Environment(\.dismiss) private var dismiss
    @State private var displayName: String
    @State private var bio: String
    @State private var avatarItem: PhotosPickerItem?
    @State private var bannerItem: PhotosPickerItem?
    @State private var busy = false
    @State private var error: String?

    init(profile: ProfileViewDetailed, onSaved: @escaping (ProfileViewDetailed) -> Void) {
        self.profile = profile
        self.onSaved = onSaved
        _displayName = State(initialValue: profile.displayName ?? "")
        _bio = State(initialValue: profile.description ?? "")
    }

    private var avatarLabel: String { avatarItem == nil ? "Change avatar" : "Avatar selected ✓" }
    private var bannerLabel: String { bannerItem == nil ? "Change banner" : "Banner selected ✓" }

    var body: some View {
        NavigationStack {
            Form {
                Section("Display name") {
                    TextField("Display name", text: $displayName)
                }
                Section("Bio") {
                    TextEditor(text: $bio).frame(minHeight: 90)
                }
                Section("Images") {
                    ImagePickerRow(title: avatarLabel, systemImage: "person.crop.circle",
                                   selection: $avatarItem)
                    ImagePickerRow(title: bannerLabel, systemImage: "photo.on.rectangle",
                                   selection: $bannerItem)
                }
                if let error {
                    Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(.red)
                }
            }
            .navigationTitle("Edit profile")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button(busy ? "Saving…" : "Save") { Task { await save() } }
                        .disabled(busy)
                }
            }
        }
    }

    private func save() async {
        guard let did = session.activeDid else { return }
        busy = true
        defer { busy = false }
        do {
            // Existing record (to preserve fields we don't edit).
            var record: [String: JSONValue] = [:]
            if let existing: BskyAPI.ListRecordsResponse = try? await session.withAuthRetry({ t in
                try await BskyAPI.listRecords(t, repo: did, collection: "app.bsky.actor.profile", limit: 1)
            }), let value = existing.records.first?.value.objectValue {
                record = value
            }
            record["$type"] = .string("app.bsky.actor.profile")
            record["displayName"] = .string(displayName)
            record["description"] = .string(bio)
            if let item = avatarItem, let blob = try await upload(item) { record["avatar"] = blob }
            if let item = bannerItem, let blob = try await upload(item) { record["banner"] = blob }
            _ = try await session.withAuthRetry { [record] t in
                try await BskyAPI.putRecord(t, repo: did, collection: "app.bsky.actor.profile", rkey: "self",
                                            record: .object(record))
            }
            var updated = profile
            updated.displayName = displayName
            updated.description = bio
            onSaved(updated)
            dismiss()
        } catch {
            self.error = friendlyError(error)
        }
    }

    private func upload(_ item: PhotosPickerItem) async throws -> JSONValue? {
        guard let data = try await item.loadTransferable(type: Data.self) else { return nil }
        // Downscale to keep uploads small (1 MB blob limit on many PDS hosts).
        let img = UIImage(data: data)
        let jpeg = img?.preparingThumbnail(of: CGSize(width: 1000, height: 1000))?.jpegData(compressionQuality: 0.85) ?? data
        return try await session.withAuthRetry { t in
            try await BskyAPI.uploadBlob(t, data: jpeg, mimeType: "image/jpeg")
        }
    }
}

/// Followers / following list.
struct FollowListScreen: View {
    enum Mode { case followers, following }
    let actor: String
    let mode: Mode

    @Environment(SessionStore.self) private var session
    @Environment(Router.self) private var router
    @State private var users: [ProfileViewBasic] = []
    @State private var cursor: String?
    @State private var loading = false
    @State private var interactions = InteractionStore.shared

    var body: some View {
        List {
            ForEach(users) { user in
                Button {
                    router.push(.profile(actor: user.did))
                } label: {
                    HStack(spacing: 10) {
                        AvatarView(url: user.avatar, size: 40)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(user.name).font(.subheadline.weight(.medium)).lineLimit(1)
                            Text("@\(user.handle)").font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        }
                        Spacer()
                        if session.isLoggedIn && user.did != session.activeDid {
                            let following = interactions.followUri(for: user) != nil
                            Button(following ? "Following" : "Follow") {
                                Task { await interactions.toggleFollow(profile: user, session: session) }
                            }
                            .buttonStyle(.bordered)
                            .font(.caption)
                        }
                    }
                }
                .buttonStyle(.plain)
            }
            if cursor != nil || users.isEmpty {
                ProgressView()
                    .frame(maxWidth: .infinity)
                    .onAppear { Task { await load() } }
            }
        }
        .listStyle(.plain)
        .navigationTitle(mode == .followers ? "Followers" : "Following")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func load() async {
        guard !loading else { return }
        loading = true
        defer { loading = false }
        do {
            let (page, next): ([ProfileViewBasic], String?) = try await session.withAuthRetry { [actor, mode, cursor] t in
                if mode == .followers {
                    let r = try await BskyAPI.followers(t, actor: actor, cursor: cursor)
                    return (r.followers, r.cursor)
                } else {
                    let r = try await BskyAPI.follows(t, actor: actor, cursor: cursor)
                    return (r.follows, r.cursor)
                }
            }
            let existing = Set(users.map(\.did))
            users += page.filter { !existing.contains($0.did) }
            cursor = page.isEmpty ? nil : next
        } catch {
            cursor = nil
        }
    }
}


/// PhotosPicker row. The label text is copied into a local before the picker's
/// `@Sendable` label closure captures it, keeping it off the main actor.
private struct ImagePickerRow: View {
    let title: String
    let systemImage: String
    @Binding var selection: PhotosPickerItem?

    var body: some View {
        let (title, systemImage) = (self.title, self.systemImage)
        return PhotosPicker(selection: $selection, matching: .images) {
            Label(title, systemImage: systemImage)
        }
    }
}
