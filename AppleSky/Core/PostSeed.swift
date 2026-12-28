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
        requestThread(post.uri)
        store(post)
    }

    /// Use the double-tap recognition interval for the thread request. Only a
    /// confirmed open should warm full media, record a read or change navigation.
    func anticipate(_ uri: String) {
        guard NetworkMonitor.shared.canPreloadVideo, session?.isLoggedIn == true else { return }
        requestThread(uri, speculative: true)
    }

    private func requestThread(_ uri: String, speculative: Bool = false) {
        guard let session else { return }
        opening.start(uri: uri, generation: session.generation, speculative: speculative) {
            try await session.withAuthRetry { try await BskyAPI.thread($0, uri: uri, depth: ThreadReplyLayout.requestDepth) }
        }
    }

    /// Bound so a long session can't keep every opened post in memory forever.
    private static let cap = 40

    private var posts: [String: PostView] = [:]
    private var order: [String] = []

    func store(_ post: PostView, warmMedia: Bool = true) {
        if posts[post.uri] != nil { order.removeAll { $0 == post.uri } }
        order.append(post.uri)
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

    private var expiry: Task<Void, Never>?

    func start(uri: String, generation: Int, now: ContinuousClock.Instant = .now, speculative: Bool = false,
               fetch: @escaping @MainActor () async throws -> ThreadView) {
        if let pending, pending.uri == uri, pending.generation == generation, pending.until > now {
            if !speculative { expiry?.cancel(); expiry = nil }
            return
        }
        cancel()
        pending = (uri, generation, now + .seconds(3), Task(priority: .userInitiated) {
            try Task.checkCancellation()
            return try await fetch()
        })
        if speculative {
            // A Like, link or embedded control can consume the tap instead.
            expiry = Task { [weak self] in
                do { try await Task.sleep(for: .milliseconds(750)) } catch { return }
                guard !Task.isCancelled else { return }
                self?.cancel()
            }
        }
    }

    func take(uri: String, generation: Int, now: ContinuousClock.Instant = .now) -> Task<ThreadView, Error>? {
        guard let pending, pending.uri == uri else { return nil }
        guard pending.generation == generation, pending.until > now else { cancel(); return nil }
        expiry?.cancel()
        expiry = nil
        self.pending = nil
        return pending.task
    }

    func cancel() {
        expiry?.cancel()
        expiry = nil
        pending?.task.cancel()
        pending = nil
    }
}
