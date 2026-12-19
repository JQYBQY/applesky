import SwiftUI

extension ForumSpace {
    var hostURL: URL? {
        guard let host, host.hasPrefix("did:web:"), host.hasSuffix("#atgrp") else { return nil }
        let domain = String(host.dropFirst(8).dropLast(6))
        return AtmosphereDirectory.domain(domain)
    }

    var membersSpace: String { "at:space/\(did)/org.atgrp.members/self" }

    /// A scoped service token is the only credential sent to the group host.
    @MainActor func action(_ method: String, fields: [String: JSONValue] = [:],
                           session: SessionStore, watch: ForumWatch) async throws -> JSONValue {
        guard let hostURL, let host, session.forum === watch,
              try await verifiedHost() == hostURL else { throw URLError(.badURL) }
        let token = try await session.forumRead(for: watch) { t in
            try await BskyAPI.serviceAuth(t, aud: host, lxm: method, lifetime: 60)
        }
        guard session.forum === watch else { throw CancellationError() }
        let client = XRPCTransport(service: hostURL, auth: .bearer(token))
        var values = fields
        values["group"] = .string(did)
        let body = JSONValue.object(values)
        if method == "org.atgrp.requestJoin" { return try await client.post(method, input: body) }
        let _: EmptyResponse = try await client.post(method, input: body)
        return .null
    }

    static let subscription = "social.coves.community.subscription"

    func subscriptions(_ t: XRPCTransport, owner: String) async throws -> [String] {
        var cursor: String?, seen = Set<String>(), keys: [String] = []
        repeat {
            let page = try await BskyAPI.listRecords(t, repo: owner, collection: Self.subscription, cursor: cursor)
            for row in page.records {
                guard let at = ATUri(row.uri), at.did == owner, at.collection == Self.subscription,
                      row.value.string("subject") == did, row.value.string("endedAt") == nil else { continue }
                keys.append(at.rkey)
            }
            cursor = page.cursor
            if let cursor, !seen.insert(cursor).inserted { throw URLError(.cannotParseResponse) }
        } while cursor != nil
        return keys
    }

    func confirm(_ t: XRPCTransport, owner: String, leave: Bool) async throws {
        var fields: [String: JSONValue] = ["space": .string(membersSpace), "repo": .string(owner),
            "collection": .string("org.atgrp.confirmation"), "rkey": .string("self")]
        if !leave {
            fields["record"] = .object(["$type": .string("org.atgrp.confirmation"), "createdAt": .string(isoNow())])
        }
        let _: EmptyResponse = try await t.post(leave ? "com.atproto.space.deleteRecord" : "com.atproto.space.putRecord",
                                                input: JSONValue.object(fields))
    }
}

struct ForumMembership: View {
    let space: ForumSpace
    let watch: ForumWatch
    let policy: String?
    @Environment(SessionStore.self) private var session
    @State private var joined = false
    @State private var pending = false
    @State private var busy = true
    @State private var confirm = false
    @State private var message: String?
    private var group: Bool { space.network == .groups }
    private var title: String {
        if !group { return joined ? "Unsubscribe" : "Subscribe on Coves" }
        if joined { return "Leave group" }
        if pending { return "Check join request" }
        return (policy ?? space.policy) == "open" ? "Join group" : "Request to join"
    }
    private var pendingKey: String { "Forum.pending.\(session.activeDid ?? "").\(space.did)" }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if group && ((policy ?? space.policy) == "invite" || space.hostURL == nil) && !joined {
                if let url = space.hostURL { Link("Manage membership at host", destination: url) }
            } else {
                Button { confirm = true } label: {
                    HStack {
                        Label(title, systemImage: joined ? "person.badge.minus" : "person.badge.plus")
                        if busy { ProgressView() }
                    }
                }
                .disabled(busy)
            }
            if let message { Text(message).font(.footnote).foregroundStyle(.secondary) }
            if pending {
                Button("Withdraw request", role: .destructive) { Task { await change(cancel: true) } }.disabled(busy)
            }
        }
        .buttonStyle(.borderless)
        .task(id: space.id) { await check() }
        .alert(title + "?", isPresented: $confirm) {
            Button(title) { Task { await change() } }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(group ? (joined ? "You may lose access to members-only spaces." :
                "Your account will request access and confirm your membership when admitted. Group members may see you on the roster.") :
                (joined ? "Remove this subscription from your public account." : "This creates a public subscription on your AT Protocol account."))
        }
    }

    private func check() async {
        guard let did = session.activeDid, session.forum === watch else { return }
        defer { busy = false }
        do {
            if group {
                pending = UserDefaults.standard.bool(forKey: pendingKey)
                let result: JSONValue = try await session.forumRead(for: watch) { [space] t in
                    try await t.get("com.atproto.space.listRecords", params: ["repo": did, "space": space.membersSpace,
                        "collection": "org.atgrp.confirmation", "limit": "1"])
                }
                joined = result.array("records").contains { $0["value"]?.string("$type") == "org.atgrp.confirmation" }
            } else {
                joined = try await session.forumRead(for: watch) { [space] t in
                    try await !space.subscriptions(t, owner: did).isEmpty
                }
            }
        } catch let error as XRPCError where group && ["SpaceNotFound", "RepoNotFound", "RecordNotFound"].contains(error.code ?? "") {
            joined = false
        } catch { message = "Membership couldn’t be verified. Check with the community host." }
    }

    private func change(cancel: Bool = false) async {
        guard let did = session.activeDid, session.forum === watch, !busy else { return }
        busy = true
        defer { busy = false }
        do {
            if group {
                let method = cancel ? "cancelJoinRequest" : joined ? "leaveGroup" : "requestJoin"
                let result = try await space.action("org.atgrp." + method, session: session, watch: watch)
                guard session.forum === watch else { return }
                pending = result.string("status") == "pending"
                UserDefaults.standard.set(pending, forKey: pendingKey)
                if pending { message = "Your request is awaiting approval."; return }
                if cancel { message = "Request withdrawn."; return }
                let leave = joined
                guard leave || result.string("status") == "admitted" else { throw URLError(.badServerResponse) }
                do {
                    try await session.forumRead(for: watch) { [space] t in try await space.confirm(t, owner: did, leave: leave) }
                } catch {
                    message = leave ? "You left the group. Your old roster confirmation couldn’t be cleared." :
                        "The group admitted you. Finish confirming membership at the group host."
                    joined = !leave
                    return
                }
                joined = !leave
            } else {
                let remove = joined
                try await session.forumRead(for: watch) { [space] t in
                    let keys = try await space.subscriptions(t, owner: did)
                    if remove {
                        for key in keys {
                            try await BskyAPI.deleteRecord(t, repo: did, collection: ForumSpace.subscription, rkey: key)
                        }
                    } else if keys.isEmpty {
                        let record = JSONValue.object(["$type": .string(ForumSpace.subscription),
                            "subject": .string(space.did), "createdAt": .string(isoNow())])
                        _ = try await BskyAPI.createRecord(t, repo: did, collection: ForumSpace.subscription, record: record)
                    }
                }
                joined = !remove
            }
            guard session.forum === watch else { return }
            if joined && !ForumSpaceBookmarks.list(did).contains(where: { $0.id == space.id }) {
                ForumSpaceBookmarks.toggle(space, did: did)
                NotificationCenter.default.post(name: .forumSpacesChanged, object: nil)
            }
            message = joined ? (group ? "Joined group." : "Subscribed.") : (group ? "Left group." : "Unsubscribed.")
        } catch { message = "Couldn’t confirm this change. \(friendlyError(error) ?? "Check with the host.")" }
    }
}

extension Notification.Name {
    static let forumSpacesChanged = Notification.Name("forumSpacesChanged")
}


struct GroupReport: View {
    let space: ForumSpace
    let watch: ForumWatch
    @Environment(SessionStore.self) private var session
    @State private var showing = false
    @State private var subject = ""
    @State private var reason = ""
    @State private var result: String?
    @State private var sending = false
    var body: some View {
        Button("Report to group moderators", systemImage: "flag") { showing = true }.disabled(sending)
            .alert("Report to group moderators", isPresented: $showing) {
                TextField("Account DID or group record URI", text: $subject).textInputAutocapitalization(.never)
                TextField("What happened?", text: $reason)
                Button("Send report") {
                    sending = true
                    Task {
                        defer { sending = false }
                        do {
                            _ = try await space.action("org.atgrp.mod.submitReport", fields: [
                                "subject": .string(subject), "reasonType": .string("org.atgrp.mod.defs#reasonOther"),
                                "reason": .string(reason)], session: session, watch: watch)
                            result = "Report sent."
                            subject = ""; reason = ""
                        } catch { result = friendlyError(error) ?? "Couldn’t confirm this report." }
                    }
                }.disabled(!(subject.hasPrefix("did:") || subject.hasPrefix("at:space/\(space.did)/")) || reason.isEmpty || reason.count > 2000)
                Button("Cancel", role: .cancel) {}
            } message: { Text("Your account sends this report to the host of \(space.title).") }
        if let result { Text(verbatim: result).font(.footnote).foregroundStyle(.secondary) }
    }
}
