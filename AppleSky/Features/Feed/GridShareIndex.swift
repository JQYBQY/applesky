import Foundation

/// Metadata only. Count unique outgoing direct messages, not inbox position or inbound volume.
struct GridShareIndex: Sendable {
    struct Score: Sendable, Equatable {
        var count = 0
        var latest = Date.distantPast
    }
    let owner: String
    private var ids: [String: Set<String>] = [:]
    private(set) var scores: [String: Score] = [:]
    init(owner: String) { self.owner = owner }

    mutating func add(peer: String, sender: String?, message: String, at date: @autoclosure () -> Date, deleted: Bool = false) {
        guard !owner.isEmpty, sender == owner, !peer.isEmpty, peer != owner, !message.isEmpty,
              !deleted, ids[peer, default: []].insert(message).inserted else { return }
        merge(peer: peer, score: Score(count: 1, latest: date()))
    }

    mutating func merge(peer: String, score: Score) {
        guard score.count > 0, peer != owner, !peer.isEmpty else { return }
        var value = scores[peer] ?? Score()
        value.count += score.count
        value.latest = max(value.latest, score.latest)
        scores[peer] = value
    }

    var ordered: [String] {
        scores.sorted { l, r in
            if l.value.count != r.value.count { return l.value.count > r.value.count }
            if l.value.latest != r.value.latest { return l.value.latest > r.value.latest }
            return l.key < r.key
        }.map(\.key)
    }
}

/// Only decode the fields needed to rank recipients; do not store message text or embeds.
struct GridMessagePage: Decodable, Sendable {
    static let limit = 100 // chat.bsky.convo.getMessages maximum
    struct Stamp: Decodable, Sendable {
        struct Sender: Decodable, Sendable { let did: String }
        let id: String
        let sender: Sender?
        let sentAt: String?
        let type: String?
        enum CodingKeys: String, CodingKey { case id, sender, sentAt, type = "$type" }
    }
    let messages: [Stamp]
    let cursor: String?
}

extension GridShareIndex {
    static func count(owner: String, peer: String,
                      fetch: (String?) async throws -> GridMessagePage) async throws -> Score {
        var index = Self(owner: owner)
        var cursor: String?
        var seen = Set<String>()
        repeat {
            try Task.checkCancellation()
            let page = try await fetch(cursor)
            try Task.checkCancellation()
            for stamp in page.messages where stamp.type == nil || stamp.type == "chat.bsky.convo.defs#messageView" {
                index.add(peer: peer, sender: stamp.sender?.did, message: stamp.id,
                          at: stamp.sentAt.flatMap(parseISODate) ?? .distantPast)
            }
            cursor = page.cursor
            if let cursor, !seen.insert(cursor).inserted { throw URLError(.cannotParseResponse) }
        } while cursor != nil
        return index.scores[peer] ?? Score()
    }
}
