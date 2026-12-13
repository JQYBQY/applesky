import Foundation
import Testing
@testable import AppleSky

@MainActor
struct ProfileSwipeTests {
    @Test func profileTracksFingerInWindowCoordinates() {
        for width: CGFloat in [320, 390, 744] {
            #expect(ProfileSwipeMotion.progress(translation: -width / 2, width: width) == 0.5)
            #expect(ProfileSwipeMotion.progress(translation: -width * 2, width: width) == 1)
            #expect(ProfileSwipeMotion.progress(translation: width / 2, width: width) == 0)
        }
        #expect(ProfileSwipeMotion.progress(translation: -10, width: 0) == 0)
    }

    @Test func shortPullCancelsButDeliberateFlickOpens() {
        #expect(!ProfileSwipeMotion.commits(progress: 0.15, velocity: 0, width: 390))
        #expect(ProfileSwipeMotion.commits(progress: 0.45, velocity: 0, width: 390))
        #expect(ProfileSwipeMotion.commits(progress: 0.08, velocity: -720, width: 744))
        #expect(ProfileSwipeMotion.commits(progress: 0.30, velocity: -210, width: 390))
    }

    @Test func reversalCancelsEvenAfterCrossingThreshold() {
        #expect(!ProfileSwipeMotion.commits(progress: 0.4, velocity: 220, width: 390))
        #expect(!ProfileSwipeMotion.commits(progress: 0.8, velocity: 640, width: 390))
    }

    @Test func firstFrameUsesPostAuthorWithoutInventingProfileStats() {
        let author = ProfileViewBasic(did: "did:plc:artist", handle: "artist.example",
                                      displayName: "蜂", avatar: "https://example.org/avatar.png")
        let post = PostView(uri: "at://did:plc:artist/app.bsky.feed.post/a", cid: "a", author: author)
        let entry = ProfileArrival(post: post, viewer: nil)
        #expect(entry.author.did == author.did)
        #expect(entry.author.name == author.name)
        #expect(entry.author.handle == author.handle)
        #expect(entry.author.avatar == author.avatar)
        #expect(entry.author.followersCount == nil)
        #expect(entry.details == nil)
        #expect(entry.page == nil)
        #expect(entry.post == post)
    }
}
