import Testing
import Foundation
import UIKit
import CoreGraphics
@testable import AppleSky

/// Unit tests for the pure logic added alongside the AT Protocol work: link parsing, upload
/// encoding, gate records, and the small helpers the UI leans on. Everything here is
/// deterministic and offline — anything that needs the network belongs in the smoke suite.

// MARK: - Deep links

struct BskyLinkTests {

    @Test func pastedPostOpensWithoutKeywordSearch() throws {
        let web = "https://bsky.app/profile/esa.int/post/3mwqpuuiqsk2c"
        let pasted = " \n\(web)?ref_src=share#top\n"
        for sort in PostSearchSort.allCases {
            let filter = SearchFilter.bluesky(sort)
            let url = try #require(filter.postLink(for: pasted))
            #expect(url.absoluteString == web)
            #expect(BskyLink.target(for: url) == .needsResolve(actor: "esa.int", collection: "app.bsky.feed.post", rkey: "3mwqpuuiqsk2c"))
            #expect(filter.remoteRequest(for: pasted) == nil)
        }
        #expect(SearchFilter.history.postLink(for: pasted) == nil)
        for scope in CollectionScope.allCases {
            #expect(SearchFilter.collection(scope).postLink(for: pasted) == nil)
        }
    }

    @Test func pastedRecordURIAndBareLink() {
        let did = "did:plc:yqfmy2p54vqgekrcz5zzykhl"
        let web = "bsky.app/profile/\(did)/post/3mwqpuuiqsk2c"
        #expect(BskyLink.postURL(in: web + "/")?.absoluteString == "https://" + web)
        #expect(BskyLink.postURL(in: "at://\(did)/app.bsky.feed.post/3mwqpuuiqsk2c")?.absoluteString == "https://" + web)
    }

    @Test func unrelatedURLsAndMixedTextStaySearchable() {
        let filter = SearchFilter.bluesky(.top)
        for query in ["https://bsky.app.evil.test/profile/esa.int/post/abc", "https://bsky.app/profile/esa.int",
                      "https://bsky.app/profile/esa.int/post/", "see https://bsky.app/profile/esa.int/post/abc",
                      "https://bsky.app/profile/esa.int/post/abc/other", "https://bsky.app/profile/esa.int/post/a%2Fb",
                      "https://bsky.app/profile/esa.int/feed/abc", "fox sketch"] {
            #expect(filter.postLink(for: query) == nil)
            #expect(filter.remoteRequest(for: query)?.query == query)
        }
    }

    @Test func safariAndLiveContainerOpenTheSameDestination() throws {
        for path in ["profile/esa.int/post/3mwqpuuiqsk2c", "profile/esa.int", "profile/esa.int/feed/abc",
                     "profile/esa.int/lists/abc", "hashtag/pixel%20art", "start/esa.int/abc"] {
            let web = try #require(BskyLink.target(for: URL(string: "https://bsky.app/\(path)")!))
            let shortcut = URL(string: "applesky://bsky/\(path)")!
            #expect(BskyLink.target(for: shortcut) == web)
        }
        #expect(!BskyLink.handles(URL(string: "applesky://bsky/settings")!))
        #expect(!BskyLink.handles(URL(string: "applesky://bsky/https://unrelated.test")!))
    }

    @Test func webProfileURL() {
        #expect(BskyLink.target(for: URL(string: "https://bsky.app/profile/alice.bsky.social")!)
                == .ready(.profile(actor: "alice.bsky.social")))
    }

    @Test func webPostURLNeedsHandleResolution() {
        let target = BskyLink.target(for: URL(string: "https://bsky.app/profile/alice.bsky.social/post/3kabc")!)
        #expect(target == .needsResolve(actor: "alice.bsky.social",
                                        collection: "app.bsky.feed.post", rkey: "3kabc"))
    }

    @Test func hashtagURL() {
        #expect(BskyLink.target(for: URL(string: "https://bsky.app/hashtag/art")!) == .ready(.tag("art")))
    }

    @Test func percentEncodedHashtagIsDecoded() {
        #expect(BskyLink.target(for: URL(string: "https://bsky.app/hashtag/pixel%20art")!)
                == .ready(.tag("pixel art")))
    }

    @Test func starterPackShareURL() {
        #expect(BskyLink.target(for: URL(string: "https://bsky.app/start/alice.bsky.social/3kxyz")!)
                == .needsResolve(actor: "alice.bsky.social",
                                 collection: "app.bsky.graph.starterpack", rkey: "3kxyz"))
    }

    /// An at:// URI can't be a `URL` at all — a DID's colons are illegal in an authority — so
    /// iOS can never deliver one, and `applesky://open?uri=` exists precisely to carry it.
    /// If Foundation ever starts accepting these, this test fails and the scheme is worth
    /// registering again.
    @Test func atUriCannotBeExpressedAsAURL() {
        #expect(URL(string: "at://did:plc:abc123/app.bsky.feed.post/3kdef") == nil)
    }

    @Test func customSchemeCarriesAnArbitraryRecord() {
        let encoded = "at%3A%2F%2Fdid%3Aplc%3Aabc%2Fapp.bsky.graph.list%2F3klist"
        #expect(BskyLink.target(for: URL(string: "applesky://open?uri=\(encoded)")!)
                == .needsResolve(actor: "did:plc:abc", collection: "app.bsky.graph.list", rkey: "3klist"))
    }

    @Test func unrelatedHostsAreNotClaimed() {
        #expect(BskyLink.target(for: URL(string: "https://example.com/profile/alice")!) == nil)
        #expect(BskyLink.handles(URL(string: "https://example.com")!) == false)
    }

    @Test func collectionsMapToTheirScreens() {
        #expect(BskyLink.destination(did: "did:plc:a", collection: "app.bsky.feed.post", rkey: "r")
                == .post(uri: "at://did:plc:a/app.bsky.feed.post/r"))
        #expect(BskyLink.destination(did: "did:plc:a", collection: "app.bsky.graph.list", rkey: "r")
                == .list(uri: "at://did:plc:a/app.bsky.graph.list/r"))
        #expect(BskyLink.destination(did: "did:plc:a", collection: "app.purplesky.collection", rkey: "r")
                == .board(did: "did:plc:a", rkey: "r"))
        #expect(BskyLink.destination(did: "did:plc:a", collection: "app.bsky.feed.like", rkey: "r") == nil)
    }
}

// MARK: - Upload encoding

struct UploadEncoderTests {

    /// A noisy image, because a flat colour compresses to nothing and would pass trivially.
    ///
    /// Built straight from a `CGContext` rather than `UIGraphicsImageRenderer`: swift-testing
    /// runs these in parallel off the main thread, where the UIKit renderer isn't safe.
    private func noisyImage(side: Int) throws -> Data {
        let bytesPerRow = side * 4
        var pixels = [UInt8](repeating: 0, count: bytesPerRow * side)
        var seed: UInt64 = 0x9E3779B97F4A7C15
        for i in stride(from: 0, to: pixels.count, by: 4) {
            // Cheap deterministic noise — real entropy so JPEG can't collapse it.
            seed = seed &* 6364136223846793005 &+ 1442695040888963407
            pixels[i] = UInt8(truncatingIfNeeded: seed >> 16)
            pixels[i + 1] = UInt8(truncatingIfNeeded: seed >> 24)
            pixels[i + 2] = UInt8(truncatingIfNeeded: seed >> 32)
            pixels[i + 3] = 255
        }
        let context = try #require(CGContext(
            data: &pixels, width: side, height: side, bitsPerComponent: 8,
            bytesPerRow: bytesPerRow, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        let cgImage = try #require(context.makeImage())
        return try #require(UIImage(cgImage: cgImage).jpegData(compressionQuality: 1))
    }

    @Test func encodesUnderTheBlobLimit() throws {
        let encoded = try #require(UploadEncoder.image(from: try noisyImage(side: 3000)))
        #expect(encoded.data.count <= UploadEncoder.maxImageBytes)
        #expect(encoded.mimeType == "image/jpeg")
    }

    @Test func reportsPixelSizeForAspectRatio() throws {
        let encoded = try #require(UploadEncoder.image(from: try noisyImage(side: 600)))
        #expect(encoded.pixelSize.width > 0)
        #expect(encoded.pixelSize.height > 0)
    }

    @Test func neverUpscalesASmallImage() throws {
        let encoded = try #require(UploadEncoder.image(from: try noisyImage(side: 200)))
        #expect(encoded.pixelSize.width <= 200)
    }

    @Test func rejectsDataThatIsNotAnImage() {
        #expect(UploadEncoder.image(from: Data("not an image".utf8)) == nil)
    }

    /// The ceiling the lexicon actually specifies, with headroom — a regression here means
    /// posts with photos start failing on the server.
    @Test func blobCeilingMatchesTheLexicon() {
        #expect(UploadEncoder.maxImageBytes <= 2_000_000)
        #expect(UploadEncoder.maxVideoBytes <= 300_000_000)
    }
}

// MARK: - Reply gates

struct ReplyGateTests {

    @Test func defaultGateIsOpenToEveryone() {
        let gate = ReplyGate()
        #expect(gate.everybody)
        #expect(gate.allowRules.isEmpty)
        #expect(gate.summary == "Everybody")
    }

    @Test func absentRecordDecodesAsEverybody() {
        #expect(ReplyGate(record: nil).everybody)
    }

    /// An empty `allow` array means nobody, which is a different thing from no record at all.
    @Test func emptyAllowListMeansNobody() {
        let gate = ReplyGate(record: .object(["allow": .array([])]))
        #expect(gate.everybody == false)
        #expect(gate.nobody)
        #expect(gate.summary == "Nobody")
    }

    @Test func decodesEachRuleType() {
        let record: JSONValue = .object(["allow": .array([
            .object(["$type": .string("app.bsky.feed.threadgate#mentionRule")]),
            .object(["$type": .string("app.bsky.feed.threadgate#followingRule")]),
            .object(["$type": .string("app.bsky.feed.threadgate#followerRule")]),
            .object(["$type": .string("app.bsky.feed.threadgate#listRule"),
                     "list": .string("at://did:plc:a/app.bsky.graph.list/r")]),
        ])])
        let gate = ReplyGate(record: record)
        #expect(gate.mentioned && gate.following && gate.followers)
        #expect(gate.lists == ["at://did:plc:a/app.bsky.graph.list/r"])
        #expect(gate.everybody == false)
    }

    @Test func rulesRoundTripThroughEncodeAndDecode() {
        var gate = ReplyGate()
        gate.everybody = false
        gate.mentioned = true
        gate.lists = ["at://did:plc:a/app.bsky.graph.list/r"]

        let decoded = ReplyGate(record: .object(["allow": .array(gate.allowRules)]))
        #expect(decoded.mentioned)
        #expect(decoded.following == false)
        #expect(decoded.lists == gate.lists)
    }
}

// MARK: - Media detection

struct PostMediaTests {

    /// GIF CDNs hang sizing on the query string, which a plain `hasSuffix(".gif")` misses.
    @Test func gifWithQueryParametersIsStillAGif() {
        #expect(PostMedia.isGifExternal("https://media.example.com/abc/cat.gif?hh=280&ww=498"))
    }

    @Test func plainGifIsAGif() {
        #expect(PostMedia.isGifExternal("https://example.com/cat.GIF"))
    }

    @Test func ordinaryArticleLinkIsNotAGif() {
        #expect(PostMedia.isGifExternal("https://example.com/posts/gif-history") == false)
    }
}

// MARK: - Post links

struct PostLinksTests {

    @Test func stripsTrackingQueryAndWww() throws {
        let raw = try #require(URL(string: "http://www.example.com/story?utm_source=x&fbclid=1&id=9"))
        let canonical = PostLinks.canonical(raw)
        #expect(canonical.scheme == "https")
        #expect(canonical.host == "example.com")
        #expect(canonical.query == "id=9")
    }

    @Test func reverseSearchBuildsLensURL() throws {
        let image = try #require(URL(string: "https://cdn.bsky.app/img/feed_fullsize/plain/did:plc:x/bafy"))
        let destinations = PostLinks.reverseSearchDestinations(for: image)
        #expect(destinations.contains(where: { $0.title == "Google Lens" }))
        #expect(destinations.first(where: { $0.title == "TinEye" })?.url.absoluteString.contains("tineye.com") == true)
    }
}

// MARK: - Post language

struct PostLanguageTests {

    @Test func alwaysProducesAtLeastOneTag() {
        #expect(PostLanguages.current.isEmpty == false)
    }

    @Test func tagsAreBareLanguageCodes() {
        // "en-GB" would be rejected as a langs entry by strict consumers.
        for code in PostLanguages.current {
            #expect(code.contains("-") == false)
            #expect(code.isEmpty == false)
        }
    }
}

// MARK: - AT-URI helpers

struct ATUriTests {

    @Test func parsesAWellFormedUri() throws {
        let at = try #require(ATUri("at://did:plc:abc/app.bsky.feed.post/3kdef"))
        #expect(at.did == "did:plc:abc")
        #expect(at.collection == "app.bsky.feed.post")
        #expect(at.rkey == "3kdef")
    }

    @Test func rejectsNonAtUris() {
        #expect(ATUri("https://bsky.app/profile/alice") == nil)
        #expect(ATUri("at://did:plc:abc") == nil)
    }

    @Test func buildsShareableWebURLs() {
        let url = bskyAppUrl(forPost: "at://did:plc:abc/app.bsky.feed.post/3kdef",
                             authorHandle: "alice.bsky.social")
        #expect(url?.absoluteString == "https://bsky.app/profile/alice.bsky.social/post/3kdef")
    }
}

// MARK: - Notification preferences

struct NotificationPreferenceTests {

    /// `chat` comes back as a `chatPreference` with no `list` field; a strict decode would
    /// fail on that one key and lose every other preference with it.
    @Test func decodesAPreferenceMissingList() throws {
        let json = Data(#"{"include":"all","push":true}"#.utf8)
        let pref = try JSONDecoder().decode(NotificationPreference.self, from: json)
        #expect(pref.list)
        #expect(pref.push)
        #expect(pref.followsOnly == false)
    }

    @Test func followsOnlyMapsToTheIncludeField() {
        var pref = NotificationPreference()
        pref.followsOnly = true
        #expect(pref.include == "follows")
        pref.followsOnly = false
        #expect(pref.include == "all")
    }

    @Test func onlySomeTypesCanBeNarrowedToFollows() {
        #expect(NotificationKind.like.isFilterable)
        #expect(NotificationKind.verified.isFilterable == false)
    }
}

// MARK: - Verification

struct VerificationTests {

    @Test func onlyValidStatusesShow() {
        #expect(VerificationState(verifiedStatus: "valid", trustedVerifierStatus: "none").shows)
        #expect(VerificationState(verifiedStatus: "none", trustedVerifierStatus: "valid").shows)
        #expect(VerificationState(verifiedStatus: "invalid", trustedVerifierStatus: "none").shows == false)
        #expect(VerificationState(verifiedStatus: "none", trustedVerifierStatus: "none").shows == false)
    }

    @Test func anExpiredLiveStatusIsNotLive() {
        let past = ISO8601DateFormatter().string(from: Date(timeIntervalSinceNow: -3600))
        let status = ActorStatusView(status: "app.bsky.actor.status#live", expiresAt: past)
        #expect(status.isLive == false)
    }

    @Test func anUnexpiredLiveStatusIsLive() {
        let future = ISO8601DateFormatter().string(from: Date(timeIntervalSinceNow: 3600))
        let status = ActorStatusView(status: "app.bsky.actor.status#live", expiresAt: future)
        #expect(status.isLive)
    }

    @Test func liveHostAllowListMatchesBluesky() {
        #expect(BskyAPI.isAllowedLiveHost(URL(string: "https://twitch.tv/someone")!))
        #expect(BskyAPI.isAllowedLiveHost(URL(string: "https://www.youtube.com/watch?v=abc")!))
        #expect(BskyAPI.isAllowedLiveHost(URL(string: "https://youtu.be/abc")!))
        #expect(BskyAPI.isAllowedLiveHost(URL(string: "https://stream.place/x")!))
        #expect(BskyAPI.isAllowedLiveHost(URL(string: "https://example.com/live")!) == false)
    }
}

struct PostExportAndDiscoveryTests {
    @Test func respectsLabelsAndSpoilers() {
        let author = ProfileViewBasic(did: "did:web:alice.example.com", handle: "alice.example.com")
        var post = PostView(uri: "at://\(author.did)/app.bsky.feed.post/abc", cid: "c", author: author,
                            record: PostRecord(text: "before ||hidden|| after"))
        #expect(PostImagePolicy.allows(post))
        #expect(PostImagePolicy.text(post.text) == "before ████ after")
        post.author.labels = [ATLabel(val: "!no-unauthenticated")]
        #expect(!PostImagePolicy.allows(post))
        post.author = author
        post.embed = EmbedView(record: EmbedRecordView(type: "app.bsky.embed.record#viewDetached"))
        #expect(!PostImagePolicy.allows(post))
        post.embed = EmbedView(record: EmbedRecordView(author: author, value: PostRecord(text: "ok")))
        let quotedURI = post.uri
        post.embed?.record?.uri = quotedURI
        #expect(PostImagePolicy.allows(post))
        post.embed?.record?.labels = [ATLabel(val: "porn")]
        #expect(!PostImagePolicy.allows(post))
        post.embed = EmbedView(external: EmbedExternalView(labels: [ATLabel(val: "!hide")], uri: "https://example.com"))
        #expect(!PostImagePolicy.allows(post))
        post.embed = nil
        post.record?.labels = SelfLabels(values: [ATLabel(val: "nudity")])
        #expect(!PostImagePolicy.allows(post))
    }

    @Test func quoteVisibilityAndMedia() {
        let author = ProfileViewBasic(did: "did:web:example.com", handle: "example.com")
        var post = PostView(uri: "at://test", cid: "c", author: author, record: PostRecord(text: "hello"))
        post.embed = EmbedView(playlist: "stream", thumbnail: "poster")
        #expect(PostImagePolicy.media(post) == ["poster"])
        let quote = EmbedRecordView(type: "app.bsky.embed.record#viewRecord", author: author,
                                    value: PostRecord(text: "||hidden||"))
        post.embed = EmbedView(record: quote, media: EmbedMediaBox(thumbnail: "poster"))
        #expect(PostImagePolicy.media(post) == ["poster"])
        #expect(PostImagePolicy.allows(post))
        post.embed?.record?.author?.labels = [ATLabel(val: "!no-unauthenticated")]
        #expect(!PostImagePolicy.allows(post))
        post.embed?.record = quote
        post.embed?.record?.embeds = [EmbedView(external: EmbedExternalView(labels: [ATLabel(val: "!hide")], uri: "https://example.com"))]
        #expect(!PostImagePolicy.allows(post))
        post.embed?.record = quote
        for kind in ["viewBlocked", "viewDetached", "viewNotFound"] {
            post.embed?.record?.type = "app.bsky.embed.record#" + kind
            #expect(!PostImagePolicy.allows(post))
        }
        post.embed = nil
        post.author.viewer = ViewerState(muted: true)
        #expect(!PostImagePolicy.allows(post))
    }

    @MainActor @Test func rendersMultilingualCardAndStoryPNGs() throws {
        let author = ProfileViewBasic(did: "did:web:example.com", handle: "example.com")
        let text = String(repeating: "雪 🌍 مرحبا café ||secret|| ", count: 11)
        let quote = EmbedRecordView(type: "app.bsky.embed.record#viewRecord", author: author,
                                    value: PostRecord(text: "こんにちは ||secret||"))
        let media = EmbedMediaBox(images: (1...4).map { EmbedImageView(thumb: "https://example.com/\($0)") })
        let post = PostView(uri: "at://test", cid: "c", author: author, record: PostRecord(text: text),
                            embed: EmbedView(record: quote, media: media))
        #expect(!PostImagePolicy.text(text).contains("secret"))
        #expect(PostImagePolicy.media(post).count == 4)
        let photo = try #require(UIImage(systemName: "photo"))
        for portrait in [false, true] {
            var day: Data?
            for dark in [false, true] {
                let renderer = PostImageRenderer(post: post, avatar: nil, photos: Array(repeating: photo, count: 4),
                                                 dark: dark, portrait: portrait)
                let output = try #require(renderer.render())
                #expect(output.data.starts(with: [137, 80, 78, 71, 13, 10, 26, 10]))
                let decoded = try #require(UIImage(data: output.data)?.cgImage)
                #expect(decoded.width == 1080)
                if portrait { #expect(decoded.height == 1920) }
                if dark { #expect(day != output.data) } else { day = output.data }
            }
        }
    }

    @Test func resolvesWebIdentitySeparatelyFromHosting() throws {
        let did = "did:web:alice.example.com"
        let document = try BskyAPI.documentURL(did)
        #expect(document.absoluteString == "https://alice.example.com/.well-known/did.json")
        #expect((try? BskyAPI.documentURL("did:web:alice.example.com:path")) == nil)
        let doc: JSONValue = .object(["id": .string(did), "service": .array([.object([
            "id": .string(did + "#atproto_pds"), "type": .string("AtprotoPersonalDataServer"),
            "serviceEndpoint": .string("https://pds.example.net")
        ])])])
        #expect(BskyAPI.pdsEndpoint(doc, did: did)?.host == "pds.example.net")
        #expect(BskyAPI.pdsEndpoint(doc, did: "did:web:bob.example.com") == nil)
    }
}

struct CardScrubTests {
    @Test func distinctLayoutNamesAndSymbols() {
        #expect(CardViewMode.allCases.map(\.label) == ["Grid", "Timeline", "Photo Feed", "Compact"])
        #expect(Set(CardViewMode.allCases.map(\.icon)).count == 4)
    }

    @Test func artModeUsesOneCanvasAndKeepsTheStoredMode() {
        #expect(CardViewMode(rawValue: "artOnly") == .artOnly)
        #expect(CardViewMode.artOnly.forcedColumns == 1)
        #expect(CardViewMode.oneColumn.forcedColumns == 1)
        #expect(CardViewMode.full.forcedColumns == nil)
        #expect(CardViewMode.minimalist.forcedColumns == nil)
        #expect(ArtFeedLayout.height(width: 320, aspect: 0.8) == 400)
        #expect(ArtFeedLayout.height(width: 320, aspect: .nan) == 320)
        #expect(ArtFeedLayout.page(8, count: 4) == 3)
        #expect(ArtFeedLayout.dots(page: 11, count: 12) == 5..<12)
    }

    @Test func followsTheFingerInBothDirectionsAndCancelsOutside() {
        let menu = CGRect(x: 100, y: 300, width: 152, height: 134)
        let path = [409, 367, 325, 367, 409].map {
            CardScrubLayout.mode(at: CGPoint(x: 225, y: $0), in: menu)
        }
        #expect(path == [.artOnly, .oneColumn, .full, .oneColumn, .artOnly])
        for point in [CGPoint(x: 0, y: 367), CGPoint(x: 300, y: 367),
                      CGPoint(x: 225, y: 302), CGPoint(x: 225, y: 450)] {
            #expect(CardScrubLayout.mode(at: point, in: menu) == nil)
        }
    }
}
