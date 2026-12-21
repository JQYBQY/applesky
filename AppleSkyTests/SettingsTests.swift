import Foundation
import Testing
@testable import AppleSky

@MainActor
struct SettingsTests {
    @Test func restoredFeedsNormalizeOnceAndKeepDisabledSourcesOff() throws {
        let name = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        var disabled = FeedMixEntry(source: BuiltinFeeds.following)
        disabled.weight = 0
        let old = FeedSource(kind: .custom, label: "Discover", uri: BuiltinFeeds.legacyDiscoverURI)
        let art = FeedSource(kind: .custom, label: "🌞 Art  Feed ", uri: "at://art")
        let mix = [disabled, FeedMixEntry(source: old), FeedMixEntry(source: BuiltinFeeds.forYou),
                   FeedMixEntry(source: art, weight: 3)]
        defaults.set(try JSONEncoder().encode(mix), forKey: "onePostMix:guest")
        let settings = AppSettings(defaults: defaults)
        let active = settings.activeFeeds(for: .onePost)
        #expect(active.map(\.source.label) == ["For You", "Art Feed"])
        let shares = FeedShares(active)
        #expect(shares.hasMultiple)
        #expect(shares.percent(art) == 75)
        #expect(shares.share(BuiltinFeeds.following) == 0)
        settings.matchHomeFeeds()
        #expect(settings.activeFeeds(for: .onePost) == settings.activeFeeds)
        settings.soloFeed(art, in: .onePost)
        #expect(settings.activeFeeds(for: .onePost).first?.source.label == "Art Feed")
    }

    @Test func readFilterDefaultsOnAndRemembersEachAccount() throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(false, forKey: "hideSeen:guest")
        let settings = AppSettings(defaults: defaults)
        #expect(settings.hideSeen)
        settings.hideSeen = false
        settings.accountDid = "did:plc:test"
        #expect(settings.hideSeen)
        settings.hideSeen = false
        settings.clearSeen()
        #expect(!settings.hideSeen)
        let restored = AppSettings(defaults: defaults)
        #expect(!restored.hideSeen)
        restored.accountDid = "did:plc:test"
        #expect(!restored.hideSeen)
        restored.hideSeen = true
        let next = AppSettings(defaults: defaults)
        #expect(!next.hideSeen)
        next.accountDid = "did:plc:test"
        #expect(next.hideSeen)
    }

    @Test func videoAutoplayDefaultsOnAndPersistsSeparatelyFromStills() throws {
        let name = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let settings = AppSettings(defaults: defaults)
        #expect(settings.videoAutoplay)
        #expect(settings.reelCaptions)
        settings.reelCaptions = false
        #expect(!settings.videoAutoscroll)
        settings.videoAutoscroll = true
        #expect(!settings.flowAutoscroll)
        settings.videoAutoplay = false
        settings.flowAutoscroll = true
        let restored = AppSettings(defaults: defaults)
        #expect(!restored.videoAutoplay)
        #expect(!restored.reelCaptions)
        #expect(restored.videoAutoscroll)
        #expect(restored.flowAutoscroll)
    }

    @Test func legacyVideoSelectionFallsBackToMedia() throws {
        let name = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        defaults.set("video", forKey: "mediaMode")
        #expect(AppSettings(defaults: defaults).mediaMode == .media)
        defaults.set("text", forKey: "mediaMode")
        defaults.set("video", forKey: "beforeTextOnly")
        let settings = AppSettings(defaults: defaults)
        settings.textOnly = false
        #expect(settings.mediaMode == .media)
    }

    @Test func textOnlyRestoresPreviousFilterAfterRelaunch() throws {
        let name = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let settings = AppSettings(defaults: defaults)
        #expect(!settings.textOnly)
        settings.mediaMode = .media
        settings.textOnly = true
        #expect(settings.mediaMode == .text)
        #expect(settings.onePostHasOwnFeeds)
        #expect(settings.activeFeeds(for: .onePost) == BuiltinFeeds.defaultOnePostMix)
        let restored = AppSettings(defaults: defaults)
        #expect(restored.textOnly)
        restored.textOnly = false
        #expect(restored.mediaMode == .media)
        #expect(restored.activeFeeds(for: .onePost) == BuiltinFeeds.defaultOnePostMix)
        restored.mediaMode = .text
        #expect(restored.textOnly)
        restored.mediaMode = .all
        #expect(!restored.textOnly)
    }

    @Test func textOnlyKeepsAttachmentsAndRespectsSafety() throws {
        let name = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let settings = AppSettings(defaults: defaults)
        settings.textOnly = true
        settings.nsfw = .sfw
        var post = sample("post")
        let photo = EmbedView(images: [EmbedImageView(thumb: "https://example.org/photo")])
        for embed in [photo, EmbedView(type: "app.bsky.embed.video#view", playlist: "video"),
                      EmbedView(external: EmbedExternalView(uri: "https://example.org/post.gif?v=1")),
                      EmbedView(record: EmbedRecordView(embeds: [photo])),
                      EmbedView(external: EmbedExternalView(uri: "https://example.org", thumb: "image"))] {
            post.embed = embed
            #expect(settings.shows(post))
        }
        post.labels = [ATLabel(val: "nudity")]
        #expect(!settings.shows(post))
    }

    private func sample(_ id: String, parent: String? = nil) -> PostView {
        let ref = parent.map { StrongRef(uri: $0, cid: $0) }
        return PostView(uri: id, cid: id, author: ProfileViewBasic(did: "did:plc:test", handle: "test.example"),
                        record: PostRecord(text: "", reply: ref.map { ReplyRef(root: $0, parent: $0) }))
    }

    @Test func keepsMultilineCaptionWithAndWithoutMedia() {
        let lines = (1...18).map { "Line \($0)" }.joined(separator: "\n\n")
        var post = sample("one")
        post.record?.text = lines
        #expect(post.displayText(textOnly: false) == lines)
        post.embed = EmbedView(images: [EmbedImageView(thumb: "photo", alt: "alternative")])
        #expect(post.displayText(textOnly: true) == lines)
        #expect(post.displayText(textOnly: false) == lines)
        #expect(MediaMode.text.postFilter == .all)
    }

    @Test func captionlessMediaHasSafeFallback() {
        var post = sample("two")
        post.embed = EmbedView(images: [EmbedImageView(thumb: "one", alt: "first"),
                                       EmbedImageView(thumb: "two", alt: "second")])
        #expect(post.displayText(textOnly: true) == "first\nsecond")
        #expect(post.displayText(textOnly: false) == "")
        post.labels = [ATLabel(val: "nudity")]
        #expect(post.displayText(textOnly: true) == "2 photos")
        post.embed = EmbedView(type: "app.bsky.embed.video#view", playlist: "video")
        #expect(post.displayText(textOnly: true) == "Video")
    }

    @Test func connectsOnlyAdjacentParentAndChildInEitherOrder() {
        let parent = FeedViewPost(post: sample("root"))
        let child = FeedViewPost(post: sample("child", parent: "root"))
        let sibling = FeedViewPost(post: sample("sibling", parent: "root"))
        #expect(parent.hasDirectReply(child))
        #expect(!child.hasDirectReply(parent))
        #expect(!child.hasDirectReply(sibling))
        #expect(!child.hasDirectReply(FeedViewPost(post: sample("other"))))
        #expect(parent.isConnected(to: child))
        #expect(child.isConnected(to: parent))
        #expect(!child.isConnected(to: sibling))
        #expect(!parent.isConnected(to: FeedViewPost(post: sample("other"))))
        let snapshot = FeedViewPost(post: sample("snapshot"), reply: FeedReplyRef(parent: ThreadPostBox(uri: "root")))
        #expect(parent.hasDirectReply(snapshot))
        #expect(snapshot.isConnected(to: parent))
    }

    @Test func threadContextIsOldestFirstAndSkipsMissingNodes() {
        let root = ThreadView(), missing = ThreadView(), parent = ThreadView(), focus = ThreadView()
        root.post = sample("root")
        missing.parent = root
        parent.post = sample("parent")
        parent.parent = missing
        focus.post = sample("focus")
        focus.parent = parent
        #expect(focus.earlierPosts.map(\.uri) == ["root", "parent"])
        #expect(root.earlierPosts.isEmpty)
        root.parent = ThreadView()
        root.parent?.post = focus.post
        #expect(focus.earlierPosts.map(\.uri) == ["root", "parent"])
    }

    @Test func keyAndUsageDoNotInventQuotaOrExposeSavedValues() {
        #expect(TranslationDisplay.usage(nil) == "Unavailable")
        #expect(TranslationDisplay.mask("short") == "••••")
        #expect(TranslationDisplay.mask("1234567890:fx") == "•••• 7890:fx")
    }

    @Test func forYouThenMostLikedInBothMenus() {
        #expect(ThreadSort.allCases.map(\.label) == ["For You", "Most liked", "Newest first", "Oldest first", "Random"])
        #expect(ThreadSort.commentSorts.map(\.shortLabel) == ["For You", "Most liked", "Newest", "Oldest"])
        #expect(ThreadSort(rawValue: "most-likes") == .mostLikes)
    }

    @Test func defaultKeepsServerOrderAndExistingPreference() throws {
        let sort = try #require(ThreadSort(rawValue: "hotness"))
        #expect(sort.label == "For You")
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
