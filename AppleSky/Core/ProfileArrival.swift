import Foundation
import Observation

struct ProfileArrivalKey: Equatable, Sendable {
    let postURI: String
    let author: String
    let viewer: String?

    init?(postURI: String, author: String, viewer: String?) {
        // nil is a real guest session; an empty account identifier isn't.
        guard [postURI, author, viewer].compactMap({ $0 }).allSatisfy({
            !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }) else { return nil }
        self.postURI = postURI
        self.author = author
        self.viewer = viewer
    }
}

func canReuseProfileArrival(prepared: ProfileArrivalKey?, current: ProfileArrivalKey?) -> Bool {
    guard let prepared, let current else { return false }
    return prepared == current
}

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
    private(set) var requestedFilter: String?
    private(set) var page: BskyAPI.FeedPage?
    private(set) var rows: [ProfileRowData] = []
    private(set) var loadedAt: ContinuousClock.Instant?
    private(set) var generation: Int?
    private(set) var safeOnly = false
    private(set) var mode: MediaMode?
    private(set) var openingID = UUID()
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

    var key: ProfileArrivalKey? {
        ProfileArrivalKey(postURI: post.uri, author: author.did, viewer: viewer)
    }

    func prepareHeader(using session: SessionStore) {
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
    }

    func start(using session: SessionStore, mode: MediaMode, safeOnly: Bool) {
        prepareHeader(using: session)
        guard postsRequest == nil, session.active?.did == viewer else { return }
        let did = author.did
        let filter = ProfileSection.posts.filter(mode: mode)
        requestedFilter = filter
        generation = session.generation
        self.mode = mode
        self.safeOnly = safeOnly
        if let row = ProfileSection.posts.row(FeedViewPost(post: post), mode: mode, safeOnly: safeOnly) {
            rows = [row]
        }
        postsRequest = Task { [weak self, viewer] in
            try Task.checkCancellation()
            guard session.active?.did == viewer else { throw CancellationError() }
            let result = try await session.withAuthRetry { t in
                try await BskyAPI.authorFeed(t, actor: did, filter: filter)
            }
            try Task.checkCancellation()
            guard session.active?.did == viewer else { throw CancellationError() }
            // Prepare once off the main actor. Both the sliding preview and the
            // live destination use the same immutable rows and media metadata.
            let rows = try await ProfileSection.posts.prepare(result.feed, mode: mode, safeOnly: safeOnly)
            try Task.checkCancellation()
            guard session.active?.did == viewer else { throw CancellationError() }
            self?.openingID = UUID()
            self?.rows = rows
            self?.page = result
            self?.loadedAt = .now
            return result
        }
    }

    @ObservationIgnored private var invalidated = false

    func invalidateReuse() { invalidated = true }

    func reusable(for key: ProfileArrivalKey?, session: SessionStore, mode: MediaMode, safeOnly: Bool) -> Bool {
        guard !invalidated, canReuseProfileArrival(prepared: self.key, current: key),
              generation == session.generation, self.mode == mode, self.safeOnly == safeOnly,
              let loadedAt, let details, details.viewer?.blocking == nil,
              details.viewer?.blockedBy != true, details.viewer?.muted != true else { return false }
        return ProfileSwipeMotion.isRecent(loadedAt.duration(to: .now))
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
    static func isRecent(_ age: Duration) -> Bool { age >= .zero && age < .seconds(15) }

    /// Only animate the distance still uncovered. Never wait for this to navigate.
    static func finishDuration(remaining: CGFloat, velocity: CGFloat) -> Double {
        min(0.14, max(0, remaining) / max(1800, abs(velocity)))
    }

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
