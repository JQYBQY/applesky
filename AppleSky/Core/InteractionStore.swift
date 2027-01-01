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

    private var edits = PostLookup<String, (previous: String, latest: PostView)>()
    var pendingEdits: Set<String> = []

    func currentVersion(of post: PostView) -> PostView {
        guard let edit = edits[post.uri], edit.previous == post.cid else { return post }
        return edit.latest
    }

    /// Resolve once at the row boundary, before the header, gallery, text,
    /// actions and accessibility summary all read the same post.
    func currentRow(_ row: FeedViewPost) -> FeedViewPost {
        guard let edit = edits[row.post.uri], edit.previous == row.post.cid else { return row }
        var updated = row
        updated.post = edit.latest
        return updated
    }

    func confirmEdit(_ post: PostView, replacing previous: String) {
        pendingEdits.remove(post.uri)
        if edits.storage.count >= 64, let oldest = edits.storage.min(by: {
            ($0.value.latest.editedAt ?? "") < ($1.value.latest.editedAt ?? "")
        }) { edits[oldest.key] = nil }
        edits[post.uri] = (previous, post)
        PostSeed.shared.store(post, warmMedia: false)
    }


    struct PostOverride: Sendable, Equatable {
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

    // A reaction should only invalidate views reading that post. Replacing the
    // lookup itself on account changes also invalidates observers of the old keys.
    private var overrides = PostLookup<String, PostOverride>()

    // Only completed writes belong in the per-account snapshot. Keep the
    // optimistic layer separate so failure can't roll back an unrelated tap.
    enum Reaction { case like, repost }
    private final class PendingReaction {
        let adding: Bool
        init(adding: Bool) { self.adding = adding }
    }
    private var pendingLikes = PostLookup<String, PendingReaction>()
    private var pendingReposts = PostLookup<String, PendingReaction>()
    @ObservationIgnored private var pendingFollows = Set<String>()

    /// A thread can confirm a write while Home still owns a pre-write PostView.
    /// Remember only reactions we changed, in memory for this account. A double
    /// optional distinguishes "confirmed absent" from "use the card's value".
    private struct Confirmed: Equatable {
        var like: String??
        var repost: String??
        var writtenAt: Date
    }
    private var confirmed = PostLookup<String, Confirmed>()
    @ObservationIgnored private var confirmedOrder: [String] = []

    private func remember(_ value: Confirmed, for key: String) {
        if confirmed.storage[key] == nil {
            confirmedOrder.append(key)
            if confirmedOrder.count > 1200 { confirmed[confirmedOrder.removeFirst()] = nil }
        }
        confirmed[key] = value
    }
    private(set) var hiddenURIs = Set<String>()
    private var followOverrides = PostLookup<String, String>()

    // Whole-account snapshots for persistence, resets and test fixtures.
    var posts: [String: PostOverride] {
        get { overrides.storage }
        set {
            overrides = PostLookup(newValue)
            bookmarks = PostLookup()
            savingBookmarks = []
            pendingLikes = PostLookup()
            pendingReposts = PostLookup()
            confirmed = PostLookup()
            confirmedOrder.removeAll()
            hiddenURIs = Set(newValue.compactMap { $0.value.hidden ? $0.key : nil })
        }
    }
    var follows: [String: String] {
        get { followOverrides.storage }
        set {
            pendingFollows.removeAll()
            followOverrides = PostLookup(newValue)
        }
    }

    private subscript(uri: String) -> PostOverride? {
        get { overrides[uri] }
        set {
            let old = overrides[uri]
            guard old != newValue else { return }
            if (old?.hidden == true) != (newValue?.hidden == true) {
                if newValue?.hidden == true { hiddenURIs.insert(uri) }
                else { hiddenURIs.remove(uri) }
            }
            overrides[uri] = newValue
        }
    }

    private(set) var matches = PostMatchIndex()
    /// Which account's overrides are in memory; nil = guest.
    private var activeAccount: String?
    @ObservationIgnored private var saveTask: Task<Void, Never>?

    /// How long an override survives without being confirmed by a fetch.
    private nonisolated static let expiry: TimeInterval = 7 * 24 * 3600
    /// A fresh fetch that *contradicts* a recent override is treated as racing it; after
    /// this long, the server is believed instead.
    private static let reconcileGrace: TimeInterval = 120

    func override(for uri: String) -> PostOverride? { self[uri] }

    struct ActionState {
        let liked: Bool
        let likes: Int
        let reposted: Bool
        let reposts: Int
    }

    /// One set of per-post observation reads for both icons, counts and VoiceOver.
    /// Keep the single-reaction accessors for views that only need one value.
    func actionState(for post: PostView) -> ActionState {
        let key = post.uri
        let change = overrides[key]
        let settled = confirmed[key]
        let like = change?.likeUri ?? settled?.like
        let repost = change?.repostUri ?? settled?.repost
        let liking = pendingLikes[key]?.adding
        let reposting = pendingReposts[key]?.adding
        let viewer = post.viewer
        return ActionState(
            liked: liking ?? ((like ?? viewer?.like) != nil),
            likes: Self.count(post.likeCount, viewer: viewer?.like, pending: liking, value: like),
            reposted: reposting == nil && (repost ?? viewer?.repost) != nil,
            reposts: Self.count(post.repostCount, viewer: viewer?.repost, pending: reposting, value: repost))
    }

    func likeUri(for post: PostView) -> String? {
        if pendingLikes[post.uri] != nil { return nil }
        if let uri = self[post.uri]?.likeUri ?? confirmed[post.uri]?.like { return uri }
        return post.viewer?.like
    }

    struct LikeState {
        let liked: Bool
        let likes: Int
    }

    // Grid cards only show likes. A pending repost should not redraw their media.
    func likeState(for post: PostView) -> LikeState {
        let viewer = post.viewer?.like
        let liked = localLike(for: post.uri) ?? (viewer != nil)
        let delta = (liked ? 1 : 0) - (viewer == nil ? 0 : 1)
        return LikeState(liked: liked, likes: max(0, (post.likeCount ?? 0) + delta))
    }

    /// The display intent is available before the server assigns a record URI.
    /// nil means the original card still supplies the viewer's state.
    func localLike(for uri: String) -> Bool? {
        if let pending = pendingLikes[uri] { return pending.adding }
        return (overrides[uri]?.likeUri ?? confirmed[uri]?.like).map { $0 != nil }
    }

    func likeCount(for post: PostView) -> Int { likeState(for: post).likes }

    func repostUri(for post: PostView) -> String? {
        if pendingReposts[post.uri] != nil { return nil }
        if let uri = self[post.uri]?.repostUri ?? confirmed[post.uri]?.repost { return uri }
        return post.viewer?.repost
    }

    func repostCount(for post: PostView) -> Int {
        let change = self[post.uri]
        let pending = pendingReposts[post.uri]?.adding
        return Self.count(post.repostCount, viewer: post.viewer?.repost, pending: pending,
                          value: change?.repostUri ?? confirmed[post.uri]?.repost)
    }

    // Each snapshot already includes its own viewer's reaction. Adjust only
    // the difference, including a create that's still waiting for a record URI.
    private static func count(_ base: Int?, viewer: String?, pending: Bool?, value: String??) -> Int {
        let original = viewer == nil ? 0 : 1
        let desired = pending.map { $0 ? 1 : 0 } ?? value.map { $0 == nil ? 0 : 1 } ?? original
        return max(0, (base ?? 0) + desired - original)
    }

    func isHidden(_ uri: String) -> Bool { hiddenURIs.contains(uri) }

    func followUri(for profile: ProfileViewBasic) -> String? {
        if let o = followOverrides[profile.did] { return o.isEmpty ? nil : o }
        return profile.viewer?.following
    }

    func canQuickFollow(_ author: ProfileViewBasic, viewer: String?) -> Bool {
        guard let viewer, !author.did.isEmpty, author.did != viewer,
              author.viewer?.blockedBy != true, author.viewer?.blocking == nil else { return false }
        return followUri(for: author) == nil
    }

    // MARK: Account lifecycle

    /// Swap in another account's overrides (nil for guest). Saves the outgoing account's
    /// state first, so nothing tapped right before the switch is lost.
    func activate(did: String?) {
        flushSave()
        guard did != activeAccount else { return }
        activeAccount = did
        edits = PostLookup()
        pendingEdits.removeAll()
        MediaOriginLookup.shared.clear()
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
        edits = PostLookup()
        pendingEdits.removeAll()
        MediaOriginLookup.shared.clear()
        matches = PostMatchIndex()
        posts = [:]
        follows = [:]
    }

    // MARK: Actions

    /// Called only after the Forum transaction has committed on the PDS.
    func confirmForumLike(post: PostView, uri: String?) {
        pendingLikes[post.uri] = nil
        var value = self[post.uri] ?? PostOverride()
        value.likeUri = .some(uri)
        value.likeDelta = (uri == nil ? 0 : 1) - (post.viewer?.like == nil ? 0 : 1)
        value.updatedAt = .now
        self[post.uri] = value
        scheduleSave()
    }

    func toggleLike(post: PostView, session: SessionStore, addOnly: Bool = false) async {
        guard let did = session.activeDid else { return }
        await changeReaction(.like, post: post, addOnly: addOnly) { current in
            try await session.withAuthRetry { t in
                if let current {
                    try await BskyAPI.deleteRecord(t, atUri: current)
                    return nil
                }
                return try await BskyAPI.like(t, did: did, uri: post.uri, cid: post.cid)
            }
        }
    }

    func toggleRepost(post: PostView, session: SessionStore) async {
        guard let did = session.activeDid else { return }
        await changeReaction(.repost, post: post) { current in
            try await session.withAuthRetry { t in
                if let current {
                    try await BskyAPI.deleteRecord(t, atUri: current)
                    return nil
                }
                return try await BskyAPI.repost(t, did: did, uri: post.uri, cid: post.cid)
            }
        }
    }

    func changeReaction(_ reaction: Reaction, post: PostView, addOnly: Bool = false,
                        write: (String?) async throws -> String?) async {
        let key = post.uri
        let pending = reaction == .like ? pendingLikes : pendingReposts
        guard pending[key] == nil else { return }
        let current = reaction == .like ? likeUri(for: post) : repostUri(for: post)
        guard !addOnly || current == nil else { return }
        let request = PendingReaction(adding: current == nil)
        pending[key] = request
        defer { if pending[key] === request { pending[key] = nil } }
        do {
            let uri = try await write(current)
            // Account switches replace both lookups. A Forum vote can also
            // supersede a like while its network request is in flight.
            guard pending === (reaction == .like ? pendingLikes : pendingReposts),
                  pending[key] === request else { return }
            var value = self[key] ?? PostOverride()
            switch reaction {
            case .like:
                value.likeUri = .some(uri)
                value.likeDelta = current == nil ? 1 : -1
            case .repost:
                value.repostUri = .some(uri)
                value.repostDelta = current == nil ? 1 : -1
            }
            value.updatedAt = .now
            self[key] = value
            scheduleSave()
        } catch {
            // Removing this request in defer restores the last known value.
        }
    }

    /// A delayed tap on Follow must never undo an existing relationship.
    func follow(profile: ProfileViewBasic, viewer: String, session: SessionStore) async {
        guard session.activeDid == viewer, canQuickFollow(profile, viewer: viewer) else { return }
        await writeFollow(for: profile.did, optimistic: "pending") {
            try await session.withAuthRetry { t in
                try await BskyAPI.follow(t, did: viewer, subject: profile.did)
            }
        }
    }

    struct UnfollowRequest: Identifiable {
        let profile: ProfileViewBasic
        let id: String  // The exact follow record shown for confirmation.
    }

    func unfollowRequest(for profile: ProfileViewBasic, viewer: String?) -> UnfollowRequest? {
        guard let viewer, viewer != profile.did, !pendingFollows.contains(profile.did),
              let uri = followUri(for: profile), let record = ATUri(uri),
              record.did == viewer, record.collection == "app.bsky.graph.follow",
              !record.rkey.isEmpty, record.uri == uri else { return nil }
        return UnfollowRequest(profile: profile, id: uri)
    }

    func confirmUnfollow(_ request: UnfollowRequest, session: SessionStore) async {
        let generation = session.generation
        guard unfollowRequest(for: request.profile, viewer: session.activeDid)?.id == request.id else { return }
        await confirmUnfollow(request, viewer: session.activeDid) { uri in
            try await session.withAuthRetry { t in try await BskyAPI.deleteRecord(t, atUri: uri) }
        }
        guard session.generation == generation, followUri(for: request.profile) == nil else { return }
        UndoCenter.shared.offer("Unfollowed @\(request.profile.handle)") {
            guard session.generation == generation, let viewer = session.activeDid else { return }
            Task { await self.follow(profile: request.profile, viewer: viewer, session: session) }
        }
    }

    func confirmUnfollow(_ request: UnfollowRequest, viewer: String?,
                         delete: (String) async throws -> Void) async {
        // Neither an account switch nor a new follow may inherit the old consent.
        guard unfollowRequest(for: request.profile, viewer: viewer)?.id == request.id else { return }
        await writeFollow(for: request.profile.did, optimistic: "") {
            try await delete(request.id)
            return ""
        }
    }

    private func writeFollow(for subject: String, optimistic: String,
                             write: () async throws -> String) async {
        let owner = followOverrides
        guard pendingFollows.insert(subject).inserted else { return }
        defer { if owner === followOverrides { pendingFollows.remove(subject) } }
        let before = owner[subject]
        owner[subject] = optimistic
        do {
            owner[subject] = try await write()
            if owner === followOverrides { scheduleSave() }
        } catch {
            owner[subject] = before
        }
    }

    private var bookmarks = PostLookup<String, Bool>()
    @ObservationIgnored private var savingBookmarks = Set<String>()

    func bookmarked(_ post: PostView) -> Bool {
        bookmarks[post.uri] ?? (post.viewer?.bookmarked == true)
    }

    func bookmarkCount(_ post: PostView) -> Int? {
        let delta = (bookmarked(post) ? 1 : 0) - (post.viewer?.bookmarked == true ? 1 : 0)
        let count = (post.bookmarkCount ?? 0) + delta
        return count > 0 ? count : nil
    }

    func toggleBookmark(_ post: PostView, session: SessionStore, offerUndo: Bool = true) async {
        let owner = bookmarks
        let generation = session.generation
        let key = post.uri
        guard session.activeDid != nil, savingBookmarks.insert(key).inserted else { return }
        defer { if owner === bookmarks { savingBookmarks.remove(key) } }
        let prior = owner[key]
        let next = !bookmarked(post)
        owner[key] = next
        do {
            try await session.withAuthRetry { t in
                if next { try await BskyAPI.createBookmark(t, uri: key, cid: post.cid) }
                else { try await BskyAPI.deleteBookmark(t, uri: key) }
            }
            guard owner === bookmarks, session.generation == generation, offerUndo else { return }
            UndoCenter.shared.offer(next ? "Saved privately" : "Bookmark removed") {
                guard self.bookmarks === owner, session.generation == generation, owner[key] == next else { return }
                Task { await self.toggleBookmark(post, session: session, offerUndo: false) }
            }
        } catch {
            owner[key] = prior
            if owner === bookmarks { Notebook.shared.message = "Couldn’t update your bookmark. Try again." }
        }
    }

    func hideWithUndo(_ post: PostView) {
        guard !isHidden(post.uri) else { return }
        let owner = overrides
        hide(post.uri)
        UndoCenter.shared.offer("Post hidden") {
            guard owner === self.overrides, var value = self[post.uri], value.hidden else { return }
            value.hidden = false
            self[post.uri] = value.isEmpty ? nil : value
            self.matches.remember(post)
            self.scheduleSave()
        }
    }

    func hide(_ uri: String) {
        matches.remove(uri)
        var value = self[uri] ?? PostOverride()
        value.hidden = true
        value.updatedAt = Date()
        self[uri] = value
        scheduleSave()
    }

    // MARK: Reconciliation

    /// A refreshed comment already includes server counts. Retire confirmed
    /// optimistic changes at every depth without indexing the whole thread.
    func reconcileReplies(in thread: ThreadView) {
        guard !posts.isEmpty || !confirmed.storage.isEmpty else { return }
        var stack = thread.replies ?? []
        var changed: [PostView] = []
        while let node = stack.popLast() {
            guard let post = node.post else { continue }
            if self[post.uri] != nil || confirmed.storage[post.uri] != nil { changed.append(post) }
            if let children = node.replies { stack.append(contentsOf: children) }
        }
        reconcile(with: changed)
    }

    /// Retire persisted overrides once confirmed, but keep already-loaded cards
    /// in sync. As before, a racing fetch cannot undo a recent write.
    func reconcile(with posts: some Sequence<PostView>) {
        var changed = false
        let cutoff = Date().addingTimeInterval(-Self.reconcileGrace)
        for post in posts {
            matches.remember(post)
            let key = post.uri
            let previous = confirmed.storage[key]
            let pending = overrides.storage[key]
            guard pending?.hidden != true, pending != nil || previous != nil else { continue }
            var resolved = previous ?? Confirmed(writtenAt: .distantPast)
            if resolved.writtenAt < cutoff {
                if resolved.like != nil { resolved.like = .some(post.viewer?.like) }
                if resolved.repost != nil { resolved.repost = .some(post.viewer?.repost) }
            }
            if var o = pending {
                if let mine = o.likeUri, mine == post.viewer?.like || o.updatedAt < cutoff {
                    resolved.like = .some(post.viewer?.like)
                    resolved.writtenAt = o.updatedAt
                    o.likeUri = nil
                    o.likeDelta = 0
                }
                if let mine = o.repostUri, mine == post.viewer?.repost || o.updatedAt < cutoff {
                    resolved.repost = .some(post.viewer?.repost)
                    resolved.writtenAt = o.updatedAt
                    o.repostUri = nil
                    o.repostDelta = 0
                }
                if o != pending {
                    self[key] = o.isEmpty ? nil : o
                    changed = true
                }
            }
            if resolved != previous, resolved.like != nil || resolved.repost != nil {
                remember(resolved, for: key)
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

    private nonisolated static func fileURL(did: String) -> URL? {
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

    private nonisolated static func snapshot(posts: [String: PostOverride], follows: [String: String]) -> Persisted {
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
        guard let did = activeAccount else { return }
        saveTask?.cancel()
        // Debounce before sorting or encoding. Take a copy-on-write snapshot
        // only when the burst ends and do the expensive work off the UI thread.
        saveTask = Task.detached(priority: .utility) { [weak self] in
            do { try await Task.sleep(for: .milliseconds(400)) } catch { return }
            let values: ([String: PostOverride], [String: String])? = await MainActor.run { [weak self] in
                guard let self, !Task.isCancelled, self.activeAccount == did else { return nil }
                return (self.posts, self.follows)
            }
            guard let (posts, follows) = values, !Task.isCancelled, let url = Self.fileURL(did: did) else { return }
            let snap = Self.snapshot(posts: posts, follows: follows)
            if let data = try? JSONEncoder().encode(snap), !Task.isCancelled {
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
              let data = try? JSONEncoder().encode(Self.snapshot(posts: posts, follows: follows)) else { return }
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
