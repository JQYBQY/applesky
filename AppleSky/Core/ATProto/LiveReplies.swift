import Foundation
import Observation

/// Bridge the gap between a successful repository write and AppView indexing.
/// Keep it local to this login and stop filling the gap once the server sees it.
@MainActor @Observable
final class LiveReplies {
    private struct Receipt {
        let post: PostView
        let expires: ContinuousClock.Instant
    }
    private var recent: [Receipt] = []
    private(set) var published: PostView?

    func clear() {
        recent.removeAll()
        published = nil
    }

    func confirm(_ ref: StrongRef, record: [String: JSONValue], author: Account) {
        guard record["reply"] != nil, ATUri(ref.uri)?.did == author.did,
              let data = try? JSONEncoder().encode(record),
              let parsed = try? JSONDecoder().decode(PostRecord.self, from: data),
              parsed.reply != nil else { return }
        let post = PostView(uri: ref.uri, cid: ref.cid,
                            author: ProfileViewBasic(did: author.did, handle: author.handle, avatar: author.avatar),
                            record: parsed, indexedAt: parsed.createdAt)
        recent.removeAll { $0.expires <= .now || $0.post.uri == ref.uri }
        if recent.count >= 24 { recent.removeFirst() }
        recent.append(Receipt(post: post, expires: .now + .seconds(90)))
        published = post
    }

    func merging(into root: ThreadView, serverSnapshot: Bool = true) -> ThreadView {
        guard !recent.isEmpty else { return root }
        let known = serverSnapshot ? Self.ids(root) : []
        recent.removeAll { $0.expires <= .now || known.contains($0.post.uri) }
        return recent.reduce(root) { Self.inserting($1.post, into: $0) }
    }

    static func ids(_ root: ThreadView) -> Set<String> {
        var result = Set<String>()
        func visit(_ node: ThreadView) {
            guard let post = node.post, result.insert(post.uri).inserted else { return }
            node.replies?.forEach(visit)
        }
        visit(root)
        return result
    }

    /// Rebuild only the changed path. Layout caches and forum snapshots use identity.
    static func inserting(_ reply: PostView, into root: ThreadView, replacingPreview: Bool = false) -> ThreadView {
        guard let parent = reply.record?.reply?.parent.uri else { return root }
        func visit(_ node: ThreadView) -> ThreadView? {
            guard var post = node.post else { return nil }
            var children = node.replies ?? []
            if post.uri == parent {
                if let index = children.firstIndex(where: { $0.post?.uri == reply.uri }) {
                    let child = children[index]
                    guard replacingPreview, child.post?.cid == reply.cid, child.post?.embed == nil else { return nil }
                    let updated = ThreadView()
                    updated.post = reply
                    updated.type = child.type
                    updated.replies = child.replies
                    updated.parent = child.parent
                    children[index] = updated
                } else {
                    guard !replacingPreview else { return nil }
                    let added = ThreadView()
                    added.post = reply
                    added.type = "app.bsky.feed.defs#threadViewPost"
                    children.insert(added, at: 0)
                    post.replyCount = (post.replyCount ?? 0) + 1
                }
            } else {
                // Lazy compactMap.first can evaluate the winning subtree twice
                // at every level. Visit each branch once, copying only the path.
                var found = false
                for index in children.indices {
                    guard let child = visit(children[index]) else { continue }
                    children[index] = child
                    found = true
                    break
                }
                guard found else { return nil }
            }
            let copy = ThreadView()
            copy.type = node.type
            copy.post = post
            copy.parent = node.parent
            copy.replies = children
            return copy
        }
        return visit(root) ?? root
    }
}
