import Foundation
import Testing
@testable import AppleSky

extension PostMatchTests {
    @Test func mediaAttributionNeedsEarlierFileAndCorrectGallerySlot() throws {
        let photo = #"{"image":{"ref":{"$link":"\#(blob)"}}}"#
        var first = post("first", 1), linked = post("linked", 2), source = post("source", 3)
        first.record?.embed = try embed(#"{"$type":"app.bsky.embed.gallery","items":[\#(photo)]}"#)
        linked.record?.embed = first.record?.embed
        source.record?.embed = try embed(#"{"$type":"app.bsky.embed.recordWithMedia","media":{"images":[{},\#(photo)]},"record":{"record":{"uri":"\#(linked.uri)"}}}"#)
        let references = MediaOrigin.references(source)
        #expect(references == [linked.uri])
        #expect(MediaOrigin.exact(source, slot: 0, candidates: [first, linked], references: references) == nil)
        let result = try #require(MediaOrigin.exact(source, slot: 1, candidates: [first, linked], references: references))
        #expect(result.post.uri == linked.uri)
        #expect(result.evidence == .linked)
        let earliest = try #require(MediaOrigin.exact(source, slot: nil, candidates: [linked, first], references: []))
        #expect(earliest.post.uri == first.uri && earliest.evidence == .identical)
        #expect(earliest.slot == 1)
        #expect(MediaOrigin.exact(first, slot: 0, candidates: [source], references: [source.uri]) == nil)
        linked.record?.embed = nil
        #expect(MediaOrigin.exact(source, slot: 1, candidates: [linked], references: references) == nil)
    }

    @Test func creditDoesNotConflatePosterWithClipOrCreditSelf() throws {
        var a = post("author", 1), b = post("other", 2)
        a.record?.embed = try embed(#"{"$type":"app.bsky.embed.video","video":{"ref":{"$link":"\#(blob)"}}}"#)
        b.record?.embed = try embed(#"{"$type":"app.bsky.embed.images","images":[{"image":{"ref":{"$link":"\#(blob)"}}}]}"#)
        #expect(MediaOrigin.exact(b, slot: 0, candidates: [a], references: [a.uri]) == nil)
        b.record?.embed = a.record?.embed
        #expect(MediaOrigin.exact(b, slot: 0, candidates: [a], references: [])?.evidence == .identical)
        a.author = b.author
        #expect(MediaOrigin.exact(b, slot: 0, candidates: [a], references: [a.uri]) == nil)
    }

    @Test func candidateCacheReopensExpiresAndClears() async throws {
        let file = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        let uri = post("author", 1).uri
        await MediaOriginCache(file: file).save(uri, for: "alice|post|1")
        let fresh = MediaOriginCache(file: file)
        #expect(await fresh.read("alice|post|1") == uri)
        #expect(await fresh.read("bob|post|1") == nil)
        #expect(await fresh.read("alice|post|1", now: Date().addingTimeInterval(90000)) == nil)
        await fresh.clear()
        #expect(await MediaOriginCache(file: file).read("alice|post|1") == nil)
    }

    @Test func hintsOmitSpoilersHandlesAndURLs() {
        #expect(MediaOrigin.query("||hidden material|| @example.test https://example.test/a") == nil)
        #expect(MediaOrigin.query("Ultraviolet substorm!") == "ultraviolet substorm")
    }
}

/// Opt in on a connected development Mac. Only load the later posts as input.
@Test(.enabled(if: ProcessInfo.processInfo.environment["APPLESKY_LIVE_ORIGINS"] == "1"))
func publicMediaDiscoveryWithoutHistory() async throws {
    let pairs = [
        ("at://did:plc:xzdv4n22xzfdpeppb22cqfqa/app.bsky.feed.post/3mzxtpumsnk2e", "3mzxtp77hyc2g"),
        ("at://did:plc:yqfmy2p54vqgekrcz5zzykhl/app.bsky.feed.post/3mwqpuuiqsk2c", "3mwprkl6hwc2x")
    ]
    let t = XRPCTransport(service: publicAppView)
    for (uri, earlier) in pairs {
        let hydrated = try await BskyAPI.posts(t, uris: [uri])
        let source = try #require(hydrated.first)
        let leads = try await MediaOrigin.discover(source, slot: 0, extensive: false)
        let posts = try await BskyAPI.posts(t, uris: leads.candidates)
        let result = try #require(MediaOrigin.exact(source, slot: 0, candidates: posts, references: leads.references))
        #expect(result.post.uri.hasSuffix("/" + earlier))
        #expect(result.evidence == .identical)
    }
}
