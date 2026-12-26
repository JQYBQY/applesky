import Foundation
import Testing
@testable import AppleSky

@MainActor
struct MediaAndRepliesTests {
    @Test func profileLinksDecodeAndUseTrustedProviderDomains() throws {
        let json = #"{"did":"did:plc:a","handle":"a.test","links":[{"url":"https://patreon.com/art","title":"Studio","labels":[]},{"url":"https://evilpatreon.com"},{"url":"https://github.com/sponsors/cat"},{"url":"https://github.com/cat"}]}"#
        let profile = try JSONDecoder().decode(ProfileViewDetailed.self, from: Data(json.utf8))
        let links = try #require(profile.links)
        #expect(links[0].title == "Studio")
        #expect(links.compactMap(\.destination).compactMap(ProfileLink.support) == ["Patreon", "GitHub Sponsors"])
        #expect(ProfileLink(url: "javascript:alert(1)").destination == nil)
        #expect(ProfileLink(url: "https://patreon.com@other.test").destination == nil)
        #expect(ProfileLink(url: "https://example.org", labels: [ATLabel(val: "!hide")]).destination == nil)
        let bio = "See https://example.org/work for art."
        let rendered = RichText.attributed(text: bio, facets: RichText.localFacets(in: bio))
        #expect(rendered.runs.compactMap(\.link).first?.host == "example.org")
    }

    @Test func linkedHandlesDoNotHideUnlinkedMentions() {
        let prefix = "🦋 @first "
        let text = prefix + "@second and @third"
        func link(_ start: Int, _ length: Int) -> Facet {
            .init(index: .init(byteStart: start, byteEnd: start + length),
                  features: [.init(type: "app.bsky.richtext.facet#link", uri: "https://example.org/\(start)")])
        }
        let first = link("🦋 ".utf8.count, 6)
        let second = link(prefix.utf8.count, 7)
        let third = link(text.utf8.count - 6, 6)
        func schemes(_ facets: [Facet]) -> [String] {
            RichText.attributed(text: text, facets: facets).runs.compactMap { $0.link?.scheme }
        }
        #expect(schemes([third, first, second]) == ["https", "https", "https"])
        #expect(schemes([third, first]) == ["https", RichText.mentionScheme, "https"])
        #expect(schemes([link(1, 7), second]) == [RichText.mentionScheme, "https", RichText.mentionScheme])
    }

    @Test func timestampCacheTracksSeekAvailabilityAndChangedText() {
        let cache = PostTextRenderCache()
        func render(_ text: String, seek: Bool) -> URL? {
            cache.value(text: text, facets: nil, translated: false, timestamps: seek).link
        }
        #expect(render("1:02", seek: false) == nil)
        #expect(render("1:02", seek: true)?.lastPathComponent == "62")
        #expect(render("1:02", seek: true)?.lastPathComponent == "62")
        #expect(render("0:09", seek: true)?.lastPathComponent == "9")
        #expect(render("0:09", seek: false) == nil)
    }

    @Test func timestampsRespectFacetsAndEmoji() {
        let text = "🐾 0:00 1:02 1:02:03 0:78 5:6 4:03:60 https://example.org/t=3:23"
        let existing = RichText.attributed(text: text, facets: RichText.localFacets(in: text))
        let linked = VideoTimestamp.linked(existing, text: text)
        let urls = linked.runs.compactMap(\.link)
        #expect(urls.filter { $0.scheme == VideoTimestamp.scheme }.map(\.lastPathComponent) == ["0", "62", "3723"])
        #expect(urls.last?.host == "example.org")
        #expect(String(linked.characters) == text)
    }

    @Test func readableEditsKeepPunctuationAndEmoji() {
        let diff = ReadableEdit(from: "These 🐈 are fast.", to: "These 🐈 are quick!")
        #expect(diff.before.joined() == "These 🐈 are fast.")
        #expect(diff.removed.sorted().map { diff.before[$0] } == ["fast", "."])
        #expect(diff.added.sorted().map { diff.after[$0] } == ["quick", "!"])
        let deletion = ReadableEdit(from: "one two", to: "one")
        #expect(deletion.added.isEmpty)
        #expect(!deletion.removed.isEmpty)
        #expect(String(deletion.highlighted(earlier: false).characters) == "one")
    }

    @Test func confirmedReplySurvivesIndexDelayWithoutDuplicatingOrMutatingCache() throws {
        let did = "did:plc:tester"
        let author = Account(did: did, handle: "a.test", pds: URL(string: "https://example.org")!, accessJwt: "", refreshJwt: "")
        let prefix = "at://\(did)/app.bsky.feed.post/"
        func node(_ key: String) -> ThreadView {
            let result = ThreadView()
            result.post = PostView(uri: prefix + key, cid: key, author: .init(did: did, handle: author.handle))
            return result
        }
        let root = node("a"), parent = node("b")
        root.replies = [parent]
        let store = LiveReplies()
        let ref = StrongRef(uri: prefix + "c", cid: "c")
        let record: [String: JSONValue] = ["text": .string("I agree!"), "reply": .object([
            "root": .object(["uri": .string(prefix + "a"), "cid": .string("a")]),
            "parent": .object(["uri": .string(prefix + "b"), "cid": .string("b")])
        ])]
        store.confirm(ref, record: record, author: author)
        let post = try #require(store.published)
        #expect(post.text == "I agree!")
        let merged = store.merging(into: root)
        #expect(merged !== root)
        #expect(merged.replies?.first?.post?.replyCount == 1)
        #expect(merged.replies?.first?.replies?.first?.post?.uri == ref.uri)
        #expect(parent.replies == nil)
        #expect(LiveReplies.inserting(post, into: merged) === merged)
        var indexed = post
        indexed.embed = EmbedView(type: "app.bsky.embed.video#view", playlist: "https://example.org/clip.m3u8")
        let hydrated = LiveReplies.inserting(indexed, into: merged, replacingPreview: true)
        #expect(hydrated.replies?.first?.replies?.first?.post?.embed == indexed.embed)
        #expect(hydrated.replies?.first?.post?.replyCount == 1)
        #expect(store.merging(into: merged, serverSnapshot: false) === merged)
        #expect(store.merging(into: root) !== root)
        #expect(store.merging(into: merged) === merged)
        #expect(store.merging(into: root) === root)
        store.clear()
        #expect(store.published == nil)
    }

    @Test func reelsPreloadThroughoutLongPagesAndHonorFeedChanges() {
        let scope = UUID()
        for wifi in [true, false] {
            func trigger(_ index: Int, count: Int, scope: UUID) -> MediaPreloader.Trigger {
                .init(index: index, count: count, width: 390, layout: .reels,
                      sensitive: false, wifi: wifi, scope: scope)
            }
            for index in 0..<60 {
                let request = trigger(index, count: 60, scope: scope)
                #expect(request.fits(pageCount: 60, scope: scope))
                #expect(request.count == min(60, index + (wifi ? 3 : 4)))
            }
            let first = trigger(0, count: 60, scope: scope)
            #expect(first == trigger(0, count: 120, scope: scope))
            #expect(first.fits(pageCount: 120, scope: scope))
            #expect(!first.fits(pageCount: 1, scope: scope))
            #expect(!first.fits(pageCount: 0, scope: scope))
            let replacement = UUID()
            #expect(first != trigger(0, count: 60, scope: replacement))
            #expect(!first.fits(pageCount: 60, scope: replacement))
            #expect(trigger(59, count: 60, scope: scope) != trigger(59, count: 120, scope: scope))
        }
    }

    @Test func trackClearsActionButtons() {
        #expect(ReelControlLayout.trackOffset - 12 > ReelControlLayout.gap + ReelControlLayout.actionHeight)
    }
}
