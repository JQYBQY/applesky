import Foundation
import AVFoundation
import ImageIO
import UIKit
import Testing
@testable import AppleSky

struct VideoGestureTests {
    @MainActor @Test func tappedVideoKeepsOnlyItsAssetThroughFeedTeardown() throws {
        let url = try silentClip()
        defer { try? FileManager.default.removeItem(at: url) }
        let manager = VideoPlaybackManager()
        let warmer = VideoWarmup()
        let original = AVPlayerItem(url: url)
        let preview = AVPlayer(playerItem: original)
        manager.activate(preview)
        warmer.preparePost(url, manager: manager)
        #expect(!warmer.hasPlayer(for: url))
        manager.deactivate(preview)
        preview.replaceCurrentItem(with: nil)
        #expect(warmer.takePlayer(for: url, asPreview: true) == nil)
        let focused = try #require(warmer.takePlayer(for: url)?.currentItem)
        #expect(focused !== original)
        #expect(focused.asset === original.asset)
        #expect(warmer.takePlayer(for: url) == nil)
    }

    @Test func mixedFeedChecksVisibilityOnlyForPossibleVideos() {
        let author = ProfileViewBasic(did: "did:plc:a", handle: "author.test")
        let stream = "https://example.test/video.m3u8"
        func row(_ uri: String, _ embed: EmbedView? = nil) -> FeedViewPost {
            FeedViewPost(post: PostView(uri: uri, cid: uri, author: author, embed: embed))
        }
        let rows = [row("first"), row("text"), row("photo", EmbedView(images: [EmbedImageView()])),
                    row("missing", EmbedView(type: "app.bsky.embed.video#view")),
                    row("other", EmbedView(type: "app.bsky.embed.external#view", playlist: stream)),
                    row("hidden", EmbedView(type: "app.bsky.embed.video#view", playlist: stream)),
                    row("quoted", EmbedView(media: EmbedMediaBox(type: "app.bsky.embed.video#view", playlist: stream)))]
        var checked: [String] = []
        let next = ProfileVideoSelection.next(after: 0, in: rows, firstByURI: FeedPositions(rows).byURI,
                                               allowSensitive: false) {
            checked.append($0)
            return $0 == "hidden"
        }
        #expect(checked == ["other", "hidden", "quoted"])
        #expect(next?.uri == "quoted")
        #expect(EmbedView(type: "app.bsky.embed.video", playlist: stream).isVideo)
    }

    @Test func gifChecksUseThePathAndHandleMixedCase() {
        for ext in ["gif", "giF", "gIf", "gIF", "Gif", "GiF", "GIf", "GIF"] {
            #expect(PostMedia.isGifExternal("https://cdn.example/🎞️.\(ext)?ww=120#frame"))
        }
        for uri in ["", ".", ".g", ".gi", "https://example.com/.gif/foo", "https://example.com/photo.gifv",
                    "https://example.com/a#clip.gif", "https://example.com/watch?name=file.GiF"] {
            #expect(!PostMedia.isGifExternal(uri))
        }
    }

    @Test func gifSizeComesFromMediaEvenInQuotedPosts() throws {
        let uri = "https://cdn.example/clip.GIF?hh=280&ww=498"
        let embed = EmbedView(media: EmbedMediaBox(external: EmbedExternalView(uri: uri)))
        let source = try #require(PostMedia.source(embed))
        let item = try #require(source.first)
        #expect(item.isGIF && !item.isVideo)
        #expect(item.aspect == 498.0 / 280)
        #expect(abs(source.sumHeights { 498 / $0 } - 280) < 0.001)
        #expect(PostMedia.gifAspect("https://cdn.example/a.gif?width=100&height=200") == 0.5)
        #expect(PostMedia.gifAspect("https://cdn.example/a.gif?w=100&h=0") == nil)
        #expect(!PostMedia.isGifExternal("https://cdn.example/page?redirect=cat.gif"))
    }

    @MainActor @Test func gifAdvancesAndLoopsWithAuthoredTiming() async throws {
        let data = NSMutableData()
        let destination = try #require(CGImageDestinationCreateWithData(data, "com.compuserve.gif" as CFString, 2, nil))
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: 80, height: 40), format: format)
        for (color, delay) in [(UIColor.red, 0.06), (.blue, 0.2)] {
            let frame = renderer.image { ctx in
                color.setFill()
                ctx.fill(CGRect(x: 0, y: 0, width: 80, height: 40))
            }
            CGImageDestinationAddImage(destination, try #require(frame.cgImage), [
                kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFDelayTime: delay]
            ] as CFDictionary)
        }
        #expect(CGImageDestinationFinalize(destination))
        let decoder = try #require(GIFDecoder(data: data as Data, width: 80))
        let a = await decoder.next(), b = await decoder.next(), loop = await decoder.next()
        let first = try #require(a)
        #expect(first.image.size.width == 2 * first.image.size.height)
        #expect(first.image !== b?.image)
        #expect(first.image === loop?.image)
        #expect(first.delay == GIFDecoder.delay(0.06))
        #expect(b?.delay == GIFDecoder.delay(0.2))
        #expect(GIFDecoder.delay(0) == .milliseconds(100))
        #expect(GIFDecoder(data: Data(), width: 100) == nil)
    }

    @Test func sideHoldRequiresDownwardTravelToLockSpeed() {
        let hold = ReelSpeedHold(original: 1.25)
        for drag: CGFloat in [-200, 0, 12, 31, .infinity, .nan] {
            let selection = hold.selection(down: drag)
            #expect(selection == nil)
            #expect(hold.released(selection: selection, cancelled: false, inReel: true) == 1)
        }
        for (i, speed) in ReelSpeedHold.choices.enumerated() {
            let selected = hold.selection(down: 32 + 32 * CGFloat(i))
            #expect(selected == speed)
            #expect(hold.released(selection: selected, cancelled: false, inReel: true) == speed)
            #expect(hold.released(selection: selected, cancelled: true, inReel: true) == 1.25)
        }
        #expect(hold.selection(down: 1000) == 0.5)
        #expect(hold.selection(down: 40) == 2)
        #expect(hold.selection(down: 10) == nil)
    }

    @Test func releasingSideHoldResetsEveryLockedReelSpeedOnly() {
        for original in ReelSpeedHold.choices {
            let hold = ReelSpeedHold(original: original)
            #expect(hold.released(selection: nil, cancelled: false, inReel: true) == 1)
            #expect(hold.released(selection: nil, cancelled: true, inReel: true) == original)
            #expect(hold.released(selection: nil, cancelled: false, inReel: false) == original)
        }
    }

    @MainActor @Test func nextReelSurvivesPreviewExpiryAndReleasesWhenLeaving() async throws {
        let next = try silentClip(), other = try silentClip()
        defer {
            try? FileManager.default.removeItem(at: next)
            try? FileManager.default.removeItem(at: other)
        }
        let pool = VideoWarmup(expiry: .milliseconds(25), canPreload: { true }, powerAllowsPreloading: { true })
        pool.preparePreview(next, resolution: CGSize(width: 320, height: 180))
        #expect(pool.hasPlayer(for: next, asPreview: true))
        pool.prepareNextReel(next)
        #expect(!pool.hasPlayer(for: next, asPreview: true))
        #expect(pool.hasPlayer(for: next))
        pool.warm(other)
        #expect(pool.hasPlayer(for: other))
        try await Task.sleep(for: .milliseconds(150))
        #expect(!pool.hasPlayer(for: other))
        #expect(pool.takePlayer(for: next, asPreview: true) == nil)
        let player = try #require(pool.takePlayer(for: next))
        #expect(player.currentItem?.preferredMaximumResolution == .zero)
        #expect(player.currentItem?.preferredForwardBufferDuration == 0)
        pool.prepareNextReel(other)
        #expect(pool.hasPlayer(for: other))
        pool.prepareNextReel(nil)
        #expect(!pool.hasPlayer(for: other))
    }

    @Test func reelPlaybackStartsDuringTheSnapWithoutCommittingTentativeIDs() {
        let swipe = ReelSwipe()
        swipe.begin()
        swipe.track("next")
        #expect(swipe.playbackID == nil)
        swipe.track("original")
        swipe.settle()
        #expect(swipe.playbackID == "original")
        swipe.track("previous")
        #expect(swipe.playbackID == "previous" && swipe.moving)
        #expect(swipe.finish() == "previous")
        #expect(swipe.playbackID == nil && !swipe.moving)
    }

    @MainActor @Test func preparingTheFollowingPreviewKeepsTheIncomingOne() throws {
        let a = try silentClip(), b = try silentClip(), c = try silentClip()
        defer { for url in [a, b, c] { try? FileManager.default.removeItem(at: url) } }
        let pool = VideoWarmup(canPreload: { true }, powerAllowsPreloading: { true })
        pool.preparePreview(a, resolution: .zero)
        pool.preparePreview(b, resolution: .zero)
        #expect(pool.hasPlayer(for: a, asPreview: true))
        pool.prepareNextReel(b)
        pool.preparePreview(c, resolution: .zero)
        #expect(!pool.hasPlayer(for: a))
        #expect(pool.hasPlayer(for: c, asPreview: true))
        let warm = try #require(pool.takePlayer(for: b))
        #expect(warm.isMuted && warm.rate == 0)
        #expect(warm.currentItem?.preferredForwardBufferDuration == 0)
    }

    @Test func reelSwipeOnlyPublishesTheFinalPosition() {
        let drag = ReelSwipe()
        drag.begin()
        for id in ["next", "start", "previous", "start"] { drag.track(id) }
        drag.track(nil)
        #expect(drag.finish() == "start")
        #expect(!drag.moving && drag.candidate == nil)
        drag.begin()
        drag.track("previous")
        #expect(drag.finish() == "previous")
        drag.begin()
        #expect(drag.finish() == nil)
    }

    @MainActor @Test func reelReversalKeepsTheBufferedItemAndReleasesAudio() throws {
        let url = try silentClip()
        defer { try? FileManager.default.removeItem(at: url) }
        let pool = VideoWarmup.shared
        let scope = UUID()
        pool.setReelScope(scope)
        let video = VideoPlayback(activateAudio: {}, deactivateAudio: {})
        defer {
            video.unloadFlowVideo()
            pool.setReelScope(nil)
        }
        video.load(url: url, autoplay: true, reelCaptions: true)
        let player = video.player
        let item = try #require(player.currentItem)
        video.unloadFlowVideo(reelScope: scope)
        #expect(player.rate == 0 && player.isMuted)
        #expect(!VideoPlaybackManager.shared.isCurrent(player))
        #expect(item.outputs.isEmpty)
        #expect(pool.takePlayer(for: url, asPreview: true) == nil)
        #expect(pool.takePlayer(for: url) == nil)
        video.load(url: url, autoplay: true, reelCaptions: true)
        #expect(video.player === player && video.player.currentItem === item)
        #expect(video.playing && VideoPlaybackManager.shared.isCurrent(player))
        video.pause()
        video.unloadFlowVideo(reelScope: scope)
        pool.setReelScope(UUID())
        #expect(player.currentItem == nil)
        pool.parkReel(AVPlayer(url: url), url: url, scope: scope, position: 3.25)
        #expect(!pool.hasPlayer(for: url))
    }

    @MainActor @Test func bothSwipeDirectionsProtectTheIncomingPlayerBeforeItIsClaimed() async throws {
        let a = try silentClip(), b = try silentClip(), c = try silentClip()
        defer { for url in [a, b, c] { try? FileManager.default.removeItem(at: url) } }
        let scope = UUID()
        let pool = VideoWarmup(expiry: .milliseconds(80), canPreload: { true }, powerAllowsPreloading: { true })
        pool.setReelScope(scope)
        for destination in [a, c] {
            pool.parkReel(AVPlayer(url: a), url: a, scope: scope, position: 3.25)
            pool.prepareNextReel(c)
            pool.reelDestination = destination
            let outgoing = AVPlayer(url: b)
            pool.parkReel(outgoing, url: b, scope: scope, position: 3.25)
            #expect(pool.hasPlayer(for: destination == a ? c : a) == false)
            if destination == a {
                #expect(pool.takeParkedReel(for: destination)?.position == 3.25)
            } else {
                #expect(pool.takePlayer(for: destination) != nil)
            }
            #expect(pool.hasPlayer(for: b))
            try await Task.sleep(for: .milliseconds(180))
            #expect(!pool.hasPlayer(for: b) && outgoing.currentItem == nil)
        }
    }

    @MainActor @Test func reversalWithoutSpeculativeStreamPreservesOldestDestination() throws {
        let a = try silentClip(), b = try silentClip(), c = try silentClip()
        defer { for url in [a, b, c] { try? FileManager.default.removeItem(at: url) } }
        let pool = VideoWarmup(canPreload: { false }, powerAllowsPreloading: { true })
        let scope = UUID()
        pool.setReelScope(scope)
        let incoming = AVPlayer(url: a)
        pool.parkReel(incoming, url: a, scope: scope, position: 1)
        pool.parkReel(AVPlayer(url: b), url: b, scope: scope, position: 2)
        pool.reelDestination = a
        pool.parkReel(AVPlayer(url: c), url: c, scope: scope, position: 3)
        #expect(pool.takeParkedReel(for: a)?.player === incoming)
        #expect(pool.reelDestination == nil)
        #expect(!pool.hasPlayer(for: b))
        #expect(pool.hasPlayer(for: c))
        pool.setReelScope(nil)
    }

    @MainActor @Test func pressureDropsReservationsWithoutTouchingForegroundPlayback() throws {
        let a = try silentClip(), b = try silentClip(), c = try silentClip()
        defer { for url in [a, b, c] { try? FileManager.default.removeItem(at: url) } }
        let pool = VideoWarmup(canPreload: { true }, powerAllowsPreloading: { true })
        let scope = UUID()
        pool.setReelScope(scope)
        pool.prepareNextReel(a)
        let foreground = try #require(pool.takePlayer(for: a))
        let original = try #require(foreground.currentItem)
        let parked = AVPlayer(url: b)
        pool.parkReel(parked, url: b, scope: scope, position: 1)
        pool.prepareNextReel(c)
        pool.releaseInactivePlayers()
        #expect(foreground.currentItem === original)
        #expect(parked.currentItem == nil)
        #expect(!pool.hasPlayer(for: b) && !pool.hasPlayer(for: c))
        pool.prepareNextReel(c)
        #expect(pool.takePlayer(for: c) != nil)
    }

    private func silentClip() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".caf")
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 8000, channels: 1))
        let silence = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 40000))
        silence.frameLength = 40000
        try AVAudioFile(forWriting: url, settings: format.settings).write(from: silence)
        return url
    }

    @MainActor @Test func scrollingPreviewCancelsFastPassesAndReusesBrieflyParkedPlayer() async throws {
        let url = try silentClip()
        defer { try? FileManager.default.removeItem(at: url) }
        let preview = FeedVideoPreview()
        defer { preview.stop() }
        let source = FeedVideoPreview.Source(url: url, resolution: CGSize(width: 640, height: 360), profile: false)
        preview.configure(source)
        for _ in 0..<20 {
            preview.setVisible(true)
            preview.setVisible(false)
        }
        try await Task.sleep(for: .milliseconds(150))
        #expect(preview.player == nil)
        preview.setVisible(true)
        for _ in 0..<50 where preview.player == nil { try await Task.sleep(for: .milliseconds(10)) }
        let player = try #require(preview.player)
        let item = try #require(player.currentItem)
        preview.setVisible(false)
        let manager = VideoPlaybackManager.shared
        #expect(manager.previewAsset(for: url) == nil)
        #expect(manager.makeItem(for: url).asset === item.asset)
        let pool = VideoWarmup(canPreload: { true }, powerAllowsPreloading: { true })
        pool.preparePreview(url, resolution: source.resolution)
        #expect(!pool.hasPlayer(for: url))
        manager.resumeIfVisible(player)
        #expect(player.rate == 0)
        preview.setVisible(true)
        preview.configure(.init(url: url, resolution: .zero, profile: false))
        #expect(item.preferredMaximumResolution == .zero)
        try await Task.sleep(for: .milliseconds(700))
        #expect(preview.player === player && player.currentItem === item)
        preview.setVisible(false)
        preview.configure(nil)
        #expect(preview.player == nil && player.currentItem == nil)
        #expect(manager.previewAsset(for: url, includingParked: true) == nil)
        preview.configure(source)
        preview.setVisible(true)
        preview.stop()
        try await Task.sleep(for: .milliseconds(150))
        #expect(preview.player == nil)
    }

    @MainActor @Test func feedPlayIconTracksPlaybackAndPlayerReuse() async throws {
        let url = try silentClip()
        defer { try? FileManager.default.removeItem(at: url) }
        let manager = VideoPlaybackManager()
        let preview = AVPlayer(url: url)
        let focus = AVPlayer()
        let indicator = FeedPlaybackIndicator()
        defer {
            indicator.reset()
            manager.deactivate(preview)
            manager.deactivate(focus)
        }

        func expectPlayback(_ expected: Bool) async throws {
            for _ in 0..<150 {
                if (preview.timeControlStatus == .playing) == expected && indicator.isPlaying == expected { return }
                try await Task.sleep(for: .milliseconds(20))
            }
            #expect((preview.timeControlStatus == .playing) == expected)
            #expect(indicator.isPlaying == expected)
        }

        indicator.watch(preview)
        #expect(!indicator.isPlaying)
        manager.activate(preview)
        try await expectPlayback(true)
        manager.makeCurrent(focus)
        try await expectPlayback(false)
        manager.deactivate(focus)
        try await expectPlayback(true)

        indicator.watch(focus)
        #expect(!indicator.isPlaying)
        indicator.watch(preview)
        #expect(indicator.isPlaying)
        preview.pause()
        indicator.reset()
        await Task.yield()
        #expect(!indicator.isPlaying)
    }

    @MainActor @Test func openingPreviewSharesOnlyMatchingActiveAsset() throws {
        let manager = VideoPlaybackManager()
        let url = try silentClip()
        defer { try? FileManager.default.removeItem(at: url) }
        let preview = manager.makeItem(for: url)
        preview.preferredForwardBufferDuration = 3
        let player = AVPlayer(playerItem: preview)
        // Keep the test offline and prevent the preview from playing.
        let focused = AVPlayer()
        manager.makeCurrent(focused)
        manager.activate(player, url: url)
        let detail = manager.makeItem(for: url)
        #expect(detail !== preview)
        #expect(detail.asset === preview.asset)
        #expect(detail.preferredForwardBufferDuration == 0)
        let other = url.appendingPathExtension("other")
        #expect(manager.makeItem(for: other).asset !== preview.asset)
        let replacement = AVPlayerItem(url: other)
        player.replaceCurrentItem(with: replacement)
        #expect(manager.previewAsset(for: url) == nil)
        manager.activate(player, url: other)
        #expect(manager.previewAsset(for: other) === replacement.asset)
        player.replaceCurrentItem(with: preview)
        manager.activate(player, url: url)
        #expect(manager.previewAsset(for: url) === preview.asset)
        manager.deactivate(player)
        #expect(manager.makeItem(for: url).asset !== preview.asset)
        manager.deactivate(focused)
    }

    @MainActor @Test func playbackDoesNotRequestCaptureBuffers() throws {
        let video = VideoPlayback()
        defer { video.unloadFlowVideo() }
        video.load(url: URL(fileURLWithPath: "/tmp/applesky-no-media.mp4"), autoplay: false)
        let item = try #require(video.player.currentItem)
        #expect(!item.outputs.contains { $0 is AVPlayerItemVideoOutput })
    }

    @MainActor @Test func friendActivityExpiresAndRespectsChanges() {
        let cache = FriendActivityCache()
        let now = ContinuousClock.now
        func key(_ likes: Int = 2, generation: Int = 1) -> FriendActivityCache.Key {
            .init(uri: "one", cid: "a", likes: likes, reposts: 0, generation: generation)
        }
        cache.record(key(), friends: [], now: now)
        #expect(cache.value(key(), now: now + .seconds(29))?.isEmpty == true)
        let friend = FriendEngagement(profile: ProfileViewBasic(did: "did:plc:m", handle: "m.test"), kind: .like)
        cache.record(key(), friends: [friend], now: now)
        #expect(cache.value(key(), now: now) == [friend])
        #expect(cache.value(key(3), now: now) == nil)
        #expect(cache.value(key(generation: 2), now: now) == nil)
        #expect(cache.value(key(), now: now + .seconds(30)) == nil)
        cache.record(key(), friends: [friend], now: now)
        cache.clear()
        #expect(cache.value(key(), now: now) == nil)
    }

    @MainActor @Test func switchingAppsKeepsTheReelClockAndPauseIntent() async throws {
        let url = try silentClip()
        defer { try? FileManager.default.removeItem(at: url) }
        let video = VideoPlayback(activateAudio: {})
        defer { video.unloadFlowVideo() }
        video.suspendReel()
        #expect(!video.hasAllocatedPlayer)
        video.load(url: url, autoplay: true, reelCaptions: true)
        let item = try #require(video.player.currentItem)
        for _ in 0..<100 where video.duration == 0 {
            try await Task.sleep(for: .milliseconds(20))
        }
        try #require(video.duration > 0)
        video.beginScrub()
        video.scrub(to: 2)
        video.suspendReel()
        #expect(!video.scrubbing && !video.playing && !video.pausedByUser)
        #expect(video.fraction > 0 && video.fraction < 1)
        video.load(url: url, autoplay: true, reelCaptions: true)
        #expect(video.player.currentItem === item)
        #expect(video.playing)
        video.pause()
        let progress = video.fraction
        video.suspendReel()
        video.load(url: url, autoplay: true, reelCaptions: true)
        #expect(!video.playing && video.pausedByUser)
        #expect(video.fraction == progress)
        video.unloadFlowVideo()
        #expect(!video.hasAllocatedPlayer && video.fraction == progress)
    }

    @Test func friendActivitySkipsOnlyKnownEmptyPages() {
        #expect(!FriendEngagements.needsPage(count: 0))
        #expect(FriendEngagements.needsPage(count: nil))
        #expect(FriendEngagements.needsPage(count: 1))
    }

    @Test func controlsTrackTheCommentsSheetAndClampToThePage() {
        func height(_ y: CGFloat?) -> CGFloat {
            ReelLayout.mediaHeight(sheetTop: y, topInset: 48, initial: 300, height: 844)
        }
        #expect(height(nil) == 300)
        #expect(height(348) == 300)
        #expect(height(520) == 472)
        #expect(height(765) == 717)
        #expect(height(960) == 796)
        #expect(height(12) == 0)
    }

    @MainActor @Test func volumeOnlyUnmutesTheCurrentPlayingVideo() throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let preference = VideoMute(defaults: defaults)
        preference.muted = true
        let first = VideoPlayback(preference: preference, activateAudio: {})
        let second = VideoPlayback(preference: preference, activateAudio: {})
        defer { first.teardown(); second.teardown() }
        first.play()
        first.pause()
        first.volumeChanged()
        #expect(first.muted)
        first.play()
        second.play()
        first.volumeChanged()
        #expect(first.muted && preference.muted)
        second.volumeChanged()
        #expect(!second.muted && !second.player.isMuted && !preference.muted)
    }

    @Test func videoPinchFollowsTheFingersAndStaysInsideThePicture() {
        let size = CGSize(width: 400, height: 800)
        let start = CGPoint(x: 120, y: 300)
        let moved = CGPoint(x: 140, y: 330)
        let zoom = MediaZoom().pinched(by: 2, from: start, to: moved, in: size, aspect: 0.5)
        #expect(zoom.scale == 2)
        #expect(zoom.offset == CGSize(width: 100, height: 130))
        let limit = zoom.panned(by: CGSize(width: 1000, height: -1000), in: size, aspect: 0.5)
        #expect(limit.offset == CGSize(width: 200, height: -400))
        #expect(zoom.pinched(by: 10, from: start, to: moved, in: size, aspect: 0.5).scale == 4)
        #expect(limit.pinched(by: 0.3, from: start, to: moved, in: size, aspect: 0.5) == MediaZoom())
    }

    @Test func zoomKeepsLongDragsUntilResetEvenAtThePictureEdge() {
        let size = CGSize(width: 390, height: 844)
        var zoom = MediaZoom()
        #expect(!zoom.ownsDrag(pinching: false))
        #expect(zoom.ownsDrag(pinching: true))
        let center = CGPoint(x: 195, y: 422)
        zoom = zoom.pinched(by: 3, from: center, to: center, in: size, aspect: 1)
        let flick = CGSize(width: -900, height: 600)
        zoom = zoom.panned(by: flick, in: size, aspect: 1)
        #expect(zoom.offset == CGSize(width: -390, height: 163))
        #expect(zoom.ownsDrag(pinching: false))
        #expect(!MediaSwipe.photoCanDrag(flick, count: 1, zoomed: zoom.ownsDrag(pinching: false)))
        let back = zoom.panned(by: CGSize(width: 30, height: -40), in: size, aspect: 1)
        #expect(back.offset == CGSize(width: -360, height: 123))
        let reset = back.pinched(by: 0.2, from: center, to: center, in: size, aspect: 1)
        #expect(!reset.ownsDrag(pinching: false))
        #expect(reset.offset == .zero)
        #expect(MediaSwipe.photoCanDrag(flick, count: 1, zoomed: reset.ownsDrag(pinching: false)))
    }

    @Test func liftedFeedPicturesCanReachCroppedEdgesWithoutGettingLost() {
        let window = CGRect(x: 0, y: 0, width: 400, height: 800)
        let frame = CGRect(x: -900, y: 900, width: 600, height: 600)
        let wide = CGSize(width: 800, height: 400)
        let fill = FeedZoom.constrained(frame, in: window, image: wide, fit: false)
        #expect(fill == CGRect(x: -500, y: 200, width: 600, height: 600))
        let fit = FeedZoom.constrained(frame, in: window, image: wide, fit: true)
        #expect(fit == CGRect(x: -200, y: 350, width: 600, height: 600))
        let thumb = CGRect(x: 780, y: -80, width: 200, height: 160)
        #expect(FeedZoom.constrained(thumb, in: window, image: nil, fit: false).origin == CGPoint(x: 200, y: 0))
    }

    @Test func videoPanCannotPullLetterboxingIntoView() {
        let drag = CGSize(width: 999, height: 999)
        let portrait = CGSize(width: 400, height: 800)
        let landscape = CGSize(width: 800, height: 400)
        let zoom = MediaZoom(scale: 2)
        #expect(zoom.panned(by: drag, in: portrait, aspect: 2).offset == CGSize(width: 200, height: 0))
        #expect(zoom.panned(by: drag, in: landscape, aspect: 0.5).offset == CGSize(width: 0, height: 200))
        #expect(MediaZoom().panned(by: drag, in: portrait, aspect: 0.5) == MediaZoom())
    }

    @Test func reelAutoplayIsIndependentOfFullscreenPreference() {
        for enabled in [false, true] {
            #expect(VideoContext.reel.autoplay(preference: enabled))
            #expect(!VideoContext.reel.showsAutoplay)
            #expect(VideoContext.fullscreen.autoplay(preference: enabled) == enabled)
            #expect(VideoContext.fullscreen.showsAutoplay)
            #expect(!VideoContext.inline.showsAutoplay)
        }
    }

    @Test func videoOnlyAdvancesWithAutoScrollAndASource() {
        for autoplay in [false, true] {
            let stationary: VideoEndBehavior = autoplay ? .replay : .stop
            #expect(VideoEndBehavior.resolve(autoplay: autoplay, autoscroll: false, hasNextSource: true) == stationary)
            #expect(VideoEndBehavior.resolve(autoplay: autoplay, autoscroll: true, hasNextSource: false) == stationary)
            #expect(VideoEndBehavior.resolve(autoplay: autoplay, autoscroll: true, hasNextSource: true) == .advance)
        }
    }

    @MainActor @Test func playRestoresSoundAndRespectsSavedMute() throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let preference = VideoMute(defaults: defaults)
        var activations = 0
        let video = VideoPlayback(preference: preference, activateAudio: { activations += 1 })
        defer { video.teardown() }
        #expect(!preference.muted)
        video.play()
        #expect(!video.player.isMuted && activations == 1)
        video.toggleMuted()
        #expect(video.player.isMuted && VideoMute(defaults: defaults).muted)
        video.pause()
        video.play()
        #expect(video.player.isMuted && activations == 1)
        video.toggleMuted()
        #expect(!video.player.isMuted && activations == 2)
        let restored = VideoPlayback(preference: VideoMute(defaults: defaults), activateAudio: { activations += 1 })
        defer { restored.teardown() }
        restored.play()
        #expect(!restored.player.isMuted && activations == 3)
        video.setMuted(true)
        video.setMuted(false)
        #expect(activations == 3)
    }

    @MainActor @Test func loadingAudibleReelsKeepsAudioUntilMute() throws {
        let url = try silentClip()
        defer { try? FileManager.default.removeItem(at: url) }
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let preference = VideoMute(defaults: defaults)
        var events = [String]()
        func page() -> VideoPlayback {
            VideoPlayback(preference: preference, activateAudio: { events.append("on") },
                          deactivateAudio: { events.append("off") })
        }
        let first = page(), second = page(), third = page()
        defer { first.teardown(); second.teardown(); third.teardown() }
        first.load(url: url, autoplay: true, reelCaptions: true)
        second.load(url: url, autoplay: true, reelCaptions: true)
        first.unloadFlowVideo()
        second.unloadFlowVideo(reelScope: UUID())
        third.load(url: url, autoplay: true, reelCaptions: true)
        #expect(events == ["on"])
        #expect(!third.player.isMuted)
        third.toggleMuted()
        #expect(events == ["on", "off"])
    }

    @MainActor @Test func reelAudioSurvivesEitherPageOrderAndReleasesOnExit() async throws {
        let manager = VideoPlaybackManager()
        var transitions = [String]()
        func start(_ player: AVPlayer) throws {
            manager.makeCurrent(player, audibleReel: true)
            try manager.acquireAudio(for: player, activate: { transitions.append("on") },
                                     deactivate: { transitions.append("off") })
        }
        let first = AVPlayer(), second = AVPlayer()
        try start(first)
        for index in 0..<100 {
            let old = index.isMultiple(of: 2) ? first : second
            let next = index.isMultiple(of: 2) ? second : first
            if index.isMultiple(of: 2) { manager.deactivate(old, leavingReel: true) }
            if index == 0 { try await Task.sleep(for: .milliseconds(10)) }
            try start(next)
            manager.deactivate(old, leavingReel: true)
            #expect(manager.isCurrent(next) && old.isMuted)
        }
        try await Task.sleep(for: .milliseconds(180))
        #expect(transitions == ["on"])
        manager.deactivate(first, leavingReel: true)
        // Both the release task and this test resume on the main actor. A
        // busy runner can resume the test first even after both timers fire.
        let deadline = ContinuousClock.now + .seconds(2)
        while transitions.count == 1 && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(transitions == ["on", "off"])
        try start(second)
        manager.deactivate(second, leavingReel: true)
        manager.makeCurrent(first) // muted destination
        #expect(transitions == ["on", "off", "on", "off"])
        manager.deactivate(first)
    }

    @MainActor @Test func automaticReelAdvanceCanTransferAudioBeforeTimeout() async throws {
        let url = try silentClip()
        defer { try? FileManager.default.removeItem(at: url) }
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let preference = VideoMute(defaults: defaults)
        var events = [String]()
        func page() -> VideoPlayback {
            VideoPlayback(preference: preference, activateAudio: { events.append("on") },
                          deactivateAudio: { events.append("off") })
        }
        let first = page(), second = page()
        defer { first.teardown(); second.teardown() }
        first.endBehavior = .advance
        first.load(url: url, autoplay: true, reelCaptions: true)
        let item = try #require(first.player.currentItem)
        NotificationCenter.default.post(name: AVPlayerItem.didPlayToEndTimeNotification, object: item)
        for _ in 0..<100 where first.completions == 0 { await Task.yield() }
        #expect(first.completions == 1)
        second.load(url: url, autoplay: true, reelCaptions: true)
        try await Task.sleep(for: .milliseconds(180))
        #expect(events == ["on"])
        second.pause()
        #expect(events == ["on", "off"])
    }

    @MainActor @Test func audiblePlaybackReleasesAudioOnMutePauseAndExit() throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let preference = VideoMute(defaults: defaults)
        var events: [String] = []
        let video = VideoPlayback(preference: preference, activateAudio: { events.append("activate") },
                                  deactivateAudio: { events.append("release") })
        defer { video.teardown() }

        preference.muted = true
        video.play()
        #expect(events.isEmpty)
        video.toggleMuted()
        video.play()
        #expect(events == ["activate"])
        video.toggleMuted()
        #expect(events == ["activate", "release"] && video.player.isMuted)
        video.toggleMuted()
        video.pause()
        #expect(events == ["activate", "release", "activate", "release"])
        video.play()
        video.teardown()
        #expect(events == ["activate", "release", "activate", "release", "activate", "release"])
    }

    @MainActor @Test func activationFailureCanBeRetriedAndResumeRespectsPause() throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let preference = VideoMute(defaults: defaults)
        var attempts = 0
        let video = VideoPlayback(preference: preference, activateAudio: {
            attempts += 1
            if attempts == 1 { throw CocoaError(.featureUnsupported) }
        })
        defer { video.teardown() }
        video.setMuted(true)
        video.setMuted(false)
        #expect(!video.hasAllocatedPlayer && attempts == 0)
        video.play()
        #expect(video.muted && video.player.isMuted && !preference.muted)
        video.toggleMuted()
        #expect(!video.muted && !video.player.isMuted && attempts == 2)
        let began = AVAudioSession.InterruptionType.began.rawValue
        let ended = AVAudioSession.InterruptionType.ended.rawValue
        let resume = AVAudioSession.InterruptionOptions.shouldResume.rawValue
        video.handleInterruption(type: began, options: 0)
        #expect(!video.playing)
        video.handleInterruption(type: ended, options: resume)
        #expect(video.playing && attempts == 3)
        video.handleInterruption(type: began, options: 0)
        video.pause()
        video.handleInterruption(type: ended, options: resume)
        #expect(!video.playing && attempts == 3)
        video.play()
        video.handleInterruption(type: began, options: 0)
        video.handleInterruption(type: ended, options: 0)
        #expect(!video.playing && attempts == 4)
    }

    @MainActor @Test func firstReelHandsOffItsPausedItemWithoutTakingHomeAudio() throws {
        let url = try silentClip()
        defer { try? FileManager.default.removeItem(at: url) }
        var audioActivations = 0
        let video = VideoPlayback { audioActivations += 1 }
        defer { video.unloadFlowVideo() }
        video.prepareFirstFrame(url: url)
        let player = video.player
        let prepared = try #require(player.currentItem)
        #expect(player.isMuted && player.rate == 0)
        #expect(!video.playing && audioActivations == 0)
        #expect(!VideoPlaybackManager.shared.isCurrent(player))
        #expect(prepared.preferredForwardBufferDuration == 1)
        #expect(prepared.outputs.isEmpty)
        video.load(url: url, autoplay: true, reelCaptions: false)
        video.load(url: url, autoplay: true, reelCaptions: false)
        #expect(prepared.outputs.filter { $0 is AVPlayerItemVideoOutput }.count == 1)
        #expect(video.player === player)
        #expect(player.currentItem === prepared)
        #expect(prepared.preferredForwardBufferDuration == 0)
        #expect(video.playing)
        video.unloadFlowVideo()
        #expect(!video.hasAllocatedPlayer && player.currentItem == nil)
        #expect(prepared.outputs.isEmpty)
    }

    @MainActor @Test func pausedReelCapturesCreditedFrameOnlyForBoundPost() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".mp4")
        defer { try? FileManager.default.removeItem(at: url) }
        try await Self.writeWhiteClip(to: url)
        let post = PostView(uri: "at://one", cid: "one",
                            author: ProfileViewBasic(did: "did:plc:artist", handle: "artist.example"),
                            record: PostRecord(text: ""))
        let video = VideoPlayback()
        defer { video.unloadFlowVideo() }
        video.load(url: url, autoplay: false, post: post, reelCaptions: true)
        let active = ActiveVideo()
        active.bind(video, url: url, post: post)
        let frame = try await active.creditedFrame(for: post)
        let cg = try #require(frame.cgImage)
        #expect(cg.width == 320 && cg.height == 180)
        let context = try #require(CGContext(data: nil, width: 320, height: 180, bitsPerComponent: 8,
            bytesPerRow: 320, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue))
        context.draw(cg, in: CGRect(x: 0, y: 0, width: 320, height: 180))
        let pixels = try #require(context.data).assumingMemoryBound(to: UInt8.self)
        // A clean white picture, with a dark credit strip in the bottom left.
        #expect(pixels[90 * 320 + 160] > 230)
        #expect((150..<179).contains { row in pixels[row * 320 + 25] < 180 })
        var other = post
        other.uri = "at://other"
        do {
            _ = try await active.creditedFrame(for: other)
            Issue.record("Saved a different reel’s frame")
        } catch MediaSave.SaveError.noImage {}
    }

    private static func writeWhiteClip(to url: URL) async throws {
        let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: 320, AVVideoHeightKey: 180
        ])
        let receiver = writer.inputPixelBufferReceiver(for: input, pixelBufferAttributes: nil)
        try writer.start()
        writer.startSession(atSourceTime: .zero)
        var buffer = try CVMutablePixelBuffer(.init(pixelFormatType: .init(rawValue: kCVPixelFormatType_32BGRA),
                                                     size: .init(width: 320, height: 180)))
        buffer.accessUnsafeMutableRawPlaneBytes { planes in
            _ = planes[0].bytes.initializeMemory(as: UInt8.self, repeating: 255)
        }
        try await receiver.append(CVReadOnlyPixelBuffer(buffer), with: .zero)
        receiver.finish()
        writer.endSession(atSourceTime: CMTime(value: 1, timescale: 1))
        await writer.finishWriting()
        if let error = writer.error { throw error }
    }

    @MainActor @Test func flowBarCanStayMountedWithoutLoadingAnOffscreenPlayer() {
        let video = VideoPlayback()
        video.toggleCaptions()
        #expect(!video.hasCaptions && !video.captionsOn)
        #expect(!video.hasAllocatedPlayer)
        video.unloadFlowVideo()
        #expect(!video.hasAllocatedPlayer)
        let player = video.player
        video.pause()
        video.setSpeed(1.5)
        video.unloadFlowVideo()
        #expect(!video.hasAllocatedPlayer)
        #expect(video.pausedByUser)
        #expect(video.speed == 1.5)
        #expect(video.player !== player)
        video.unloadFlowVideo()
    }

    @Test func onlyAnUnobstructedInlineVideoTapOpensFullscreen() {
        let tap = PostVideoTap(target: .inlinePicture, scrubbing: false, boosting: false, blocked: false)
        #expect(tap.opensFullscreen)
        for target in [PostVideoTap.Target.controls, .fullscreenPicture, .outside] {
            var other = tap
            other.target = target
            #expect(!other.opensFullscreen)
        }
        var scrub = tap, boost = tap, hidden = tap
        scrub.scrubbing = true
        boost.boosting = true
        hidden.blocked = true
        #expect(!scrub.opensFullscreen)
        #expect(!boost.opensFullscreen)
        #expect(!hidden.opensFullscreen)
    }

    @Test func diagonalsStayInFlowUnlessTheSwipeIsClearlyHorizontal() {
        for direction in [-1.0, 1.0] {
            #expect(FlowPaging.reservesVerticalSwipe(x: 30, y: direction * 140))
            #expect(FlowPaging.reservesVerticalSwipe(x: 120, y: direction * 100))
            #expect(!FlowPaging.reservesVerticalSwipe(x: direction * 160, y: 40))
        }
        #expect(!FlowPaging.reservesVerticalSwipe(x: 0, y: 0))
    }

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
            #expect(action(-100, 9, hasSource: hasSource) == .exit)
            #expect(action(4, -10, hasSource: hasSource) == nil)
            #expect(action(85, 85, hasSource: hasSource) == nil)
        }
        #expect(VideoSwipe.action(translation: CGSize(width: 30, height: 0),
                                  predicted: CGSize(width: 180, height: 0), hasNextSource: true) == .exit)
    }

    @Test func leftFlickClosesStandaloneFullscreen() {
        let left = CGSize(width: -30, height: 3)
        let flick = CGSize(width: -180, height: 20)
        #expect(VideoSwipe.action(translation: left, predicted: flick, hasNextSource: true) == .exit)
        #expect(VideoSwipe.action(translation: left, predicted: CGSize(width: 180, height: 0),
                                  hasNextSource: false) == nil)
        #expect(VideoSwipe.direction(CGSize(width: 0, height: -25), hasNextSource: true) == .next)
        #expect(VideoSwipe.direction(CGSize(width: 0, height: -25), hasNextSource: false) == .exit)
    }

    @Test func flowShortSwipesAdvanceOnePostAndRespectFeedEdges() {
        func land(_ start: CGFloat, _ proposed: CGFloat) -> CGFloat? {
            FlowPaging.destination(start: start, proposed: proposed, height: 850, contentHeight: 3400)
        }
        #expect(land(0, 85) == 850)
        #expect(land(850, 937) == 1700)
        #expect(land(1700, 1590) == 850)
        #expect(land(850, 3300) == 1700)
        #expect(land(850, 864) == nil)
        #expect(land(0, -130) == 0)
        #expect(land(2550, 2700) == 2550)
        #expect(FlowPaging.destination(start: 0, proposed: 100, height: 0, contentHeight: 3400) == nil)
    }

    @Test func flowAdvanceStaysWithItsSourceAfterLoadingMore() {
        let author = ProfileViewBasic(did: "did:plc:a", handle: "author.test")
        let rows = ["one", "two", "three"].map {
            FeedViewPost(post: PostView(uri: $0, cid: $0, author: author))
        }
        let page = Array(rows.prefix(2))
        let source = rows[1].id
        var positions = FeedPositions(page)
        #expect(FlowPaging.nextID(after: source, in: page, positions: positions) == nil)
        positions.append([rows[2]], startingAt: 2)
        #expect(FlowPaging.nextID(after: source, in: rows, positions: positions) == rows[2].id)
        let changed = [rows[0], rows[2], rows[1]]
        #expect(FlowPaging.nextID(after: source, in: changed, positions: positions) == nil)
        #expect(FlowPaging.nextID(after: source, in: [], positions: positions) == nil)
        #expect(FlowPaging.nextID(after: source, in: rows, positions: FeedPositions([])) == nil)
    }

    @Test func zoomAndGalleryPagingKeepTheirDrags() {
        let side = CGSize(width: -145, height: 12)
        let up = CGSize(width: 4, height: -158)
        #expect(MediaSwipe.photoCanDrag(side, count: 1, zoomed: false))
        #expect(!MediaSwipe.photoCanDrag(side, count: 3, zoomed: false))
        #expect(MediaSwipe.photoCanDrag(up, count: 3, zoomed: false))
        #expect(!MediaSwipe.photoCanDrag(up, count: 1, zoomed: true))
        #expect(!MediaSwipe.photoCanDrag(side, count: 1, zoomed: true))
        #expect(MediaSwipe.closesPhoto(up, predicted: .zero))
        let pull = CGSize(width: 0, height: -35)
        #expect(!MediaSwipe.closesPhoto(pull, predicted: CGSize(width: 0, height: 260)))
        #expect(MediaSwipe.closesPhoto(pull, predicted: CGSize(width: 0, height: -260)))
    }

    @MainActor @Test func pictureContinuesAlongDragAndBackgroundFadesInPlace() {
        for (x, y) in [(0, -140), (0, 140), (-140, 0), (140, 0), (-84, -112)] {
            let motion = MediaDismissal()
            let delta = CGSize(width: x, height: y)
            motion.track(delta)
            #expect(motion.offset == delta)
            #expect(motion.backdropOpacity == 0.5)
            motion.close(along: delta)
            let end = motion.offset
            #expect(abs(end.width * delta.height - end.height * delta.width) < 0.001)
            #expect(end.width * delta.width + end.height * delta.height > 140 * 140)
            #expect(motion.backdropOpacity == 0)
            #expect(motion.controlsOpacity == 0)
            motion.cancel()
            #expect(motion.offset == end)
        }
    }

    @MainActor @Test func cancelledSwipeRestoresPictureAndReduceMotionSkipsThrow() {
        let motion = MediaDismissal()
        let drag = CGSize(width: -144, height: 0)
        motion.track(drag)
        motion.cancel()
        #expect(motion.offset == .zero)
        #expect(motion.backdropOpacity == 1)
        #expect(motion.controlsOpacity == 1)
        #expect(motion.scale == 1)
        motion.reduceMotion = true
        motion.track(drag)
        motion.close(along: drag)
        #expect(motion.offset == drag)
        #expect(motion.scale == 1)
        #expect(motion.backdropOpacity == 0)
    }

    @Test func previewResolutionCoversCardPixelsInBothOrientations() {
        #expect(PreviewResolution.maximum(width: 180, scale: 3, aspect: 16.0 / 9) == CGSize(width: 640, height: 360))
        #expect(PreviewResolution.maximum(width: 180, scale: 3, aspect: 9.0 / 16) == CGSize(width: 540, height: 960))
        #expect(PreviewResolution.maximum(width: 0, scale: 2, aspect: 1) == .zero)
        #expect(PreviewResolution.maximum(width: 320, scale: 2, aspect: .nan) == .zero)
        #expect(PreviewResolution.maximum(width: 768, scale: 3, aspect: 1) == .zero)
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
                    row("reveal", clip, sensitive: true), row("next", clip),
                    row("earlier", clip), row("last", clip)]
        let positions = FeedPositions(rows)
        let profile = rows.map(ProfileRowData.init)
        func next(_ uri: String, allowSensitive: Bool = false) -> String? {
            guard let index = positions.byURI[uri] else { return nil }
            return ProfileVideoSelection.next(after: index, in: profile.lazy.map(\.item),
                                              firstByURI: positions.byURI, allowSensitive: allowSensitive,
                                              isHidden: { $0 == "hidden" })?.uri
        }
        for (index, row) in rows.enumerated() where positions.byURI[row.post.uri] == index {
            for allow in [false, true] {
                let found = ProfileVideoSelection.next(after: index, in: rows, firstByURI: positions.byURI,
                    allowSensitive: allow, isHidden: { $0 == "hidden" })
                #expect(found?.uri == next(row.post.uri, allowSensitive: allow))
            }
        }
        #expect(next("current") == "next")
        #expect(next("current", allowSensitive: true) == "reveal")
        #expect(next("next") == "last")
        #expect(next("last") == nil)
        #expect(next("elsewhere") == nil)
    }
}
