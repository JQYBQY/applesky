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
        if warmMedia, settings?.textOnly != true { prefetch(post) }
    }

    func post(for uri: String) -> PostView? { posts[uri] }

    /// Kicks off the full-size image and the video playlist before the post screen asks
    /// for them, so the thumb that's already on the card isn't sitting there for long.
    private func prefetch(_ post: PostView) {
        guard let media = PostMedia.from(post) else { return }
        for item in media.items {
            if let url = item.fullURL ?? item.thumbURL {
                ImageLoader.shared.prefetch(url, targetWidth: 600)
            }
            if let playlist = item.playlistURL {
                VideoWarmup.shared.warm(playlist)
            }
        }
    }
}
