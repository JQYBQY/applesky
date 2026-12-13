import Foundation

/// Physical sides of the fullscreen player, independent of reading direction.
enum VideoSkip {
    case backward, forward

    func target(from current: Double, duration: Double) -> Double? {
        guard current.isFinite, duration.isFinite, duration > 0 else { return nil }
        let offset = self == .backward ? -10.0 : 10.0
        return min(duration, max(0, current + offset))
    }
}

enum VideoSwipe: Equatable {
    case exit, next

    static func direction(_ translation: CGSize, hasNextSource: Bool) -> Self? {
        let x = translation.width, y = translation.height
        if abs(x) > abs(y) * 1.2 { return .exit }
        guard abs(y) > abs(x) * 1.2 else { return nil }
        return y < 0 && hasNextSource ? .next : .exit
    }

    static func action(translation: CGSize, predicted: CGSize, hasNextSource: Bool,
                       inFlow: Bool = false) -> Self? {
        guard let action = direction(translation, hasNextSource: hasNextSource) else { return nil }
        let horizontal = abs(translation.width) > abs(translation.height)
        // Flow is the Home pager, where left already opens the author.
        if inFlow && horizontal && translation.width < 0 { return nil }
        let travel = horizontal ? translation.width : translation.height
        let projected = horizontal ? predicted.width : predicted.height
        let flick = abs(travel) >= 24 && (travel < 0 ? -projected : projected) >= 160
        return abs(travel) >= 76 || flick ? action : nil
    }
}

enum ProfileVideoSelection {
    /// Stay in the order of the section the reader opened. Never autoplay a
    /// post that would require a reveal or that the reader removed from view.
    static func next(after uri: String, in items: [FeedViewPost], allowSensitive: Bool,
                     isHidden: (String) -> Bool) -> PostView? {
        guard let index = items.firstIndex(where: { $0.post.uri == uri }) else { return nil }
        for row in items.dropFirst(index + 1) {
            let post = row.post
            guard post.uri != uri, !isHidden(post.uri),
                  post.author.viewer?.muted != true, post.author.viewer?.blockedBy != true,
                  post.author.viewer?.blocking == nil,
                  allowSensitive || !ContentLabels.isNsfw(post),
                  let url = PostMedia.from(post)?.items.first?.playlistURL,
                  url.scheme?.lowercased() == "https", url.host != nil else { continue }
            return post
        }
        return nil
    }
}
