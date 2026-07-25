import Foundation
import Observation

/// Optimistic like/repost/follow/downvote state layered over immutable feed models —
/// the native equivalent of artsky's LikeOverrides/FollowOverrides contexts.
@MainActor
@Observable
final class InteractionStore {
    static let shared = InteractionStore()

    struct PostOverride: Sendable {
        var likeUri: String??       // .some(nil) = explicitly unliked
        var likeDelta = 0
        var repostUri: String??
        var repostDelta = 0
        var downvoteUri: String?
        var hidden = false          // blocked author / deleted post — drop from lists immediately
    }

    private(set) var posts: [String: PostOverride] = [:]
    /// did → follow record uri ("" = explicitly unfollowed)
    private(set) var follows: [String: String] = [:]
    /// My downvotes: subject uri → record uri (loaded lazily once per session).
    private var downvotesLoaded = false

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

    func isDownvoted(_ uri: String) -> Bool { posts[uri]?.downvoteUri != nil }
    func isHidden(_ uri: String) -> Bool { posts[uri]?.hidden == true }

    func followUri(for profile: ProfileViewBasic) -> String? {
        if let o = follows[profile.did] { return o.isEmpty ? nil : o }
        return profile.viewer?.following
    }

    // MARK: Actions

    func toggleLike(post: PostView, session: SessionStore) async {
        guard let did = session.activeDid else { return }
        var o = posts[post.uri] ?? PostOverride()
        if let current = likeUri(for: post) {
            o.likeUri = .some(nil)
            o.likeDelta -= 1
            posts[post.uri] = o
            try? await session.withAuthRetry { t in try await BskyAPI.deleteRecord(t, atUri: current) }
        } else {
            o.likeDelta += 1
            posts[post.uri] = o
            if let uri = try? await session.withAuthRetry({ t in
                try await BskyAPI.like(t, did: did, uri: post.uri, cid: post.cid)
            }) {
                posts[post.uri]?.likeUri = .some(uri)
            } else {
                posts[post.uri]?.likeDelta -= 1
            }
        }
    }

    func toggleRepost(post: PostView, session: SessionStore) async {
        guard let did = session.activeDid else { return }
        var o = posts[post.uri] ?? PostOverride()
        if let current = repostUri(for: post) {
            o.repostUri = .some(nil)
            o.repostDelta -= 1
            posts[post.uri] = o
            try? await session.withAuthRetry { t in try await BskyAPI.deleteRecord(t, atUri: current) }
        } else {
            o.repostDelta += 1
            posts[post.uri] = o
            if let uri = try? await session.withAuthRetry({ t in
                try await BskyAPI.repost(t, did: did, uri: post.uri, cid: post.cid)
            }) {
                posts[post.uri]?.repostUri = .some(uri)
            } else {
                posts[post.uri]?.repostDelta -= 1
            }
        }
    }

    func loadDownvotesIfNeeded(session: SessionStore) async {
        guard !downvotesLoaded, let did = session.activeDid else { return }
        downvotesLoaded = true
        if let mine = try? await session.withAuthRetry({ t in try await DownvoteAPI.listMine(t, did: did) }) {
            for (subject, record) in mine {
                posts[subject, default: PostOverride()].downvoteUri = record
            }
        }
    }

    func toggleDownvote(post: PostView, session: SessionStore) async {
        guard let did = session.activeDid else { return }
        if let record = posts[post.uri]?.downvoteUri {
            posts[post.uri]?.downvoteUri = nil
            try? await session.withAuthRetry { t in try await DownvoteAPI.delete(t, recordUri: record) }
        } else {
            posts[post.uri, default: PostOverride()].downvoteUri = "pending"
            if let uri = try? await session.withAuthRetry({ t in
                try await DownvoteAPI.create(t, did: did, subjectUri: post.uri, subjectCid: post.cid)
            }) {
                posts[post.uri]?.downvoteUri = uri
            } else {
                posts[post.uri]?.downvoteUri = nil
            }
        }
    }

    func toggleFollow(profile: ProfileViewBasic, session: SessionStore) async {
        guard let did = session.activeDid else { return }
        if let current = followUri(for: profile) {
            follows[profile.did] = ""
            try? await session.withAuthRetry { t in try await BskyAPI.deleteRecord(t, atUri: current) }
        } else {
            follows[profile.did] = "pending"
            if let uri = try? await session.withAuthRetry({ t in
                try await BskyAPI.follow(t, did: did, subject: profile.did)
            }) {
                follows[profile.did] = uri
            } else {
                follows[profile.did] = ""
            }
        }
    }

    func hide(_ uri: String) { posts[uri, default: PostOverride()].hidden = true }

    /// Clear per-account state on account switch/logout.
    func reset() {
        posts = [:]
        follows = [:]
        downvotesLoaded = false
    }
}
