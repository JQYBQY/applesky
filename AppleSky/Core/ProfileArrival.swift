import Foundation
import Observation

/// One gesture owns one pair of reads. The preview and the destination share
/// them, including when the finger lifts before either response arrives.
@MainActor @Observable
final class ProfileArrival: Hashable {
    nonisolated static func == (lhs: ProfileArrival, rhs: ProfileArrival) -> Bool { lhs === rhs }
    nonisolated func hash(into hasher: inout Hasher) { hasher.combine(ObjectIdentifier(self)) }

    let viewer: String?
    let post: PostView
    let author: ProfileViewDetailed
    private(set) var details: ProfileViewDetailed?
    private(set) var page: BskyAPI.FeedPage?
    @ObservationIgnored private var headerRequest: Task<ProfileViewDetailed, Error>?
    @ObservationIgnored private var postsRequest: Task<BskyAPI.FeedPage, Error>?

    init(post: PostView, viewer: String?) {
        self.post = post
        self.viewer = viewer
        let a = post.author
        author = ProfileViewDetailed(did: a.did, handle: a.handle, displayName: a.displayName,
                                     pronouns: a.pronouns, avatar: a.avatar, labels: a.labels,
                                     viewer: a.viewer, associated: a.associated,
                                     verification: a.verification, status: a.status)
    }

    func start(using session: SessionStore) {
        guard headerRequest == nil, session.active?.did == viewer else { return }
        let did = author.did
        headerRequest = Task { [weak self, viewer] in
            try Task.checkCancellation()
            guard session.active?.did == viewer else { throw CancellationError() }
            let result = try await session.withAuthRetry { t in
                try await BskyAPI.profile(t, actor: did)
            }
            try Task.checkCancellation()
            guard session.active?.did == viewer, result.did == did else { throw CancellationError() }
            self?.details = result
            return result
        }
        postsRequest = Task { [weak self, viewer] in
            try Task.checkCancellation()
            guard session.active?.did == viewer else { throw CancellationError() }
            let result = try await session.withAuthRetry { t in
                try await BskyAPI.authorFeed(t, actor: did, filter: "posts_no_replies")
            }
            try Task.checkCancellation()
            guard session.active?.did == viewer else { throw CancellationError() }
            self?.page = result
            return result
        }
    }

    func header() async throws -> ProfileViewDetailed {
        guard let headerRequest else { throw CancellationError() }
        return try await headerRequest.value
    }

    func posts() async throws -> BskyAPI.FeedPage {
        guard let postsRequest else { throw CancellationError() }
        return try await postsRequest.value
    }

    func cancel() {
        headerRequest?.cancel()
        postsRequest?.cancel()
    }
}

enum ProfileSwipeMotion {
    static func progress(translation: CGFloat, width: CGFloat) -> CGFloat {
        guard width > 0 else { return 0 }
        return min(1, max(0, -translation / width))
    }

    static func commits(progress: CGFloat, velocity: CGFloat, width: CGFloat) -> Bool {
        guard width > 0, velocity < 340 else { return false }
        let projected = progress - velocity * 0.17 / width
        return projected >= 0.36 || (progress >= 0.025 && velocity < -560)
    }
}
