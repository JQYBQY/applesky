import Foundation

// MARK: - Lists

/// `app.bsky.graph.defs#listView`. Purpose is `#curatelist` (a feed you can read) or
/// `#modlist` (a mute/block list) — the two behave differently enough that the UI splits them.
struct ListView: Codable, Hashable, Identifiable, Sendable {
    var uri: String
    var cid: String?
    var name: String
    var purpose: String?
    var description: String?
    var descriptionFacets: [Facet]?
    var avatar: String?
    var listItemCount: Int?
    var creator: ProfileViewBasic?
    var indexedAt: String?
    var viewer: ListViewerState?
    var id: String { uri }

    var isModList: Bool { purpose?.hasSuffix("modlist") == true }
    var isCurateList: Bool { purpose?.hasSuffix("curatelist") == true }
}

struct ListViewerState: Codable, Hashable, Sendable {
    var muted: Bool?
    /// at-uri of my listblock record.
    var blocked: String?
}

struct ListItemView: Codable, Hashable, Identifiable, Sendable {
    var uri: String
    var subject: ProfileViewBasic
    var id: String { uri }
}

// MARK: - Starter packs

struct StarterPackView: Codable, Hashable, Identifiable, Sendable {
    var uri: String
    var cid: String?
    var record: JSONValue?
    var creator: ProfileViewBasic?
    var list: ListView?
    var listItemsSample: [ListItemView]?
    var feeds: [GeneratorView]?
    var joinedWeekCount: Int?
    var joinedAllTimeCount: Int?
    var indexedAt: String?
    var id: String { uri }

    var name: String { record?["name"]?.stringValue ?? list?.name ?? "Starter pack" }
    var details: String? { record?["description"]?.stringValue }
}

extension BskyAPI {

    // MARK: Lists

    struct ListsResponse: Decodable, Sendable {
        var cursor: String?
        var lists: [ListView]
    }

    struct ListResponse: Decodable, Sendable {
        var cursor: String?
        var list: ListView
        var items: [ListItemView]
    }

    /// Lists created by an actor.
    static func lists(_ t: XRPCTransport, actor: String, cursor: String? = nil) async throws -> ListsResponse {
        try await t.get("app.bsky.graph.getLists", params: ["actor": actor, "limit": "50", "cursor": cursor])
    }

    static func list(_ t: XRPCTransport, uri: String, cursor: String? = nil) async throws -> ListResponse {
        try await t.get("app.bsky.graph.getList", params: ["list": uri, "limit": "50", "cursor": cursor])
    }

    /// Posts from everyone on a curate list — a list used as a feed.
    static func listFeed(_ t: XRPCTransport, uri: String, limit: Int = 30, cursor: String? = nil) async throws -> FeedPage {
        try await t.get("app.bsky.feed.getListFeed",
                        params: ["list": uri, "limit": String(limit), "cursor": cursor])
    }

    static func listMutes(_ t: XRPCTransport, cursor: String? = nil) async throws -> ListsResponse {
        try await t.get("app.bsky.graph.getListMutes", params: ["limit": "50", "cursor": cursor])
    }

    static func listBlocks(_ t: XRPCTransport, cursor: String? = nil) async throws -> ListsResponse {
        try await t.get("app.bsky.graph.getListBlocks", params: ["limit": "50", "cursor": cursor])
    }

    static func muteList(_ t: XRPCTransport, uri: String) async throws {
        struct In: Encodable { var list: String }
        _ = try await t.post("app.bsky.graph.muteActorList", input: In(list: uri), as: EmptyResponse.self)
    }

    static func unmuteList(_ t: XRPCTransport, uri: String) async throws {
        struct In: Encodable { var list: String }
        _ = try await t.post("app.bsky.graph.unmuteActorList", input: In(list: uri), as: EmptyResponse.self)
    }

    /// Blocking a list is a record, not a procedure — returns the listblock at-uri.
    static func blockList(_ t: XRPCTransport, did: String, listUri: String) async throws -> String {
        let record: JSONValue = .object([
            "$type": .string("app.bsky.graph.listblock"),
            "subject": .string(listUri),
            "createdAt": .string(isoNow()),
        ])
        return try await createRecord(t, repo: did, collection: "app.bsky.graph.listblock", record: record).uri
    }

    /// Creates a curate or moderation list.
    static func createList(_ t: XRPCTransport, did: String, name: String,
                           purpose: String, description: String?) async throws -> String {
        var record: [String: JSONValue] = [
            "$type": .string("app.bsky.graph.list"),
            "name": .string(name),
            "purpose": .string(purpose),
            "createdAt": .string(isoNow()),
        ]
        if let description, !description.isEmpty { record["description"] = .string(description) }
        return try await createRecord(t, repo: did, collection: "app.bsky.graph.list",
                                      record: .object(record)).uri
    }

    static func addToList(_ t: XRPCTransport, did: String, listUri: String, subjectDid: String) async throws -> String {
        let record: JSONValue = .object([
            "$type": .string("app.bsky.graph.listitem"),
            "subject": .string(subjectDid),
            "list": .string(listUri),
            "createdAt": .string(isoNow()),
        ])
        return try await createRecord(t, repo: did, collection: "app.bsky.graph.listitem", record: record).uri
    }

    // MARK: Starter packs

    struct StarterPacksResponse: Decodable, Sendable {
        var cursor: String?
        var starterPacks: [StarterPackView]
    }

    static func starterPack(_ t: XRPCTransport, uri: String) async throws -> StarterPackView {
        struct R: Decodable { var starterPack: StarterPackView }
        let r: R = try await t.get("app.bsky.graph.getStarterPack", params: ["starterPack": uri])
        return r.starterPack
    }

    static func actorStarterPacks(_ t: XRPCTransport, actor: String, cursor: String? = nil) async throws -> StarterPacksResponse {
        try await t.get("app.bsky.graph.getActorStarterPacks",
                        params: ["actor": actor, "limit": "50", "cursor": cursor])
    }

    /// Follows everyone in a starter pack's list, skipping people already followed.
    /// Returns how many new follows were written.
    static func followAll(_ t: XRPCTransport, did: String, items: [ListItemView]) async -> Int {
        var count = 0
        for item in items where item.subject.viewer?.following == nil && item.subject.did != did {
            if (try? await follow(t, did: did, subject: item.subject.did)) != nil { count += 1 }
        }
        return count
    }
}
