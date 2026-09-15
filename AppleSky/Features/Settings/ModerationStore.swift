import Foundation

/// Subscribed labelers + per-label visibility, stored in Bluesky preferences so the settings
/// follow the account into every other client.
@MainActor
@Observable
final class ModerationStore {
    private(set) var services: [LabelerService] = []
    private(set) var loading = false
    var error: String?

    /// Key is `"<labelerDid>|<label>"`, or just `"<label>"` for the global (Bluesky) setting.
    private(set) var visibility: [String: LabelVisibility] = [:]
    private(set) var subscribed: [String] = Moderation.subscribedDids

    /// Preference entries we don't understand are carried through untouched on save.
    private var otherPrefs: [JSONValue] = []

    func key(labeler did: String?, label: String) -> String {
        guard let did, did != Moderation.bskyLabelerDid else { return label }
        return "\(did)|\(label)"
    }

    func setting(labeler did: String?, label: String, default def: LabelVisibility = .warn) -> LabelVisibility {
        visibility[key(labeler: did, label: label)] ?? def
    }

    func load(_ session: SessionStore) async {
        guard session.isLoggedIn else { services = []; return }
        loading = true
        defer { loading = false }
        guard let prefs = try? await session.withAuthRetry({ t in try await BskyAPI.preferences(t) }) else { return }

        var dids: [String] = []
        var vis: [String: LabelVisibility] = [:]
        otherPrefs = []
        for p in prefs {
            switch p["$type"]?.stringValue {
            case "app.bsky.actor.defs#labelersPref":
                dids = p["labelers"]?.arrayValue?.compactMap { $0["did"]?.stringValue } ?? []
            case "app.bsky.actor.defs#contentLabelPref":
                guard let label = p["label"]?.stringValue,
                      let v = LabelVisibility(rawValue: p["visibility"]?.stringValue ?? "") else { continue }
                vis[key(labeler: p["labelerDid"]?.stringValue, label: label)] = v
            default:
                otherPrefs.append(p)
            }
        }
        visibility = vis
        subscribed = ([Moderation.bskyLabelerDid] + dids.filter { $0 != Moderation.bskyLabelerDid })
        Moderation.subscribedDids = subscribed
        await loadServices(session)
    }

    private func loadServices(_ session: SessionStore) async {
        services = (try? await session.withAuthRetry { [subscribed] t in
            try await BskyAPI.labelerServices(t, dids: subscribed)
        }) ?? []
    }

    func isSubscribed(_ did: String) -> Bool { subscribed.contains(did) }

    func subscribe(_ did: String, _ session: SessionStore) async {
        guard !subscribed.contains(did) else { return }
        subscribed.append(did)
        await persist(session)
        await loadServices(session)
    }

    func unsubscribe(_ did: String, _ session: SessionStore) async {
        guard did != Moderation.bskyLabelerDid else { return }
        subscribed.removeAll { $0 == did }
        visibility = visibility.filter { !$0.key.hasPrefix("\(did)|") }
        await persist(session)
        await loadServices(session)
    }

    func setVisibility(_ v: LabelVisibility, labeler did: String?, label: String, _ session: SessionStore) async {
        visibility[key(labeler: did, label: label)] = v
        await persist(session)
    }

    /// Looks up a labeler by handle or DID so it can be added from Settings.
    func lookup(_ handleOrDid: String, _ session: SessionStore) async -> LabelerService? {
        let input = handleOrDid.trimmingCharacters(in: .whitespaces)
            .replacingOccurrences(of: "@", with: "")
        guard !input.isEmpty else { return nil }
        let did: String?
        if input.hasPrefix("did:") {
            did = input
        } else {
            did = try? await session.withAuthRetry { t in
                try await BskyAPI.resolveHandleAnywhere(t, handle: input)
            }
        }
        guard let did else { return nil }
        return try? await session.withAuthRetry { t in
            try await BskyAPI.labelerServices(t, dids: [did]).first
        }
    }

    private func persist(_ session: SessionStore) async {
        Moderation.subscribedDids = subscribed
        var prefs = otherPrefs
        prefs.append(.object([
            "$type": .string("app.bsky.actor.defs#labelersPref"),
            "labelers": .array(subscribed.filter { $0 != Moderation.bskyLabelerDid }
                .map { .object(["did": .string($0)]) }),
        ]))
        for (k, v) in visibility {
            let parts = k.split(separator: "|", maxSplits: 1).map(String.init)
            var entry: [String: JSONValue] = [
                "$type": .string("app.bsky.actor.defs#contentLabelPref"),
                "label": .string(parts.count == 2 ? parts[1] : parts[0]),
                "visibility": .string(v.rawValue),
            ]
            if parts.count == 2 { entry["labelerDid"] = .string(parts[0]) }
            prefs.append(.object(entry))
        }
        do {
            try await session.withAuthRetry { [prefs] t in try await BskyAPI.putPreferences(t, preferences: prefs) }
        } catch {
            self.error = friendlyError(error)
        }
    }
}
