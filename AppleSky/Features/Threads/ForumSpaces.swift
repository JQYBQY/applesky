import SwiftUI

enum ForumNetwork: String, CaseIterable, Codable {
    case groups = "Groups", coves = "Coves", tags = "Tags"
}

struct ForumSpace: Identifiable, Codable, Hashable, Sendable {
    let network: ForumNetwork
    let did: String
    let handle: String
    let title: String
    let about: String?
    let host: String?
    let policy: String?
    let route: String
    let subscribers: Int?
    var id: String { network.rawValue + "/" + did }
    var url: URL {
        if network == .groups { return URL(string: "https://bsky.app/profile")!.appending(component: did) }
        return URL(string: "https://coves.social/c")!.appending(component: route)
    }

    init?(_ value: JSONValue, network: ForumNetwork) {
        guard let did = value.string("did"), did.hasPrefix("did:"),
              let handle = value.string("handle"), !handle.isEmpty,
              handle.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "-" || $0 == "." }) else { return nil }
        self.network = network
        self.did = did
        self.handle = handle
        title = value.string("displayName") ?? value.string("name") ?? handle
        about = value.string("description")
        host = value.string("host")
        policy = value.string("joinPolicy")
        if network == .coves {
            guard value.string("visibility") == "public", value["isNSFW"]?.boolValue != true,
                  value["isNsfw"]?.boolValue != true, value["nsfw"]?.boolValue != true,
                  let name = value.string("name"), !name.isEmpty else { return nil }
            let origin = value.string("origin") ?? "coves.social"
            route = origin == "coves.social" ? name : name + "@" + origin
        } else {
            guard host != nil else { return nil }
            route = handle
        }
        subscribers = value["bridgedStats"]?.integer("subscribers") ?? value.integer("subscriberCount")
    }
}

extension JSONValue {
    func string(_ field: String) -> String? { self[field]?.stringValue }
    func array(_ field: String) -> [JSONValue] { self[field]?.arrayValue ?? [] }
    func integer(_ field: String) -> Int? {
        if case let .int(value) = self[field] { return value }
        return nil
    }
}

enum ForumDirectory {
    static let coves = XRPCTransport(service: URL(string: "https://coves.social")!)

    static func load(_ network: ForumNetwork, query: String) async throws -> [ForumSpace] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if network == .groups { return try await AtmosphereDirectory.page(cursor: nil).groups }
        let page: JSONValue = try await coves.get("social.coves.community." + (q.isEmpty ? "list" : "search"),
            params: ["limit": "50", "q": q.isEmpty ? nil : q, "visibility": "public"])
        return page.array("communities").compactMap { ForumSpace($0, network: .coves) }
    }
}

enum CommunityAction {
    case topic(String)
    case profile(String)
    case share(GridShareRequest)
    case reply(PostView)
    case compose(ForumSpace, String)
}

struct ForumDirectoryList: View {
    let perform: (CommunityAction) -> Void
    @State private var directory: [ForumSpace] = []
    @State private var cursor: String?
    @State private var paging = false
    let network: ForumNetwork
    let watch: ForumWatch
    @State private var query = ""
    @State private var items: [ForumSpace] = []
    @State private var failed = false
    @State private var loading = false
    @Environment(SessionStore.self) private var session
    @State private var saved: [ForumSpace] = []
    var body: some View {
        Section {
            TextField(network == .groups ? "Search groups or enter a handle" : "Find a Coves community", text: $query)
                .textInputAutocapitalization(.never).autocorrectionDisabled()
        } footer: {
            Text(network == .groups ? "Search loaded groups or enter a complete handle or DID. Additional results come from the AT Protocol relay." :
                    "Public Coves forums, including communities from connected networks.")
        }
        if !saved.isEmpty && query.isEmpty {
            Section("Saved on this device") { ForEach(saved) { item in link(item) } }
        }
        if network == .groups {
            NavigationLink {
                NewCommunity(watch: watch, perform: perform)
            } label: { Label("Create community", systemImage: "person.3.sequence.fill").foregroundStyle(.tint) }
            if !saved.isEmpty {
                NavigationLink {
                    List { CommunityFeed(spaces: saved, watch: watch, perform: perform) }
                        .navigationTitle("My communities")
                } label: { Label("Across saved groups", systemImage: "rectangle.stack") }
            }
        }
        Section(network == .groups ? "Atmosphere Groups" : "Coves communities") {
            if loading { ProgressView().frame(maxWidth: .infinity) }
            else if failed { Button("Couldn’t load communities. Retry") { Task { await load() } } }
            else if items.isEmpty { Text("No matching communities").foregroundStyle(.secondary) }
            else { ForEach(items) { item in link(item) } }
            if cursor != nil && !loading {
                Button(paging ? "Loading…" : "Load more groups") { Task { await load(more: true) } }.disabled(paging)
            }
        }
        .onAppear {
            if let did = session.activeDid { saved = ForumSpaceBookmarks.list(did).filter { $0.network == network } }
        }
        .task(id: query) {
            if !query.isEmpty { try? await Task.sleep(for: .milliseconds(350)) }
            if !Task.isCancelled { await load() }
        }
    }

    private func link(_ space: ForumSpace) -> some View {
        NavigationLink {
            ForumSpacePage(space: space, watch: watch, perform: perform)
        } label: {
            VStack(alignment: .leading, spacing: 4) {
                Text(verbatim: space.title).font(.headline)
                Text(verbatim: space.network == .groups ? "@" + space.handle : "!" + space.route)
                    .font(.caption).foregroundStyle(.secondary)
                if let about = space.about { Text(verbatim: about).font(.subheadline).lineLimit(2) }
                if let count = space.subscribers, count > 0 {
                    Text("\(count) subscribers").font(.caption).foregroundStyle(.secondary)
                }
            }.padding(.vertical, 4)
        }
    }

    private func load(more: Bool = false) async {
        let requested = query
        if more { paging = true } else { loading = true }
        defer { if more { paging = false } }
        do {
            var results: [ForumSpace]
            if network == .groups {
                let term = requested.trimmingCharacters(in: .whitespacesAndNewlines)
                    .trimmingCharacters(in: CharacterSet(charactersIn: "@")).lowercased()
                if directory.isEmpty || more {
                    let page = try await AtmosphereDirectory.page(cursor: more ? cursor : nil)
                    guard query == requested, !Task.isCancelled else { return }
                    cursor = page.cursor
                    for space in page.groups where !directory.contains(where: { $0.did == space.did }) {
                        directory.append(space)
                    }
                }
                results = directory.filter { term.isEmpty || $0.handle.contains(term) || $0.did == term }
                if !more && (term.contains(".") || term.hasPrefix("did:")), !results.contains(where: { $0.handle == term }),
                   let direct = try? await AtmosphereDirectory.lookup(term, verify: true) {
                    if !results.contains(where: { $0.did == direct.did }) { results.insert(direct, at: 0) }
                }
            } else {
                results = try await ForumDirectory.load(network, query: requested)
            }
            guard query == requested, !Task.isCancelled else { return }
            items = results
            failed = false
        } catch {
            guard query == requested, !Task.isCancelled else { return }
            failed = true
        }
        loading = false
    }
}

enum ForumSpaceBookmarks {
    static func list(_ did: String) -> [ForumSpace] {
        guard let data = UserDefaults.standard.data(forKey: "Forum.spaces." + did) else { return [] }
        return (try? JSONDecoder().decode([ForumSpace].self, from: data)) ?? []
    }
    static func toggle(_ space: ForumSpace, did: String) {
        var items = list(did)
        if items.contains(where: { $0.id == space.id }) { items.removeAll { $0.id == space.id } }
        else { items.insert(space, at: 0) }
        if let data = try? JSONEncoder().encode(items) { UserDefaults.standard.set(data, forKey: "Forum.spaces." + did) }
    }
}


struct ForumSpacePage: View {
    let space: ForumSpace
    let watch: ForumWatch
    let perform: (CommunityAction) -> Void
    @State private var title = ""
    @State private var policy: String?
    @State private var verified = false
    @State private var memberMessage: String?
    @State private var readingMembers = false
    @Environment(SessionStore.self) private var session
    @State private var about = ""
    @State private var saved = false
    @State private var people: [String] = []
    @State private var rules: [String] = []
    @State private var discussions: [CovesTopic] = []
    @State private var loading = true
    @State private var failed = false
    private var group: Bool { space.network == .groups }

    var body: some View {
        List {
            Section {
                VStack(alignment: .leading, spacing: 6) {
                    Text(verbatim: title.isEmpty ? space.title : title).font(.title2.bold())
                    Text(verbatim: group ? "@" + space.handle : "!" + space.route).foregroundStyle(.secondary)
                    if !about.isEmpty { Text(verbatim: about).font(.subheadline).textSelection(.enabled) }
                }
                if let policy { LabeledContent("Joining", value: policy.capitalized) }
                if !group || verified { ForumMembership(space: space, watch: watch, policy: policy) }
                if !group { Link("Participate on Coves", destination: space.url) }
            } header: { Text(group ? "Atmosphere Group" : "Coves") }
            if loading { ProgressView() }
            if failed { Button("Some details couldn’t load. Retry") { Task { await load() } } }
            if group && verified {
                CommunityFeed(spaces: [space], watch: watch, perform: perform)
            }
            if !rules.isEmpty {
                Section("Rules") {
                    ForEach(rules.indices, id: \.self) { i in Text(verbatim: rules[i]) }
                }
            }
            if !people.isEmpty {
                Section("People and roles") {
                    ForEach(people, id: \.self) { person in Text(verbatim: person).textSelection(.enabled) }
                }
            }
            if group {
                Section {
                    if verified {
                        Button("Load members, roles and rules", systemImage: "person.2") {
                            Task { await loadMembers() }
                        }.disabled(readingMembers)
                        if let memberMessage { Text(memberMessage).font(.footnote) }
                        GroupReport(space: space, watch: watch)
                    }
                    if verified, let host = space.hostURL {
                        Link("Manage roles, requests and moderation", destination: host)
                    }
                } header: { Text("Group management") } footer: {
                    Text("Some rosters are private. Sign in at the group host to use the permissions assigned to you.")
                }
            } else {
                Section("Discussions") {
                    if discussions.isEmpty && !loading { Text("No public topics available").foregroundStyle(.secondary) }
                    ForEach(discussions) { post in
                        Link(destination: post.url) {
                            VStack(alignment: .leading, spacing: 6) {
                                Text(verbatim: post.title).foregroundStyle(.primary).lineLimit(4)
                                Text(verbatim: "↑ \(post.score)   ·   \(post.comments) replies   ·   @\(post.handle)")
                                    .font(.caption).foregroundStyle(.secondary)
                            }.padding(.vertical, 4)
                        }
                    }
                }
            }
        }
        .navigationTitle(space.title).navigationBarTitleDisplayMode(.inline)
        .toolbar {
            Button(saved ? "Remove shortcut" : "Save shortcut", systemImage: saved ? "bookmark.fill" : "bookmark") {
                guard let did = session.activeDid, session.forum === watch else { return }
                ForumSpaceBookmarks.toggle(space, did: did)
                saved.toggle()
            }
            if group {
                ShareLink(item: "@" + space.handle) { Label("Share", image: "SharePlane") }
            } else {
                ShareLink(item: space.url) { Label("Share", image: "SharePlane") }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .forumSpacesChanged)) { _ in
            if let did = session.activeDid { saved = ForumSpaceBookmarks.list(did).contains { $0.id == space.id } }
        }
        .task { await load() }
        .refreshable { await load() }
    }

    private func loadMembers() async {
        guard !readingMembers, session.forum === watch else { return }
        readingMembers = true
        defer { readingMembers = false }
        do {
            let service = try await space.verifiedHost()
            let spaceID = space.membersSpace
            let response: JSONValue = try await session.forumRead(for: watch) { client in
                try await client.get("com.atproto.space.getDelegationToken", params: ["space": spaceID])
            }
            guard let token = response.string("token"), session.forum === watch else { throw CancellationError() }
            let records = try await space.records(service: service, space: spaceID, delegation: token)
            guard session.forum === watch else { return }
            rules = records.filter { $0.string("collection") == "org.atgrp.rule" }
                .sorted { ($0["value"]?.integer("order") ?? 0) < ($1["value"]?.integer("order") ?? 0) }
                .map { [$0["value"]?.string("title"), $0["value"]?.string("text")].compactMap { $0 }.joined(separator: "\n") }
            people = records.compactMap { row in
                guard row.string("collection") == "org.atgrp.membership", let member = row.string("rkey") else { return nil }
                let roles = row["value"]?.array("roles").compactMap(\.stringValue) ?? []
                return roles.joined(separator: ", ") + " · " + member
            }
            memberMessage = "Group assignments visible to your account. Membership requires confirmation from each person."
        } catch { memberMessage = "Member access unavailable. Check your permissions at the host." }
    }

    private func load() async {
        if let did = session.activeDid { saved = ForumSpaceBookmarks.list(did).contains { $0.id == space.id } }
        about = space.about ?? ""
        failed = false
        loading = true
        defer { loading = false }
        let params = [group ? "group" : "community": space.did]
        do {
            if group {
                verified = false
                let service = try await space.verifiedHost()
                verified = true
                let rows = try await space.records(service: service, space: space.metaSpace)
                let profile = rows.first { $0.string("collection") == "org.atgrp.about" }?["value"]
                title = profile?.string("displayName") ?? space.handle
                about = profile?.string("description") ?? ""
                policy = rows.first { $0.string("collection") == "org.atgrp.config" }?["value"]?.string("joinPolicy")
            } else {
                let feed: JSONValue = try await ForumDirectory.coves.get("social.coves.feed.getFeed",
                    params: ["scope": "community", "community": space.did, "limit": "30"])
                discussions = feed.array("feed").compactMap { CovesTopic($0, space: space) }
                let info: JSONValue = try await ForumDirectory.coves.get("social.coves.community.get", params: params)
                about = info.string("description") ?? about
                let mods: JSONValue = try await ForumDirectory.coves.get("social.coves.community.getModerators", params: params)
                people = ([mods["owner"]].compactMap { $0 } + mods.array("moderators")).compactMap { item in
                    item.string("subject").map { (item.string("role") ?? "Moderator") + " · " + $0 }
                }
            }
        } catch { if !Task.isCancelled { failed = true } }
    }
}

struct CovesTopic: Identifiable {
    let id, title, handle: String
    let url: URL
    let comments, score: Int

    init?(_ item: JSONValue, space: ForumSpace) {
        guard let post = item["post"], let uri = post.string("uri"), let at = ATUri(uri),
              post.string("status") == "accepted", let record = post["record"],
              record.string("community") == space.did, let author = post["author"],
              author.string("did") == at.did, let name = author.string("handle"),
              post.array("labels").isEmpty, record.array("labels").isEmpty,
              record["nsfw"]?.boolValue != true, post["isNSFW"]?.boolValue != true,
              let heading = record.string("title") ?? record.string("content") else { return nil }
        id = uri
        handle = name
        title = String(heading.prefix(300))
        url = space.url.appending(path: "post").appending(path: name).appending(path: at.rkey)
        comments = post["stats"]?.integer("commentCount") ?? 0
        score = post["stats"]?.integer("score") ?? 0
    }
}
