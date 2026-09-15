import Foundation

/// `app.bsky.labeler.defs#labelerViewDetailed` — a moderation service you can subscribe to.
struct LabelerService: Codable, Hashable, Identifiable, Sendable {
    var uri: String
    var cid: String?
    var creator: ProfileViewBasic?
    var likeCount: Int?
    var policies: LabelerPolicies?
    var indexedAt: String?
    var id: String { uri }

    /// The labeler's DID is the repo the service record lives in.
    var did: String { ATUri(uri)?.did ?? "" }
    var name: String { creator?.name ?? did }
    var handle: String? { creator?.handle }
    var details: String? { creator?.displayName }
}

struct LabelerPolicies: Codable, Hashable, Sendable {
    var labelValues: [String]?
    var labelValueDefinitions: [LabelValueDefinition]?
}

struct LabelValueDefinition: Codable, Hashable, Identifiable, Sendable {
    var identifier: String
    /// "inform" | "alert" | "none"
    var severity: String?
    /// "content" | "media" | "none"
    var blurs: String?
    var defaultSetting: String?
    var adultOnly: Bool?
    var locales: [LabelLocale]?
    var id: String { identifier }

    struct LabelLocale: Codable, Hashable, Sendable {
        var lang: String
        var name: String
        var description: String
    }

    /// Best-effort English name, falling back to the raw identifier.
    var title: String {
        locales?.first { $0.lang.hasPrefix("en") }?.name ?? locales?.first?.name ?? identifier
    }

    var summary: String? {
        locales?.first { $0.lang.hasPrefix("en") }?.description ?? locales?.first?.description
    }
}

/// How one label should be treated. Mirrors `app.bsky.actor.defs#contentLabelPref`.
enum LabelVisibility: String, CaseIterable, Codable, Sendable {
    case ignore, warn, hide

    var label: String {
        switch self {
        case .ignore: "Off"
        case .warn: "Warn"
        case .hide: "Hide"
        }
    }
}

/// Bluesky's own moderation service, always on — it's what enforces the network's basic rules.
enum Moderation {
    static let bskyLabelerDid = "did:plc:ar7c4by46qjdydhdevvrndac"
    private static let subscribedKey = "subscribedLabelers"

    /// Cached outside the observable store so `SessionStore.transport` can build the
    /// `atproto-accept-labelers` header synchronously, before preferences have loaded.
    static var subscribedDids: [String] {
        get {
            let stored = UserDefaults.standard.stringArray(forKey: subscribedKey) ?? []
            return [bskyLabelerDid] + stored.filter { $0 != bskyLabelerDid }
        }
        set {
            UserDefaults.standard.set(newValue.filter { $0 != bskyLabelerDid }, forKey: subscribedKey)
        }
    }

    /// The AppView only applies labels from services the client says it honours. Bluesky's own
    /// service is sent with `;redact` so takedown labels are enforced rather than merely shown.
    static var acceptLabelersHeader: String {
        subscribedDids.map { $0 == bskyLabelerDid ? "\($0);redact" : $0 }.joined(separator: ", ")
    }
}

extension BskyAPI {
    /// Look up labeler services by DID.
    static func labelerServices(_ t: XRPCTransport, dids: [String]) async throws -> [LabelerService] {
        guard !dids.isEmpty else { return [] }
        struct R: Decodable { var views: [LabelerService] }
        let r: R = try await t.getWithRepeatedParam("app.bsky.labeler.getServices", name: "dids",
                                                    values: dids, params: ["detailed": "true"])
        return r.views
    }
}
