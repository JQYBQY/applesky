import Foundation
import Testing
@testable import AppleSky

struct VideoGestureTests {
    @Test func doubleTapMovesExactlyTenSecondsWithinTheClip() {
        #expect(VideoSkip.backward.target(from: 21.5, duration: 60) == 11.5)
        #expect(VideoSkip.forward.target(from: 21.5, duration: 60) == 31.5)
        #expect(VideoSkip.backward.target(from: 3, duration: 6) == 0)
        #expect(VideoSkip.forward.target(from: 3, duration: 6) == 6)
        #expect(VideoSkip.forward.target(from: 0, duration: 0) == nil)
        #expect(VideoSkip.backward.target(from: .nan, duration: 20) == nil)
        #expect(VideoSkip.forward.target(from: 3, duration: .infinity) == nil)
    }

    @Test func fullscreenSwipeRoutesByOriginAndDirection() {
        func action(_ x: CGFloat, _ y: CGFloat, hasSource: Bool) -> VideoSwipe? {
            VideoSwipe.action(translation: CGSize(width: x, height: y), predicted: .zero, hasNextSource: hasSource)
        }
        #expect(action(0, -90, hasSource: false) == .exit)
        #expect(action(0, -90, hasSource: true) == .next)
        for hasSource in [true, false] {
            #expect(action(8, 110, hasSource: hasSource) == .exit)
            #expect(action(100, -18, hasSource: hasSource) == .exit)
            #expect(action(-100, 9, hasSource: hasSource) == nil)
            #expect(action(4, -10, hasSource: hasSource) == nil)
            #expect(action(85, 85, hasSource: hasSource) == nil)
        }
        #expect(VideoSwipe.action(translation: CGSize(width: 30, height: 0),
                                  predicted: CGSize(width: 180, height: 0), hasNextSource: true) == .exit)
    }

    @Test func profileOrderSkipsHiddenPhotosAndUnplayableVideos() {
        func row(_ id: String, _ embed: EmbedView?, sensitive: Bool = false) -> FeedViewPost {
            let author = ProfileViewBasic(did: "did:plc:artist", handle: "artist.example")
            return FeedViewPost(post: PostView(uri: id, cid: id, author: author, embed: embed,
                                               labels: sensitive ? [ATLabel(val: "nudity")] : nil))
        }
        let clip = EmbedView(type: "app.bsky.embed.video#view", playlist: "https://cdn.example/clip.m3u8")
        let rows = [row("earlier", clip), row("current", clip), row("hidden", clip),
                    row("photo", EmbedView(images: [EmbedImageView(thumb: "https://cdn.example/art.jpg")])),
                    row("unavailable", EmbedView(type: "app.bsky.embed.video#view", playlist: "")),
                    row("reveal", clip, sensitive: true), row("next", clip), row("last", clip)]
        func next(_ uri: String, allowSensitive: Bool = false) -> String? {
            ProfileVideoSelection.next(after: uri, in: rows, allowSensitive: allowSensitive,
                                       isHidden: { $0 == "hidden" })?.uri
        }
        #expect(next("current") == "next")
        #expect(next("current", allowSensitive: true) == "reveal")
        #expect(next("next") == "last")
        #expect(next("last") == nil)
        #expect(next("elsewhere") == nil)
    }
}
