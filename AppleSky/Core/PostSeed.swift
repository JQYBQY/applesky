import Foundation

/// Posts the reader already has in hand — a feed card, a profile row — kept so the post
/// screen can draw them in the first frame instead of waiting on `getPostThread`.
///
/// The navigation path still carries only the URI: stuffing a whole `PostView` in there
/// would redraw the stack every time a like landed. This cache is the side channel.
@MainActor
final class PostSeed {
    static let shared = PostSeed()
    weak var settings: AppSettings?
    weak var session: SessionStore?
    let opening = OpeningThread()

    func clear() {
        opening.cancel()
        posts.removeAll()
        order.removeAll()
    }

    /// Start the request before SwiftUI mounts the destination. A refresh or
    /// a different viewer never consumes an old request.
    func prepare(_ post: PostView) {
        if let session {
            opening.start(uri: post.uri, generation: session.generation) { [uri = post.uri] in
                try await session.withAuthRetry { try await BskyAPI.thread($0, uri: uri) }
            }
        }
        store(post)
    }
    /// Bound so a long session can't keep every opened post in memory forever.
    private static let cap = 40

    private var posts: [String: PostView] = [:]
    private var order: [String] = []

    func store(_ post: PostView, warmMedia: Bool = true) {
        if posts[post.uri] == nil {
            order.append(post.uri)
        }
        posts[post.uri] = post
        while order.count > Self.cap {
            posts.removeValue(forKey: order.removeFirst())
        }
        if warmMedia, settings?.textOnly != true, MediaWindow.eligible(post, allowSensitive: settings?.nsfw == .nsfw) {
            prefetch(post)
        }
    }

    func post(for uri: String) -> PostView? { posts[uri] }

    /// Kicks off the full-size image and the video playlist before the post screen asks
    /// for them, so the thumb that's already on the card isn't sitting there for long.
    private func prefetch(_ post: PostView) {
        guard let source = PostMedia.source(post.embed) else { return }
        if let playlist = source.playlistURL {
            VideoWarmup.shared.preparePost(playlist)
            return
        }
        // The gallery requests later images itself. Don't start a parallel
        // full-resolution download for every image before the push.
        if let item = source.first, let url = item.fullURL ?? item.thumbURL {
            ImageLoader.shared.prefetch(url, targetWidth: item.isGIF ? 420 : 600)
        }
    }
}

/// Single-use handoff, not a cache of stale comments or viewer permissions.
@MainActor
final class OpeningThread {
    private var pending: (uri: String, generation: Int, until: ContinuousClock.Instant,
                          task: Task<ThreadView, Error>)?

    func start(uri: String, generation: Int, now: ContinuousClock.Instant = .now,
               fetch: @escaping @MainActor () async throws -> ThreadView) {
        if let pending, pending.uri == uri, pending.generation == generation, pending.until > now { return }
        cancel()
        pending = (uri, generation, now + .seconds(3), Task(priority: .userInitiated) {
            try Task.checkCancellation()
            return try await fetch()
        })
    }

    func take(uri: String, generation: Int, now: ContinuousClock.Instant = .now) -> Task<ThreadView, Error>? {
        guard let pending, pending.uri == uri else { return nil }
        guard pending.generation == generation, pending.until > now else { cancel(); return nil }
        self.pending = nil
        return pending.task
    }

    func cancel() {
        pending?.task.cancel()
        pending = nil
    }
}
