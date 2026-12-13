import Foundation
import Observation

/// Optimistic like/repost/follow state layered over immutable feed models —
/// the native equivalent of artsky's LikeOverrides/FollowOverrides contexts.
///
/// Overrides are also written to disk per account, so a relaunch (or an account switch and
/// switch back) doesn't drop what you tapped. They're a *bridge*, not a second source of
/// truth: `reconcile(with:)` drops each override as soon as a fresh fetch of that post
/// shows the server caught up (or, after a grace period, disagrees — a failed write must
/// never masquerade as your intent forever), and entries expire on their own after a week.
@MainActor
@Observable
final class InteractionStore {
    static let shared = InteractionStore()

    struct PostOverride: Sendable {
        var likeUri: String??       // .some(nil) = explicitly unliked
        var likeDelta = 0
        var repostUri: String??
        var repostDelta = 0
        var hidden = false          // blocked author / deleted post — drop from lists immediately
        var updatedAt = Date()

        var isEmpty: Bool {
            likeUri == nil && likeDelta == 0 && repostUri == nil && repostDelta == 0 && !hidden
        }
    }

    /// Set access is for tests; production code only writes through the actions below.
    var posts: [String: PostOverride] = [:]
    /// did → follow record uri ("" = explicitly unfollowed)
    var follows: [String: String] = [:]

    private(set) var matches = PostMatchIndex()
    /// Which account's overrides are in memory; nil = guest.
    private var activeAccount: String?
    @ObservationIgnored private var saveTask: Task<Void, Never>?

    /// How long an override survives without being confirmed by a fetch.
    private static let expiry: TimeInterval = 7 * 24 * 3600
    /// A fresh fetch that *contradicts* a recent override is treated as racing it; after
    /// this long, the server is believed instead.
    private static let reconcileGrace: TimeInterval = 120

    func override(for uri: String) -> PostOverride? { posts[uri] }

    func likeUri(for post: PostView) -> String? {
        if let o = posts[post.uri]?.likeUri { return o }
        return post.viewer?.like
    }

    func likeCount(for post: PostView) -> Int {
        max(0, (post.likeCount ?? 0) + (posts[post.uri]?.likeDelta ?? 0))
    }

    func repostUri(for post: PostView) -> String? {
        if let o = posts[post.uri]?.repostUri { return o }
        return post.viewer?.repost
    }

    func repostCount(for post: PostView) -> Int {
        max(0, (post.repostCount ?? 0) + (posts[post.uri]?.repostDelta ?? 0))
    }

    func isHidden(_ uri: String) -> Bool { posts[uri]?.hidden == true }

    func followUri(for profile: ProfileViewBasic) -> String? {
        if let o = follows[profile.did] { return o.isEmpty ? nil : o }
        return profile.viewer?.following
    }

    // MARK: Account lifecycle

    /// Swap in another account's overrides (nil for guest). Saves the outgoing account's
    /// state first, so nothing tapped right before the switch is lost.
    func activate(did: String?) {
        flushSave()
        guard did != activeAccount else { return }
        activeAccount = did
        matches = PostMatchIndex()
        if let did, let stored = Self.read(did: did) {
            posts = stored.posts
            follows = stored.follows
        } else {
            posts = [:]
            follows = [:]
        }
    }

    /// Clear per-account state on account switch/logout. The on-disk copy stands, so
    /// signing back in restores it; `activate` reloads the next account's copy.
    func reset() {
        flushSave()
        activeAccount = nil
        matches = PostMatchIndex()
        posts = [:]
        follows = [:]
    }

    // MARK: Actions

    func toggleLike(post: PostView, session: SessionStore) async {
        guard let did = session.activeDid else { return }
        let before = posts[post.uri]
        var o = before ?? PostOverride()
        if let current = likeUri(for: post) {
            o.likeUri = .some(nil)
            o.likeDelta -= 1
            o.updatedAt = Date()
            posts[post.uri] = o
            do {
                try await session.withAuthRetry { t in try await BskyAPI.deleteRecord(t, atUri: current) }
            } catch {
                // The unlike didn't land — leave the server's truth standing rather than
                // showing an unlike that will silently revert on the next launch.
                restore(post.uri, to: before)
                return
            }
        } else {
            o.likeDelta += 1
            o.updatedAt = Date()
            posts[post.uri] = o
            do {
                let uri = try await session.withAuthRetry { t in
                    try await BskyAPI.like(t, did: did, uri: post.uri, cid: post.cid)
                }
                posts[post.uri]?.likeUri = .some(uri)
            } catch {
                restore(post.uri, to: before)
                return
            }
        }
        scheduleSave()
    }

    func toggleRepost(post: PostView, session: SessionStore) async {
        guard let did = session.activeDid else { return }
        let before = posts[post.uri]
        var o = before ?? PostOverride()
        if let current = repostUri(for: post) {
            o.repostUri = .some(nil)
            o.repostDelta -= 1
            o.updatedAt = Date()
            posts[post.uri] = o
            do {
                try await session.withAuthRetry { t in try await BskyAPI.deleteRecord(t, atUri: current) }
            } catch {
                restore(post.uri, to: before)
                return
            }
        } else {
            o.repostDelta += 1
            o.updatedAt = Date()
            posts[post.uri] = o
            do {
                let uri = try await session.withAuthRetry { t in
                    try await BskyAPI.repost(t, did: did, uri: post.uri, cid: post.cid)
                }
                posts[post.uri]?.repostUri = .some(uri)
            } catch {
                restore(post.uri, to: before)
                return
            }
        }
        scheduleSave()
    }

    func toggleFollow(profile: ProfileViewBasic, session: SessionStore) async {
        guard let did = session.activeDid else { return }
        let before = follows[profile.did]
        if let current = followUri(for: profile) {
            follows[profile.did] = ""
            do {
                try await session.withAuthRetry { t in try await BskyAPI.deleteRecord(t, atUri: current) }
            } catch {
                if before == nil { follows.removeValue(forKey: profile.did) } else { follows[profile.did] = before }
                return
            }
        } else {
            follows[profile.did] = "pending"
            do {
                let uri = try await session.withAuthRetry { t in
                    try await BskyAPI.follow(t, did: did, subject: profile.did)
                }
                follows[profile.did] = uri
            } catch {
                if before == nil { follows.removeValue(forKey: profile.did) } else { follows[profile.did] = before }
                return
            }
        }
        scheduleSave()
    }

    func hide(_ uri: String) {
        matches.remove(uri)
        posts[uri, default: PostOverride()].hidden = true
        posts[uri]?.updatedAt = Date()
        scheduleSave()
    }

    /// Put back what was there before an optimistic change whose write failed.
    private func restore(_ uri: String, to before: PostOverride?) {
        if let before { posts[uri] = before } else { posts.removeValue(forKey: uri) }
        scheduleSave()
    }

    // MARK: Reconciliation

    /// A refreshed comment already includes server counts. Retire confirmed
    /// optimistic changes at every depth without indexing the whole thread.
    func reconcileReplies(in thread: ThreadView) {
        guard !posts.isEmpty else { return }
        var stack = thread.replies ?? []
        var changed: [PostView] = []
        while let node = stack.popLast() {
            guard let post = node.post else { continue }
            if let value = posts[post.uri], !value.hidden { changed.append(post) }
            if let children = node.replies { stack.append(contentsOf: children) }
        }
        reconcile(with: changed)
    }

    /// Drop overrides the server has already answered. Called with freshly fetched posts:
    /// when the post's viewer state matches what we were overriding towards, the write
    /// landed and the override has nothing left to do; when it *contradicts* an old
    /// override (write never landed, app died mid-call), the server wins.
    func reconcile(with posts: [PostView]) {
        var changed = false
        for post in posts {
            matches.remember(post)
            guard var o = self.posts[post.uri], !o.hidden else { continue }
            let age = Date().timeIntervalSince(o.updatedAt)
            // `case .some(let mine)` unwraps only the outer layer: mine stays String?, so an
            // explicit unlike (.some(nil)) reconciles against the server like everything else.
            if case .some(let mine) = o.likeUri {
                let server = post.viewer?.like
                if mine == server || age > Self.reconcileGrace {
                    o.likeUri = nil
                    o.likeDelta = 0
                    changed = true
                }
            }
            if case .some(let mine) = o.repostUri {
                let server = post.viewer?.repost
                if mine == server || age > Self.reconcileGrace {
                    o.repostUri = nil
                    o.repostDelta = 0
                    changed = true
                }
            }
            if o.isEmpty {
                self.posts.removeValue(forKey: post.uri)
            } else {
                self.posts[post.uri] = o
            }
        }
        if changed { scheduleSave() }
    }

    // MARK: Persistence

    private struct Persisted: Codable {
        struct Post: Codable {
            var likeUri: String?      // null with likeSet = explicitly unliked
            var likeSet: Bool
            var likeDelta: Int
            var repostUri: String?
            var repostSet: Bool
            var repostDelta: Int
            var hidden: Bool
            var updatedAt: Date
        }
        struct Follow: Codable {
            var uri: String           // "" = unfollowed, "pending" is never written
            var updatedAt: Date
        }
        var posts: [String: Post]
        var follows: [String: Follow]
    }

    private static func fileURL(did: String) -> URL? {
        guard let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appending(path: "Interactions", directoryHint: .isDirectory) else { return nil }
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        return base.appending(path: did.replacingOccurrences(of: ":", with: "_") + ".json")
    }

    private static func read(did: String) -> (posts: [String: PostOverride], follows: [String: String])? {
        guard let url = fileURL(did: did), let data = try? Data(contentsOf: url),
              let stored = try? JSONDecoder().decode(Persisted.self, from: data) else { return nil }
        let cutoff = Date().addingTimeInterval(-expiry)
        var posts: [String: PostOverride] = [:]
        for (uri, p) in stored.posts where p.updatedAt > cutoff {
            posts[uri] = PostOverride(likeUri: p.likeSet ? .some(p.likeUri) : nil,
                                      likeDelta: p.likeDelta,
                                      repostUri: p.repostSet ? .some(p.repostUri) : nil,
                                      repostDelta: p.repostDelta,
                                      hidden: p.hidden,
                                      updatedAt: p.updatedAt)
        }
        // "pending" is a write with an unknown outcome; the server's answer on the next
        // fetch is the only honest state to show.
        let follows = stored.follows.filter { $0.value.updatedAt > cutoff && !$0.value.uri.isEmpty && $0.value.uri != "pending" }
            .mapValues(\.uri)
        return (posts, follows)
    }

    private func snapshot() -> Persisted {
        let cutoff = Date().addingTimeInterval(-Self.expiry)
        let postItems = posts.filter { $0.value.updatedAt > cutoff }
            .sorted { $0.value.updatedAt > $1.value.updatedAt }
            .prefix(400)
        let followItems = follows.filter { $0.value != "pending" && !$0.value.isEmpty }
            .map { (key: $0.key, uri: $0.value) }
        return Persisted(
            posts: Dictionary(uniqueKeysWithValues: postItems.map { uri, o in
                (uri, Persisted.Post(likeUri: o.likeUri ?? nil,
                                     likeSet: o.likeUri != nil,
                                     likeDelta: o.likeDelta,
                                     repostUri: o.repostUri ?? nil,
                                     repostSet: o.repostUri != nil,
                                     repostDelta: o.repostDelta,
                                     hidden: o.hidden,
                                     updatedAt: o.updatedAt))
            }),
            follows: Dictionary(uniqueKeysWithValues: followItems.map {
                ($0.key, Persisted.Follow(uri: $0.uri, updatedAt: Date()))
            }))
    }

    /// Coalesce bursts of taps into one write.
    private func scheduleSave() {
        guard activeAccount != nil else { return }
        saveTask?.cancel()
        let snap = snapshot()
        saveTask = Task.detached(priority: .utility) { [url = activeAccount.flatMap(Self.fileURL(did:))] in
            try? await Task.sleep(for: .milliseconds(400))
            guard !Task.isCancelled, let url else { return }
            if let data = try? JSONEncoder().encode(snap) {
                try? data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            }
        }
    }

    /// Write out anything still pending — called on account switch, when the snapshot in
    /// flight would otherwise describe an account that's no longer on screen.
    func flushSave() {
        saveTask?.cancel()
        saveTask = nil
        guard let did = activeAccount, let url = Self.fileURL(did: did),
              let data = try? JSONEncoder().encode(snapshot()) else { return }
        try? data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }

    /// Settings' "clear all data": the per-account override files go with everything else.
    static func deleteAllData() {
        guard let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appending(path: "Interactions") else { return }
        let files = (try? FileManager.default.contentsOfDirectory(at: base, includingPropertiesForKeys: nil)) ?? []
        for f in files where f.pathExtension == "json" { try? FileManager.default.removeItem(at: f) }
    }
}
