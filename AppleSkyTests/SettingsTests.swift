import Foundation
import Testing
@testable import AppleSky

@MainActor
struct SettingsTests {
    @Test func defaultKeepsServerOrderAndExistingPreference() throws {
        let sort = try #require(ThreadSort(rawValue: "hotness"))
        #expect(sort.label == "Bluesky default")
        #expect(sort.shortLabel == sort.label)
        let author = ProfileViewBasic(did: "did:plc:a", handle: "artist.example")
        func reply(_ key: String, likes: Int) -> ThreadView {
            let node = ThreadView()
            node.post = PostView(uri: key, cid: key, author: author, likeCount: likes, indexedAt: key)
            return node
        }
        let replies = [reply("b", likes: 1), reply("a", likes: 3), reply("c", likes: 2)]
        func ids(_ sort: ThreadSort) -> [String] { sort.ordered(replies).compactMap { $0.post?.uri } }
        #expect(ids(sort) == ["b", "a", "c"])
        #expect(ids(.mostLikes) == ["a", "c", "b"])
        #expect(ids(.oldest) == ["a", "b", "c"])
        #expect(ids(.newest) == ["c", "b", "a"])
    }

    @Test func changingWordsRetainsRuleFieldsAndOtherPreferences() {
        let original: JSONValue = .object(["value": .string("existing"), "actorTarget": .string("exclude-following"),
                                          "targets": .array([.string("tag")]), "expiresAt": .string("2027-06-01T00:00:00Z")])
        let added: JSONValue = .object(["value": .string("new")])
        let other: JSONValue = .object(["$type": .string("app.bsky.actor.defs#threadViewPref"), "sort": .string("hotness")])
        let prefs: [JSONValue] = [other, .object(["$type": .string("app.bsky.actor.defs#mutedWordsPref"),
                                                  "items": .array([original]), "extra": .bool(true)])]
        let updated = ModerationStore.replacingWords(in: prefs, with: [original, added])
        #expect(updated.count == 2)
        #expect(updated.first == other)
        #expect(updated.last?["items"]?.arrayValue == [original, added])
        #expect(updated.last?["extra"] == .bool(true))
        #expect(ModerationStore.replacingWords(in: updated, with: [original]) == prefs)
        let created = ModerationStore.replacingWords(in: [other], with: [added])
        #expect(created.last?["items"]?.arrayValue == [added])
        #expect(created.first == other)
    }
}
