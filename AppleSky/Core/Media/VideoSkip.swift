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

/// A side hold previews 2×. Only dragging down deliberately arms a lock.
struct ReelSpeedHold {
    static let choices: [Float] = [2, 1.5, 1.25, 1, 0.75, 0.5]
    static let threshold: CGFloat = 32
    static let step: CGFloat = 32
    let original: Float

    func selection(down: CGFloat) -> Float? {
        guard down.isFinite, down >= Self.threshold else { return nil }
        let index = min(CGFloat(Self.choices.count - 1), (down - Self.threshold) / Self.step)
        return Self.choices[Int(index)]
    }

    func released(selection: Float?, cancelled: Bool, inReel: Bool) -> Float {
        // An interruption cancels the gesture. A deliberate release resets Reels.
        if cancelled { return original }
        return selection ?? (inReel ? 1 : original)
    }

    static func label(_ value: Float) -> String { String(format: "%g×", value) }
}

/// Reels keep their policy when the same video expands to fullscreen.
enum VideoContext {
    case inline, reel, fullscreen

    func autoplay(preference: @autoclosure () -> Bool) -> Bool {
        self != .fullscreen || preference()
    }
}

enum ReelPreload {
    static func related(after index: Int, in items: [FeedViewPost], allowSensitive: Bool) -> Int? {
        guard items.indices.contains(index), PostMedia.source(items[index].post.embed)?.isVideo == true else { return nil }
        let source = items[index].post
        let tags = Set(ForumCommunity.tags(source))
        return items.indices.dropFirst(index + 1).prefix(8).first { i in
            let post = items[i].post
            return post.uri != source.uri && playlist(for: post, allowSensitive: allowSensitive) != nil &&
                (source.author.did == post.author.did || !tags.isDisjoint(with: ForumCommunity.tags(post)))
        }
    }

    static func playlist(after index: Int, in items: [FeedViewPost], allowSensitive: Bool,
                         backward: Bool = false) -> URL? {
        guard items.indices.contains(index) else { return nil }
        let neighbor = index + (backward ? -1 : 1)
        guard items.indices.contains(neighbor) else { return nil }
        let post = items[neighbor].post
        guard post.uri != items[index].post.uri else { return nil }
        return playlist(for: post, allowSensitive: allowSensitive)
    }

    static func playlist(for post: PostView, allowSensitive: Bool) -> URL? {
        guard let embed = post.embed, embed.playlist != nil || embed.media?.playlist != nil,
              MediaWindow.eligible(post, allowSensitive: allowSensitive),
              let url = PostMedia.source(embed)?.playlistURL,
              url.scheme?.lowercased() == "https", url.host != nil else { return nil }
        return url
    }
}

enum VideoEndBehavior: Equatable {
    case replay, advance, stop

    static func resolve(autoplay: Bool, autoscroll: Bool, hasNextSource: Bool) -> Self {
        if autoscroll && hasNextSource { return .advance }
        return autoplay ? .replay : .stop
    }
}

/// The controls belong immediately above the moving comments sheet.
enum ReelLayout {
    static func mediaHeight(sheetTop: CGFloat?, topInset: CGFloat, initial: CGFloat, height: CGFloat) -> CGFloat {
        min(max(0, height - topInset), max(0, sheetTop.map { $0 - topInset } ?? initial))
    }
}

/// Offset is measured from the center of the viewport, in screen points.
struct MediaZoom: Equatable {
    var scale: CGFloat = 1
    var offset: CGSize = .zero

    func ownsDrag(pinching: Bool) -> Bool { pinching || scale > 1 }

    func pinched(by factor: CGFloat, from start: CGPoint, to point: CGPoint,
                 in size: CGSize, aspect: CGFloat) -> Self {
        let next = min(4, max(1, scale * factor))
        let ratio = next / scale
        let x = point.x - size.width / 2 - (start.x - size.width / 2 - offset.width) * ratio
        let y = point.y - size.height / 2 - (start.y - size.height / 2 - offset.height) * ratio
        return Self(scale: next).panned(by: CGSize(width: x, height: y), in: size, aspect: aspect)
    }

    func panned(by delta: CGSize, in size: CGSize, aspect: CGFloat) -> Self {
        guard scale > 1, aspect > 0, size.width > 0, size.height > 0 else { return Self() }
        // Limit panning to the fitted media, excluding letterboxing.
        let width = min(size.width, size.height * aspect)
        let x = max(0, (width * scale - size.width) / 2)
        let y = max(0, (width / aspect * scale - size.height) / 2)
        return Self(scale: scale, offset: CGSize(
            width: min(x, max(-x, offset.width + delta.width)),
            height: min(y, max(-y, offset.height + delta.height))))
    }
}

/// A fullscreen presentation has no pager. A deliberate swipe dismisses it.
enum VideoSwipe {
    static func tracks(_ translation: CGSize) -> Bool {
        let x = abs(translation.width), y = abs(translation.height)
        return max(x, y) > min(x, y) * 1.2
    }

    static func dismisses(_ translation: CGSize, predicted: CGSize) -> Bool {
        guard tracks(translation) else { return false }
        let horizontal = abs(translation.width) > abs(translation.height)
        let travel = horizontal ? translation.width : translation.height
        let projected = horizontal ? predicted.width : predicted.height
        let flick = abs(travel) >= 24 && (travel < 0 ? -projected : projected) >= 160
        return abs(travel) >= 76 || flick
    }
}

/// HLS may offer a 1080p stream for a small, muted preview. Round up to a
/// rendition that covers the display pixels. Focused playback stays unrestricted.
enum PreviewResolution {
    static func maximum(width: CGFloat, scale: CGFloat, aspect: Double) -> CGSize {
        guard width > 0, scale > 0, aspect.isFinite, (0.25...4).contains(aspect) else { return .zero }
        let pixels = width * scale
        let shortSide = min(pixels, pixels / aspect)
        guard let tier = [360, 540, 720, 1080].first(where: { CGFloat($0) >= shortSide }) else { return .zero }
        let w = CGFloat(tier) * max(1, aspect)
        return CGSize(width: ceil(w), height: ceil(w / aspect))
    }
}
