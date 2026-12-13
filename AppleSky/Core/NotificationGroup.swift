import Foundation

extension NotificationView {
    /// Reactions point at another record. Replies, quotes and subscriptions
    /// describe the post itself. Never send a like or follow record to getPosts.
    var postURI: String? {
        for candidate in [uri, reasonSubject].compactMap({ $0 }) {
            if let parsed = ATUri(candidate), parsed.collection == "app.bsky.feed.post",
               !parsed.rkey.isEmpty, parsed.uri == candidate { return candidate }
        }
        return nil
    }

    static func previewURIs(_ items: [Self], excluding known: Set<String> = []) -> [String] {
        var seen = known
        return items.compactMap(\.postURI).filter { seen.insert($0).inserted }
    }
}

/// Notifications arrive newest first. Keep first-occurrence order across pages
/// and distinct post actions even when other authors appear between them.
struct NotificationGroup: Identifiable {
    struct Key: Hashable {
        let did: String
        let reason: String
    }
    let id: Key
    let first: NotificationView
    private(set) var items: [NotificationView]

    static func group(_ notifications: [NotificationView]) -> [Self] {
        var result: [Self] = []
        var positions: [Key: Int] = [:]
        var seen: Set<String> = []
        for n in notifications where seen.insert(n.id).inserted {
            let key = Key(did: n.author.did, reason: n.reason)
            if let i = positions[key] {
                result[i].items.append(n)
            } else {
                positions[key] = result.count
                result.append(Self(id: key, first: n, items: [n]))
            }
        }
        return result
    }

    var summary: String {
        let count = items.count
        switch id.reason {
        case "subscribed-post": return count == 1 ? "posted" : "posted \(count) times"
        case "like": return count == 1 ? "liked your post" : "liked \(count) posts"
        case "repost": return count == 1 ? "reposted your post" : "reposted \(count) posts"
        case "like-via-repost": return count == 1 ? "liked your repost" : "liked \(count) reposts"
        case "repost-via-repost": return count == 1 ? "shared your repost" : "shared \(count) reposts"
        case "follow": return "followed you"
        case "mention": return count == 1 ? "mentioned you" : "mentioned you \(count) times"
        case "reply": return count == 1 ? "replied to your post" : "replied \(count) times"
        case "quote": return count == 1 ? "quoted your post" : "quoted \(count) posts"
        case "starterpack-joined": return "joined via your starter pack"
        case "verified": return "verified you"
        case "unverified": return "removed your verification"
        default: return id.reason.replacingOccurrences(of: "-", with: " ")
        }
    }
}
