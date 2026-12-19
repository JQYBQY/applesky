import Foundation
import Testing
@testable import AppleSky

struct PostEditingTests {
    private let day: TimeInterval = 86400
    private var base: JSONValue {
        .object([
            "$type": .string("app.bsky.feed.post"),
            "text": .string("Hello #sky"),
            "createdAt": .string("2026-01-01T00:00:00Z"),
            "reply": .object(["root": .object(["cid": .string("root")])]),
            "futureField": .int(9007199254740993),
            "facets": .array([.object([
                "index": .object(["byteStart": .int(6), "byteEnd": .int(10)]),
                "features": .array([.object(["tag": .string("sky")])])
            ])]),
            "labels": .object(["$type": .string("com.atproto.label.defs#selfLabels"),
                                "values": .array([.object(["val": .string("nudity")])])]),
            "embed": .object(["$type": .string("app.bsky.embed.recordWithMedia"),
                              "record": .object(["cid": .string("quote")]),
                              "media": .object(["$type": .string("app.bsky.embed.images"),
                                  "images": .array([.object(["alt": .string("old"), "image": .string("blob")])])])])
        ])
    }

    @Test func preservesRecordAndMovesUTF8Ranges() throws {
        var draft = PostEditDraft(record: base)
        draft.text = "✨ #sky"
        let updated = try draft.applying(to: base)
        for key in ["reply", "embed", "createdAt", "labels", "futureField"] {
            #expect(updated[key] == base[key])
        }
        let facet = try #require(updated["facets"]?.arrayValue?.first)
        #expect(facet["index"]?["byteStart"] == .int(4))
        #expect(facet["index"]?["byteEnd"] == .int(8))
        #expect(facet["features"] == base["facets"]?.arrayValue?.first?["features"])
        #expect(try JSONDecoder().decode(JSONValue.self, from: JSONEncoder().encode(updated)) == updated)
    }

    @Test func noOpRemovedWarningChangedFacetOrExcessLengthFailClosed() {
        var draft = PostEditDraft(record: base)
        #expect(throws: PostEditError.self) { try draft.applying(to: base) }
        draft.text = "Hello #else"
        #expect(throws: PostEditError.self) { try draft.applying(to: base) }
        draft.text = String(repeating: "z", count: 301) + " #sky"
        #expect(throws: PostEditError.self) { try draft.applying(to: base) }
        draft.text = "Hi #sky"
        draft.warnings.removeAll()
        #expect(throws: PostEditError.self) { try draft.applying(to: base) }
    }

    @Test func changesAltAndAddsWarningWithoutReplacingMediaOrQuote() throws {
        var draft = PostEditDraft(record: base)
        draft.alts = ["new"]
        draft.warnings.insert("graphic-media")
        draft.languages = "en, ja"
        let changed = try draft.applying(to: base)
        #expect(changed["embed"]?["record"] == base["embed"]?["record"])
        let image = try #require(changed["embed"]?["media"]?["images"]?.arrayValue?.first)
        #expect(image["image"] == .string("blob"))
        #expect(image["alt"] == .string("new"))
        #expect(changed["labels"]?["values"]?.arrayValue?.count == 2)
        #expect(changed["langs"] == .array([.string("en"), .string("ja")]))
        #expect(changed["facets"] == base["facets"])
    }

    @Test func eligibilityUsesIndexTimeOwnerAndSingleEdit() throws {
        let date = "2026-01-01T00:00:00.000Z"
        let start = try #require(parseISODate(date))
        let author = ProfileViewBasic(did: "did:plc:test", handle: "test.invalid")
        var post = PostView(uri: "at://did:plc:test/app.bsky.feed.post/abc", cid: "first", author: author, indexedAt: date)
        #expect(PostEditDraft.eligible(post, owner: author.did, now: start.addingTimeInterval(299)))
        #expect(!PostEditDraft.eligible(post, owner: author.did, now: start.addingTimeInterval(300)))
        #expect(!PostEditDraft.eligible(post, owner: "another", now: start))
        #expect(!PostEditDraft.accountAllowed(date, now: start.addingTimeInterval(day * 7 - 1)))
        #expect(PostEditDraft.accountAllowed(date, now: start.addingTimeInterval(day * 7)))
        post.editedAt = date
        #expect(!PostEditDraft.eligible(post, owner: author.did, now: start))
        let decoded = try JSONDecoder().decode(PostView.self, from: JSONEncoder().encode(post))
        #expect(decoded.editedAt == date)
    }
}
