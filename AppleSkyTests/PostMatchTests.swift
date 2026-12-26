import Foundation
import Testing
@testable import AppleSky

@MainActor struct PostMatchTests {
    let blob = "bafkreie4ydnfnxethulm6hsprgczi2kpypivo2df5d65i2qwz7u4ehwa4m"
    let phrase = "Cloud shadows race over the lavender mountains this afternoon."

    func post(_ id: String, _ second: Int, text: String = "Art") -> PostView {
        PostView(uri: "at://did:plc:\(id)/app.bsky.feed.post/\(id)", cid: id,
                 author: ProfileViewBasic(did: "did:plc:\(id)", handle: "\(id).test"),
                 record: PostRecord(text: text), indexedAt: "2026-03-10T11:00:0\(second).000Z")
    }

    func embed(_ json: String) throws -> RawEmbed {
        try JSONDecoder().decode(RawEmbed.self, from: Data(json.utf8))
    }

    @Test func photoMatchInSecondSlotAndWrappedMedia() throws {
        var first = post("first", 1), second = post("second", 2)
        let photo = #"{"image":{"ref":{"$link":"\#(blob)"}}}"#
        first.record?.embed = try embed(#"{"$type":"app.bsky.embed.images","images":[{},\#(photo)]}"#)
        second.record?.embed = try embed(#"{"$type":"app.bsky.embed.recordWithMedia","media":{"images":[\#(photo)]}}"#)
        let index = PostMatchIndex()
        index.remember(second)
        index.remember(first)
        let match = try #require(index.earlier(than: second).first)
        #expect(match.key == .image(blob))
        #expect(match.attribution(in: second) == "No direct tag or post link found")
        second.record?.text = "via @first.test."
        #expect(match.attribution(in: second) == "Handle in text")
        #expect(index.earlier(than: first).isEmpty)
        #expect(try JSONDecoder().decode(PostView.self, from: JSONEncoder().encode(second)) == second)
    }

    @Test func videoCreditAndDifferentFileTypes() throws {
        var a = post("a", 1), b = post("b", 2)
        a.record?.embed = try embed(#"{"$type":"app.bsky.embed.video","video":{"ref":{"$link":"\#(blob)"}}}"#)
        b.record?.embed = a.record?.embed
        b.record?.facets = [Facet(index: .init(byteStart: 0, byteEnd: 1),
                                  features: [FacetFeature(type: "app.bsky.richtext.facet#mention", did: a.author.did)])]
        let index = PostMatchIndex()
        index.remember(a)
        let match = try #require(index.earlier(than: b).first)
        #expect(match.key == .video(blob))
        #expect(match.attribution(in: b) == "Author mentioned")
        b.record?.embed = try embed(#"{"$type":"app.bsky.embed.images","images":[{"image":{"ref":{"$link":"\#(blob)"}}}]}"#)
        #expect(index.earlier(than: b).isEmpty)
    }

    @Test func matchingKeepsNormalizedWordsAndCountsOnlyProseLetters() {
        let letters = String(repeating: "a", count: 32)
        let unicode = String(repeating: "光", count: 32)
        for text in [letters, unicode, phrase] {
            #expect(MatchKey.keys(post("a", 1, text: text)) == [.text(text)])
            #expect(MatchKey.keys(post("b", 1, text: " \t" + text + "\r\n")) == [.text(text)])
        }
        for text in [String(letters.dropLast()) + "!", "#"+letters, "@"+letters, letters+"://host", "🙂"+String(unicode.dropLast())] {
            #expect(MatchKey.keys(post("a", 1, text: text)).isEmpty)
        }
    }

    @Test func shortUnicodeCaptionsPreserveMediaAndCountWholeLetters() throws {
        var row = post("a", 1, text: String(repeating: "光", count: 31))
        row.record?.embed = try embed(#"{"$type":"app.bsky.embed.video","video":{"ref":{"$link":"\#(blob)"}}}"#)
        #expect(MatchKey.keys(row) == [.video(blob)])
        row.record?.text = String(repeating: "e\u{301}", count: 31)
        #expect(MatchKey.keys(row) == [.video(blob)])
        for letter in ["光", "𐐀"] {
            let text = String(repeating: letter, count: 32)
            row.record?.text = text
            #expect(MatchKey.keys(row) == [.video(blob), .text(text)])
        }
    }

    @Test func linkAndTagWordsDoNotCountAsProseButStayInTheMatchedText() {
        let letters = String(repeating: "a", count: 31)
        for token in ["#hashtag", "@user.test", "https://domain.test/path", letters + "://path"] {
            let short = letters + " " + token
            #expect(MatchKey.keys(post("short", 1, text: short)).isEmpty)
            for text in [short + " b", "b " + token + " " + letters, letters + ":b " + token] {
                #expect(MatchKey.keys(post("long", 1, text: text)) == [.text(text)])
            }
        }
        let unicode = String(repeating: "光", count: 32)
        let caption = " @test     " + unicode + "\nhttps://domain.test"
        #expect(MatchKey.keys(post("unicode", 1, text: caption)) == [.text("@test " + unicode + " https://domain.test")])
    }

    @Test func textOrderExclusionsAndEviction() {
        let index = PostMatchIndex(limit: 2)
        let a = post("a", 1, text: phrase), b = post("b", 2, text: phrase)
        let c = post("c", 3, text: "  " + phrase.replacingOccurrences(of: " ", with: "\n"))
        index.remember(b)
        index.remember(a)
        #expect(index.earlier(than: c).first?.earlier.uri == a.uri)
        #expect(index.earlier(than: post("tie", 1, text: phrase)).isEmpty)
        #expect(index.earlier(than: a).isEmpty)
        var unsafe = a
        unsafe.labels = [ATLabel(val: "hide")]
        index.remember(unsafe)
        #expect(index.earlier(than: c).first?.earlier.uri == b.uri)
        index.remember(a)
        index.remember(c)
        #expect(index.recent.map(\.uri) == [c.uri, a.uri])
        #expect(MatchKey.keys(post("d", 1, text: "Thanks!")).isEmpty)
        #expect(MatchKey.keys(post("e", 1, text: "https://example.com/" + String(repeating: "x", count: 50))).isEmpty)
    }

    @Test func malformedBlobsAndQuotedMediaNeverMatch() throws {
        for raw in [
            #"{"$type":"app.bsky.embed.images","images":[{"image":{"ref":{"$link":"bad"}}}]}"#,
            #"{"$type":"app.bsky.embed.record","record":{"images":[{"image":{"ref":{"$link":"\#(blob)"}}}]}}"#,
            #"{"$type":"app.bsky.embed.images","images":42}"#
        ] {
            var a = post("a", 1)
            a.record?.embed = try embed(raw)
            #expect(MatchKey.keys(a).isEmpty)
        }
    }

    @Test func excludedAuthorsStayOutOfRecentAndEarlierMatches() {
        let index = PostMatchIndex()
        let first = post("early", 1, text: phrase)
        let second = post("later", 2, text: phrase)
        index.remember(first)
        #expect(index.earlier(than: second).count == 1)
        index.exclude(author: first.author.did)
        index.remember(first)
        #expect(index.earlier(than: second).isEmpty)
        #expect(index.recent.isEmpty)
    }

    @Test func sameURIAndMissingTimestampAreNotSources() {
        let index = PostMatchIndex()
        let a = post("a", 1, text: phrase)
        index.remember(a)
        #expect(index.earlier(than: post("a", 2, text: phrase)).isEmpty)
        var later = post("b", 2, text: phrase)
        later.indexedAt = nil
        #expect(index.earlier(than: later).isEmpty)
    }

    @Test func sameTimestampUsesURIAndRemovingWinnerRevealsNext() {
        let index = PostMatchIndex()
        let a = post("a", 1, text: phrase)
        let b = post("b", 1, text: phrase)
        let later = post("c", 2, text: phrase)
        index.remember(b)
        index.remember(a)
        #expect(index.earlier(than: later).first?.earlier.uri == a.uri)
        index.remove(a.uri)
        #expect(index.earlier(than: later).first?.earlier.uri == b.uri)
    }

    @Test func multilineCaptionsNormalizeOnlyWhitespace() {
        for gap in ["  ", "\t", "\r\n", "\u{b}", "\u{c}", "\u{2003}"] {
            let caption = gap + phrase.replacingOccurrences(of: " ", with: gap) + gap + "#tag" + gap
            #expect(MatchKey.keys(post("a", 1, text: caption)) == [.text(phrase + " #tag")])
            let short = String(repeating: "x", count: 31) + gap + "@somebody" + gap + "https://host.test"
            #expect(MatchKey.keys(post("b", 1, text: short)).isEmpty)
        }
    }

    @Test func repeatedMountsAndEvictionsKeepCorrectMatches() {
        let index = PostMatchIndex(limit: 3)
        for i in 0..<20 {
            let row = post(String(i), 1, text: phrase)
            index.remember(row)
            index.remember(row)
        }
        #expect(index.recent.map(\.cid) == ["19", "18", "17"])
        var revised = post("17", 1, text: "short")
        revised.cid = "updated"
        index.remember(revised)
        #expect(index.earlier(than: post("end", 2, text: phrase)).first?.earlier.cid == "18")
    }

    @Test func changingAccountDropsHistory() {
        let store = InteractionStore()
        store.matches.remember(post("a", 1, text: phrase))
        #expect(store.matches.recent.count == 1)
        store.activate(did: "did:plc:example-\(UUID())")
        #expect(store.matches.recent.isEmpty)
    }
}
