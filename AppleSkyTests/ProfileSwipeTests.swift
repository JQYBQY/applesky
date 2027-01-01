import Foundation
import Observation
import os
import Testing
@testable import AppleSky

@MainActor
struct ProfileSwipeTests {
    @Test func profileFollowBackUsesInboundRelationship() {
        var profile = ProfileViewDetailed(did: "did:plc:other", handle: "artist.test")
        #expect(ProfileFollowAction(profile.basic) == .follow)
        profile.viewer = ViewerState(followedBy: "at://did:plc:other/app.bsky.graph.follow/abc")
        #expect(ProfileFollowAction(profile.basic).rawValue == "Follow back")
        #expect(ProfileFollowAction.followBack.pillWidth > ProfileFollowAction.follow.pillWidth)
        profile.viewer = ViewerState(following: "at://did:plc:me/app.bsky.graph.follow/def")
        #expect(ProfileFollowAction(profile.basic) == .follow)
    }

    @Test func tabHighlightTracksFingerInBothDirections() {
        for count in [5, 6] {
            let slot = 390 / CGFloat(count)
            for index in 0..<(count - 1) {
                for delta: CGFloat in [0, 0.25, 0.5, 0.85, 1, 0.25, 0] {
                    let expected = (CGFloat(index) + delta) * slot
                    let left = ProfilePaging.highlightOffset(origin: -390 * delta, width: 390,
                                                             index: index, count: count, rtl: false)
                    let right = ProfilePaging.highlightOffset(origin: 390 * (1 - delta), width: 390,
                                                              index: index + 1, count: count, rtl: false)
                    #expect(abs(left - expected) < 0.001)
                    #expect(abs(right - expected) < 0.001)
                }
            }
        }
        #expect(ProfilePaging.highlightOffset(origin: 195, width: 390, index: 0, count: 5, rtl: true) == -39)
        #expect(ProfilePaging.highlightOffset(origin: 40, width: 390, index: 0, count: 5, rtl: false) == 0)
    }

    @Test func profileBannerPinsBeforeTitleAndFollowAndReversesOnPullDown() {
        let layout = ProfileHeaderLayout(width: 390)
        let motion = ProfileHeaderMotion()
        let nameTop = layout.banner + ProfileHeaderLayout.avatarLift + ProfileHeaderLayout.spacing
        motion.update(offset: layout.banner, layout: layout, height: 380)
        #expect(layout.blur(at: motion.distance) == 0)
        #expect(motion.title == 0)
        motion.update(offset: nameTop + 16, layout: layout, height: 380)
        #expect(layout.blur(at: motion.distance) == 1)
        #expect(motion.title == 0.5)
        #expect(!motion.showFollow)
        motion.update(offset: 380, layout: layout, height: 380)
        #expect(motion.title == 1)
        #expect(motion.showFollow)
        let pinned = motion.distance
        motion.update(offset: 3000, layout: layout, height: 380)
        #expect(motion.distance == pinned)
        motion.update(offset: -55, layout: layout, height: 380)
        #expect(motion.distance == 0)
        #expect(motion.title == 0)
        #expect(!motion.showFollow)
    }

    @Test func refreshKeepsTheBannerAgainstTheAvatarThroughPullAndRelease() {
        let motion = ProfileHeaderMotion()
        for width: CGFloat in [320, 390, 1024] {
            let layout = ProfileHeaderLayout(width: width)
            let top: CGFloat = 101
            let resting = top + layout.banner
            for pull: CGFloat in [0, 0.5, 28, 56, 88, 104, 166, 167, 168, 205, 180, 60, 12, 0] {
                let sample = ProfileHeaderSample(width: width, height: 380, offset: -pull)
                motion.update(offset: sample.offset, layout: sample.layout, height: sample.height)
                let height = layout.bannerHeight(top: top, distance: motion.distance, pull: motion.pull)
                #expect(height == resting + pull)
                #expect(layout.blur(at: motion.distance, pull: motion.pull) == min(1, pull / 56))
                #expect(motion.title == 0)
                #expect(!motion.showFollow)
            }
            for offset in [layout.banner / 2, layout.banner, layout.banner + 20, 400] {
                motion.update(offset: offset, layout: layout, height: 380)
                let height = layout.bannerHeight(top: top, distance: motion.distance, pull: motion.pull)
                #expect(height == max(top, resting - offset))
            }
        }
    }

    @Test func refreshOnlyTriggersOnceOnReleaseBeyondTheThreshold() {
        let threshold = ProfileHeaderLayout.refreshThreshold
        #expect(!ProfileHeaderLayout.releasedForRefresh(from: .tracking, to: .interacting, offset: -167))
        #expect(!ProfileHeaderLayout.releasedForRefresh(from: .interacting, to: .decelerating, offset: -threshold + 1))
        #expect(ProfileHeaderLayout.releasedForRefresh(from: .interacting, to: .idle, offset: -threshold))
        #expect(ProfileHeaderLayout.releasedForRefresh(from: .interacting, to: .decelerating, offset: -205))
        #expect(!ProfileHeaderLayout.releasedForRefresh(from: .decelerating, to: .idle, offset: -100))
        #expect(!ProfileHeaderLayout.releasedForRefresh(from: .interacting, to: .decelerating, offset: 300))
    }

    @Test func compactFollowWaitsForTheActualActionRow() {
        let layout = ProfileHeaderLayout(width: 320)
        let motion = ProfileHeaderMotion()
        for height: CGFloat in [0, 600, 310] {
            motion.update(offset: 300, layout: layout, height: height)
            #expect(motion.showFollow == (height == 310))
        }
        let pinned = ProfileHeaderSample(width: 320, height: 310, offset: 310)
        #expect(pinned == ProfileHeaderSample(width: 320, height: 310, offset: 850))
        let expanded = ProfileHeaderSample(width: 320, height: 450, offset: 310)
        #expect(pinned != expanded)
        motion.update(offset: expanded.offset, layout: expanded.layout, height: expanded.height)
        #expect(!motion.showFollow)
        motion.update(offset: 299, layout: layout, height: 310)
        #expect(!motion.showFollow)
    }

    @Test func profileCardsFollowTheCurrentFilterAndSafetySettings() {
        let author = ProfileViewBasic(did: "did:plc:artist", handle: "artist.example")
        let image = EmbedImageView(thumb: "https://example.test/photo.jpg")
        let video = EmbedView(type: "app.bsky.embed.video#view", playlist: "https://example.test/clip.m3u8")
        let link = EmbedExternalView(uri: "https://example.test", thumb: "https://example.test/link.jpg")
        let embeds: [EmbedView?] = [nil, video, EmbedView(images: [image]), EmbedView(external: link),
                                    EmbedView(media: EmbedMediaBox(images: [image]))]
        for embed in embeds {
            let post = PostView(uri: "post", cid: "v", author: author, record: PostRecord(text: "caption"),
                                embed: embed, labels: [ATLabel(val: "nudity")])
            let row = ProfileRowData(FeedViewPost(post: post))
            for mode in MediaMode.allCases {
                let expected = switch mode {
                case .all: true
                case .media: PostMedia.from(post) != nil
                case .video: PostMedia.from(post)?.isVideo == true
                case .text: true
                }
                #expect(row.visible(mode: mode, safeOnly: false, followsMode: true) == expected)
                #expect(!row.visible(mode: mode, safeOnly: true, followsMode: false))
                #expect(row.visible(mode: mode, safeOnly: false, followsMode: false))
            }
        }
    }

    @Test func sparsePagesAdvanceWithoutHeightChangesAndStopAtCycles() {
        var stream = ProfileContinuation()
        for n in 1...19 {
            stream.advance(to: "page-\(n)", added: 0)
            let next = stream.demand(active: true, nearEnd: false, empty: true, failed: false)
            #expect(next == "page-\(n)")
            #expect(stream.demand(active: true, nearEnd: true, empty: false, failed: false) == next)
        }
        #expect(stream.delay <= .seconds(3))
        stream.advance(to: "page-20", added: 3)
        #expect(stream.skipped == 0)
        #expect(stream.demand(active: true, nearEnd: false, empty: false, failed: false) == nil)
        #expect(stream.demand(active: false, nearEnd: true, empty: false, failed: false) == nil)
        #expect(stream.demand(active: true, nearEnd: true, empty: true, failed: true) == nil)
        stream.advance(to: "page-4", added: 0)
        #expect(stream.cursor == nil)
    }

    @Test func continuationStopsAtEndOrRepeatedCursor() {
        for next in [nil, "", "same"] as [String?] {
            var stream = ProfileContinuation()
            stream.advance(to: "same", added: 1)
            stream.advance(to: next, added: 0)
            #expect(stream.demand(active: true, nearEnd: true, empty: true, failed: false) == nil)
        }
    }

    @Test func profileRequestsChooseTheNarrowestApplicableServerFilter() {
        #expect(ProfileSection.posts.filter(mode: .video) == "posts_with_video")
        #expect(ProfileSection.posts.filter(mode: .media) == "posts_with_media")
        #expect(ProfileSection.posts.filter(mode: .all) == "posts_no_replies")
        #expect(ProfileSection.posts.filter(mode: .text) == "posts_no_replies")
        for mode in MediaMode.allCases {
            #expect(ProfileSection.text.filter(mode: mode) == "posts_no_replies")
            #expect(ProfileSection.replies.filter(mode: mode) == "posts_and_replies_only")
            #expect(ProfileSection.reposts.filter(mode: mode) == nil)
        }
    }

    @Test func mixedResultsOnlyBuildRowsForTheRequestedSection() async throws {
        let author = ProfileViewBasic(did: "did:plc:artist", handle: "artist.example")
        let ref = StrongRef(uri: "root", cid: "root")
        let clip = EmbedView(type: "app.bsky.embed.video#view", playlist: "https://example.test/clip.m3u8")
        func make(_ uri: String, reply: Bool = false, repost: Bool = false,
                  video: Bool = false, unsafe: Bool = false) -> FeedViewPost {
            let record = PostRecord(text: "text", reply: reply ? ReplyRef(root: ref, parent: ref) : nil)
            let p = PostView(uri: uri, cid: uri, author: author, record: record,
                             embed: video ? clip : nil, labels: unsafe ? [ATLabel(val: "nudity")] : nil)
            return FeedViewPost(post: p, reason: repost ? FeedReason(type: "reasonRepost", by: author) : nil)
        }
        let mixed = [make("text"), make("clip", video: true), make("reply", reply: true),
                     make("share", repost: true), make("sharedReply", reply: true, repost: true),
                     make("hidden", video: true, unsafe: true)]
        func result(_ section: ProfileSection, _ mode: MediaMode = .all) async throws -> [String] {
            let rows = try await section.prepare(mixed, mode: mode, safeOnly: true)
            return rows.map { $0.item.post.uri }
        }
        #expect(try await result(.posts) == ["text", "clip"])
        #expect(try await result(.posts, .video) == ["clip"])
        #expect(try await result(.text) == ["text"])
        #expect(try await result(.replies) == ["reply"])
        #expect(try await result(.reposts) == ["share", "sharedReply"])
        #expect(try await result(.likes, .media) == ["clip"])
        #expect(try await result(.boards) == [])
    }

    @Test func profilePagingUsesVerticalViewport() {
        #expect(!ProfilePaging.nearEnd(bottom: 0, height: 0, viewport: 0))
        #expect(!ProfilePaging.nearEnd(bottom: 800, height: 6000, viewport: 800))
        #expect(ProfilePaging.nearEnd(bottom: 5100, height: 6000, viewport: 800))
    }

    @Test func nativePagerUsesSettledViewportIncludingCancelledDrags() {
        for count in [5, 6] {
            for width: CGFloat in [320, 393, 852] {
                for index in 0..<count {
                    for rounding: CGFloat in [-0.25, 0, 0.25] {
                        let offset = CGFloat(index) * width + rounding
                        #expect(ProfilePaging.landing(offset: offset, width: width, count: count) == index)
                    }
                }
            }
        }
        #expect(ProfilePaging.landing(offset: 0, width: 0, count: 5) == nil)
        #expect(ProfilePaging.landing(offset: .infinity, width: 390, count: 5) == nil)
        #expect(ProfilePaging.landing(offset: -30, width: 390, count: 5) == 0)
        #expect(ProfilePaging.landing(offset: 1950, width: 390, count: 5) == 4)
    }

    @Test func updatingOnePostDoesNotWakeUnrelatedCards() {
        let cache = PostLookup<String, Int>()
        let changes = OSAllocatedUnfairLock(initialState: 0)
        withObservationTracking {
            _ = cache["visible"]
        } onChange: {
            changes.withLock { $0 += 1 }
        }
        for i in 0..<600 { cache[String(i)] = i }
        #expect(changes.withLock { $0 } == 0)
        cache["visible"] = 1
        #expect(changes.withLock { $0 } == 1)
        #expect(cache["visible"] == 1)
    }

    @Test func openingPagesShareRequestsWithinOneProfileOnly() async throws {
        let pages = ProfileFirstPages()
        let subject = ProfileFirstPages.Scope(actor: "artist", viewer: "viewer")
        var requests = 0
        func page(_ scope: ProfileFirstPages.Scope, _ filter: String?) -> Task<BskyAPI.FeedPage, Error> {
            pages.request(for: scope, filter: filter) {
                requests += 1
                return BskyAPI.FeedPage(cursor: String(requests), feed: [])
            }
        }
        let posts = page(subject, "posts_no_replies")
        let text = page(subject, "posts_no_replies")
        let first = try await posts.value
        let second = try await text.value
        #expect(first.cursor == second.cursor)
        #expect(requests == 1)
        _ = try await page(subject, nil).value
        _ = try await page(subject, nil).value
        #expect(requests == 2)
        pages.reset()
        _ = try await page(subject, nil).value
        _ = try await page(.init(actor: "artist", viewer: nil), nil).value
        _ = try await page(.init(actor: "other", viewer: nil), nil).value
        #expect(requests == 5)
    }

    @Test func failedOrCancelledPagesCanBeRetried() async throws {
        let pages = ProfileFirstPages()
        let scope = ProfileFirstPages.Scope(actor: "artist", viewer: nil)
        let failed = pages.request(for: scope, filter: nil) { throw URLError(.timedOut) }
        _ = await failed.result
        let retry = pages.request(for: scope, filter: nil) { BskyAPI.FeedPage(cursor: "next", feed: []) }
        let value = try await retry.value
        #expect(value.cursor == "next")
        let pending = pages.request(for: scope, filter: "posts_no_replies") {
            BskyAPI.FeedPage(cursor: "stale", feed: [])
        }
        pages.reset()
        _ = await pending.result
        #expect(pending.isCancelled)
    }

    @Test func returnToPostRequiresTheFirstSectionAndDeliberateRightSwipe() {
        func back(_ x: CGFloat, _ y: CGFloat, start: Int = 0,
                  album: Bool = false, post: Bool = true) -> Bool {
            ProfileReturn(start: start, first: 0, album: album, fromPost: post)
                .accepts(CGSize(width: x, height: y))
        }
        #expect(back(100, 10))
        for section in 1...5 {
            #expect(!back(100, 10, start: section))
        }
        #expect(!back(100, 10, album: true))
        #expect(!back(100, 10, post: false))
        #expect(!back(24, 0))
        #expect(!back(-130, 0))
        #expect(!back(95, 85))
    }

    @Test func quickReturnAcceptsShortFlicksButPreservesAlbumsAndReversals() {
        let first = ProfileReturn(start: 0, first: 0, album: false, fromPost: true)
        let flick = CGSize(width: 32, height: 8)
        #expect(first.accepts(flick, velocity: 900))
        #expect(!first.accepts(flick, velocity: 10))
        #expect(!first.accepts(CGSize(width: 130, height: 10), velocity: -420))
        #expect(!first.accepts(CGSize(width: 32, height: 48), velocity: 900))
        #expect(!ProfileReturn(start: 1, first: 0, album: false, fromPost: true).accepts(flick, velocity: 900))
        #expect(!ProfileReturn(start: 0, first: 0, album: true, fromPost: true).accepts(flick, velocity: 900))
    }

    @Test func finishTracksRemainingDistanceWithoutMinimumWait() {
        #expect(ProfileSwipeMotion.finishDuration(remaining: 0, velocity: 0) == 0)
        #expect(ProfileSwipeMotion.finishDuration(remaining: 15, velocity: -400) < 0.01)
        #expect(ProfileSwipeMotion.finishDuration(remaining: 140, velocity: -3500) == 0.04)
        #expect(ProfileSwipeMotion.finishDuration(remaining: 744, velocity: 0) <= 0.14)
    }

    @Test func immediateReturnReuseExpires() {
        #expect(ProfileSwipeMotion.isRecent(.zero))
        #expect(ProfileSwipeMotion.isRecent(.seconds(14)))
        #expect(!ProfileSwipeMotion.isRecent(.seconds(15)))
        #expect(!ProfileSwipeMotion.isRecent(.seconds(-1)))
    }

    @Test func neighboringViewportsMatchTheHeaderAndKeepPinnedDepths() {
        func align(_ current: CGFloat, _ previous: CGFloat, height: CGFloat = 5000) -> CGFloat {
            ProfileSectionLayout.aligned(current: current, previous: previous, header: 300,
                                         height: height, viewport: 700)
        }
        #expect(align(-30, 800) == 0)
        #expect(align(152, 900) == 152)
        #expect(align(300, 900) == 900)
        #expect(align(1800, 20) == 300)
        #expect(align(1800, 930, height: 1000) == 300)
    }

    @Test func onlyAnOutwardAlbumPanYieldsToTheParent() {
        #expect(AlbumBoundary.outward(index: 0, count: 3, x: 250, y: 0))
        #expect(AlbumBoundary.outward(index: 2, count: 3, x: -250, y: 0))
        #expect(!AlbumBoundary.outward(index: 1, count: 3, x: 250, y: 0))
        #expect(!AlbumBoundary.outward(index: 2, count: 3, x: -20, y: 120))
    }

    @Test func mutualsUseTheProfileTotalNotThePreviewSize() {
        let a = ProfileViewBasic(did: "a", handle: "a", displayName: "Ada")
        let b = ProfileViewBasic(did: "b", handle: "bee")
        let c = ProfileViewBasic(did: "c", handle: "cat")
        let row = ProfileMutuals([a, a, b, c], total: 29)
        #expect(row?.avatars.map(\.did) == ["a", "b", "c"])
        #expect(row.map { String($0.label.characters) } == "Followed by Ada, @bee and 27 others")
        let paged = ProfileMutuals([a, b, c], total: nil)
        #expect(paged.map { String($0.label.characters) } == "Followed by Ada, @bee and others")
        #expect(ProfileMutuals([], total: 0) == nil)
    }

    @Test func sectionDepthExcludesHeaderAndClampsToAvailableContent() {
        #expect(ProfileSectionLayout.depth(offset: 135, header: 300) == 0)
        #expect(ProfileSectionLayout.depth(offset: 455, header: 300) == 155)
        #expect(ProfileSectionLayout.restored(155, height: 1400, viewport: 700) == 155)
        #expect(ProfileSectionLayout.restored(155, height: 730, viewport: 700) == 30)
        #expect(ProfileSectionLayout.restored(155, height: 100, viewport: 700) == 0)
    }

    @Test func preparedBioBelongsToOneViewerAuthorAndPost() {
        let key = ProfileArrivalKey(postURI: "post", author: "artist", viewer: "me")
        let guest = ProfileArrivalKey(postURI: "post", author: "artist", viewer: nil)
        #expect(canReuseProfileArrival(prepared: key, current: key))
        #expect(canReuseProfileArrival(prepared: guest, current: guest))
        #expect(!canReuseProfileArrival(prepared: nil, current: nil))
        #expect(!canReuseProfileArrival(prepared: key, current: guest))
        #expect(ProfileArrivalKey(postURI: "post", author: "artist", viewer: " ") == nil)
        for other in [ProfileArrivalKey(postURI: "post", author: "artist", viewer: "other"),
                      ProfileArrivalKey(postURI: "post", author: "other", viewer: "me"),
                      ProfileArrivalKey(postURI: "other", author: "artist", viewer: "me")] {
            #expect(!canReuseProfileArrival(prepared: key, current: other))
        }
    }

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
