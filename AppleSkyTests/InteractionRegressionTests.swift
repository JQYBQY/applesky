import Foundation
import SwiftUI
import Synchronization
import Testing
@testable import AppleSky

@MainActor
struct InteractionRegressionTests {
    @Test func deepReplyChangesOnlyItsParentPath() throws {
        let author = ProfileViewBasic(did: "did:plc:alice", handle: "alice.test")
        func node(_ id: String) -> ThreadView {
            let result = ThreadView()
            result.post = PostView(uri: id, cid: id, author: author)
            return result
        }
        let target = node("target")
        let sibling = node("sibling")
        var tree = target
        for depth in 0..<16 {
            let ancestor = node("level-\(depth)")
            ancestor.replies = [node("other-\(depth)"), tree]
            tree = ancestor
        }
        let root = node("root")
        root.replies = [tree, sibling]
        let record = PostRecord(reply: ReplyRef(root: .init(uri: "root", cid: "root"),
                                                parent: .init(uri: "target", cid: "target")))
        let reply = PostView(uri: "new", cid: "new", author: author, record: record)
        let changed = LiveReplies.inserting(reply, into: root)
        #expect(changed.replies?.last === sibling)
        var updated = try #require(changed.replies?.first)
        for _ in 0..<16 {
            #expect(updated.replies?.first === tree.replies?.first)
            tree = try #require(tree.replies?.last)
            updated = try #require(updated.replies?.last)
        }
        #expect(target.replies == nil)
        #expect(updated.post?.replyCount == 1)
        #expect(updated.replies?.first?.post?.uri == reply.uri)
        #expect(LiveReplies.inserting(reply, into: changed) === changed)
        #expect(LiveReplies.inserting(reply, into: sibling) === sibling)
    }

    @Test func forumBatchPreservesPinsAndDiscardsStaleActivity() throws {
        let name = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let watch = ForumWatch(account: "one", defaults: defaults)
        for key in ["mine", "theirs", "old"] { watch.setWatched(true, for: watch.ticket(key)) }
        let expired = watch.ticket("old")
        watch.setWatched(false, for: expired)
        watch.setWatched(true, for: watch.ticket("old"))
        watch.setPinned(true, for: "theirs")
        let activity = ForumActivity(reply: "reply", at: Date())
        watch.receive([
            .init(ticket: watch.ticket("mine"), activity: activity, ownIDs: ["reply"]),
            .init(ticket: watch.ticket("theirs"), activity: activity, ownIDs: []),
            .init(ticket: expired, activity: activity, ownIDs: [])
        ])
        let restored = ForumWatch(account: "one", defaults: defaults)
        #expect(restored.isPinned("theirs"))
        #expect(restored.isUnread("theirs"))
        #expect(!restored.isUnread("mine"))
        #expect(!restored.isUnread("old"))
    }

    @Test func forumPreviewAndCommentOrderExpirePerAccount() throws {
        let name = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let watch = ForumWatch(account: "one", defaults: defaults)
        let root = PostView(uri: "topic", cid: "1", author: ProfileViewBasic(did: "a", handle: "a.test"))
        let now = ContinuousClock.now
        watch.select(root, mode: "safe", now: now)
        #expect(watch.selected("topic", mode: "safe") == nil)
        watch.updatePreferences([])
        watch.select(root, mode: "safe", now: now)
        #expect(watch.selected("topic", mode: "safe", now: now + .seconds(29))?.uri == "topic")
        #expect(watch.selected("topic", mode: "other") == nil)
        #expect(watch.selected("topic", mode: "safe", now: now + .seconds(30)) == nil)
        watch.updatePreferences([.string("changed")])
        #expect(watch.selected("topic", mode: "safe") == nil)
        let sort = BskyAPI.replyOrder(in: [.object(["$type": .string("app.bsky.actor.defs#threadViewPref"), "sort": .string("newest")])])
        #expect(sort == .newest)
        watch.rememberOrder(sort?.rawValue, now: now)
        #expect(watch.recentOrder(now: now + .seconds(119)) == "newest")
        #expect(watch.recentOrder(now: now + .seconds(120)) == nil)
        watch.invalidate()
        #expect(watch.recentOrder() == nil)
    }

    @Test func concurrentForumReadsShareOnlyInflightPreferences() async throws {
        let name = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let watch = ForumWatch(account: "one", defaults: defaults)
        let calls = Mutex(0)
        let fetch: @MainActor @Sendable () async throws -> [JSONValue] = {
            calls.withLock { $0 += 1 }
            try await Task.sleep(for: .milliseconds(40))
            return [.string("ok")]
        }
        async let first = watch.readPreferences(fetch)
        async let second = watch.readPreferences(fetch)
        let pair = try await (first, second)
        #expect(pair.0 == pair.1)
        #expect(calls.withLock { $0 } == 1)
        _ = try await watch.readPreferences(fetch)
        #expect(calls.withLock { $0 } == 2)
    }

    @Test func forumPagesOnlyAfterScrollingNearEnd() {
        #expect(!ForumPaging.nearEnd(top: 0, bottom: 800, height: 800))
        #expect(!ForumPaging.nearEnd(top: 100, bottom: 900, height: 2400))
        #expect(ForumPaging.nearEnd(top: 280, bottom: 1080, height: 2100))
    }

    @Test func transitionPreviewIsWeakAndURLSpecific() throws {
        let previews = TransitionPreviews()
        let url = try #require(URL(string: "https://example.com/photo"))
        var image: UIImage? = UIImage()
        previews.remember(try #require(image), for: url, pixels: 800)
        #expect(previews.reusable(for: url, pixels: 400) === image)
        #expect(previews.reusable(for: url, pixels: 399) == nil)
        #expect(previews.reusable(for: url, pixels: 801) == nil)
        #expect(previews.reusable(for: url.appendingPathComponent("other"), pixels: 400) == nil)
        #expect(previews.image(for: url) === image)
        #expect(previews.image(for: url.appendingPathComponent("other")) == nil)
        image = nil
        #expect(previews.image(for: url) == nil)
    }

    @Test func clearingSeenPostsDuringScrollDoesNotResurrectHistory() async throws {
        let name = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let settings = AppSettings(defaults: defaults)
        for i in 0..<250 { settings.markSeen(String(i)) }
        settings.clearSeen()
        settings.markSeen("new")
        try await Task.sleep(for: .seconds(1))
        #expect(defaults.stringArray(forKey: "seenPosts") == ["new"])
    }

    @Test func loadingThreadMediaNeverMovesTheNextRow() {
        for width: CGFloat in [100, 180, 336] {
            for aspect: Double in [0.25, 1, 16.0 / 9, 3.2] {
                for loaded in [false, true] {
                    let thumbnail = ThreadThumbnailFrame(aspect: aspect) {
                        if loaded { Color.blue.frame(width: 900, height: 240) }
                    }
                    let renderer = ImageRenderer(content: thumbnail)
                    renderer.proposedSize = ProposedViewSize(width: width, height: nil)
                    var measured = CGSize.zero
                    renderer.render { size, _ in measured = size }
                    let expectedWidth = min(width, 180)
                    #expect(abs(measured.width - expectedWidth) < 0.5)
                    #expect(abs(measured.height - expectedWidth / max(0.6, min(aspect, 2))) < 0.5)
                }
            }
        }
    }

    @Test func refreshedCommentsRetireOnlyConfirmedLikesAndReposts() {
        let store = InteractionStore()
        let author = ProfileViewBasic(did: "did:plc:artist", handle: "artist.example")
        let root = ThreadView()
        let comment = ThreadView()
        let child = ThreadView()
        let parentPost = PostView(uri: "parent", cid: "p", author: author, likeCount: 3)
        let reply = PostView(uri: "child", cid: "c", author: author, repostCount: 4, likeCount: 9,
                             viewer: ViewerState(like: "like", repost: "repost"))
        root.replies = [ThreadView(), comment]
        comment.post = parentPost
        comment.replies = [child]
        child.post = reply
        store.posts[parentPost.uri] = .init(likeUri: "pending", likeDelta: 1)
        store.posts[reply.uri] = .init(likeUri: "like", likeDelta: 1, repostUri: "repost", repostDelta: 1)
        store.reconcileReplies(in: root)
        #expect(store.likeCount(for: reply) == 9)
        #expect(store.repostCount(for: reply) == 4)
        #expect(store.override(for: reply.uri) == nil)
        #expect(store.likeCount(for: parentPost) == 4)
        #expect(store.likeUri(for: parentPost) == "pending")
    }

    @Test func editedPostCannotDisplayThePreviousTranslation() throws {
        let author = ProfileViewBasic(did: "did:plc:artist", handle: "artist.example")
        let original = PostView(uri: "same-post", cid: "before", author: author)
        var edited = original
        edited.cid = "after"
        func key(_ post: PostView) throws -> String {
            let view = PostTextView(text: "Bonjour", facets: nil, sourcePost: post, translationID: post.uri)
            return try #require(view.translationVersion)
        }
        let cache = TranslationResults()
        let first = try key(original)
        let next = try key(edited)
        cache.set(next, .pending)
        cache.set(first, .translated(.init(text: "Hello", source: "fr", engine: .apple)))
        #expect(cache[next] == .pending)
        #expect(try key(original) == first)
    }

    @Test func lateTranslationKeepsTheVisibleTextAndFooterStable() {
        let cache = TranslationResults()
        let trigger = TranslationStore.Trigger(id: "uri|first", generation: ObjectIdentifier(cache))
        let edited = TranslationStore.Trigger(id: "uri|edited", generation: ObjectIdentifier(cache))
        var presentation = TranslationPresentation()
        presentation.capture(cache[trigger.id], for: trigger)
        let translated = TranslationState.translated(.init(text: "Hello", source: "fr", engine: .apple))
        cache.set(trigger.id, translated)
        #expect(presentation.state(for: trigger) == .notNeeded)
        #expect(presentation.state(for: edited) == nil)
        presentation.reset()
        #expect(presentation.state(for: trigger) == nil)
        presentation.capture(cache[trigger.id], for: trigger)
        #expect(presentation.state(for: trigger) == translated)
    }

    @Test func unchangedTextDoesNotInvalidateTheCard() {
        let cache = TranslationResults(limit: 2)
        let changed = Mutex(false)
        withObservationTracking {
            _ = cache["post"]
        } onChange: { changed.withLock { $0 = true } }
        cache.set("post", .notNeeded)
        #expect(cache.contains("post"))
        cache.set("other", .pending)
        #expect(!changed.withLock { $0 })
        cache.set("post", .pending)
        #expect(changed.withLock { $0 })
        cache.set("post", .notNeeded)
        #expect(cache["post"] == .notNeeded)
        cache.retry("post")
        #expect(!cache.contains("post"))
        cache.set("post", .pending)
        cache.set("third", .notNeeded)
        #expect(cache["post"] == .pending)
        #expect(!cache.contains("other"))
    }

    @Test func detectionKeepsUnicodeAndIgnoresLinksTagsAndHandles() {
        #expect(TranslationPolicy.strippedForDetection("🎨 日本語 #絵 @art.example https://x.com/#foo") == "🎨 日本語")
        #expect(TranslationPolicy.strippedForDetection("  你好 hello@example.org  ") == "你好 hello@example.org")
        #expect(TranslationPolicy.strippedForDetection("#a http://example.org @name") == "")
        #expect(TranslationPolicy.strippedForDetection(" @name 👨‍👦 #drawing ") == "👨‍👦")
    }

    @Test func sharedBoardCoversUseOnePreviewPerPost() throws {
        func board(_ id: String, _ items: [String]) -> Artboard {
            Artboard(uri: id, did: "a", rkey: id, title: id, isPrivate: true, items: items, createdAt: "")
        }
        let url = try #require(URL(string: "https://example.com/image"))
        let request = BoardCoverRequest([board("A", ["post"]), board("B", ["post", "extra"]),
                                         board("C", []), board("D", ["cached"])], excluding: ["D": url])
        #expect(request.uris == ["post"])
        let photo = EmbedImageView(fullsize: url.absoluteString)
        let author = ProfileViewBasic(did: "did:plc:test", handle: "test.example")
        let post = PostView(uri: "post", cid: "a", author: author, embed: EmbedView(images: [photo]))
        #expect(request.covers(from: []).isEmpty)
        #expect(request.covers(from: [post, post]) == ["A": url, "B": url])
    }

    @Test func translationRequiresANewTapAfterDismissal() throws {
        var prompt = TranslationPrompt()
        prompt.begin(postID: "post", source: "fr")
        let first = try #require(prompt.request)
        let started = prompt.claim(first)
        #expect(started)
        let repeated = prompt.claim(first)
        #expect(!repeated)
        prompt.cancel()
        #expect(prompt.request == nil)
        let afterCancel = prompt.claim(first)
        #expect(!afterCancel)
        prompt.begin(postID: "post", source: "fr")
        let retry = try #require(prompt.request)
        #expect(first.id != retry.id)
        let restarted = prompt.claim(retry)
        #expect(restarted)
        let stale = prompt.finish(first)
        #expect(!stale)
        let completed = prompt.finish(retry)
        #expect(completed)
        #expect(prompt.request == nil)
    }

    @Test func cancelledWorkIsSilentButRealErrorsRemainVisible() {
        #expect(friendlyError(CancellationError()) == nil)
        #expect(friendlyError(URLError(.cancelled)) == nil)
        #expect(friendlyError(CocoaError(.userCancelled)) == nil)
        #expect(friendlyError(URLError(.timedOut)) != nil)
        #expect(friendlyError(URLError(.notConnectedToInternet)) != nil)
    }

    @Test func foundationCancellationDoesNotBecomeARetryBanner() {
        // Returning through URLSession can erase Swift's concrete Error type.
        let original = CancellationError() as NSError
        let bridged = NSError(domain: original.domain, code: original.code)
        let wrapped = NSError(domain: "Feed", code: 1, userInfo: [NSUnderlyingErrorKey: bridged])
        #expect(friendlyError(bridged) == nil)
        #expect(friendlyError(wrapped) == nil)
        #expect(friendlyError(NSError(domain: "Feed", code: original.code)) != nil)
        #expect(friendlyError(NSError(domain: original.domain, code: original.code + 1)) != nil)
        #expect(friendlyError(XRPCError(status: 503, message: "Temporarily unavailable")) != nil)
    }

    @Test func rememberedAccountsKeepOnlyIdentity() throws {
        let old = #"{"did":"did:plc:a","handle":"a.example","avatar":"a","password":"unused","appPassword":"unused"}"#
        let login = try JSONDecoder().decode(SavedLogin.self, from: Data(old.utf8))
        #expect(login.did == "did:plc:a")
        let stored = try JSONDecoder().decode([String: String].self, from: JSONEncoder().encode(login))
        #expect(stored == ["did": "did:plc:a", "handle": "a.example", "avatar": "a"])
    }

    @Test func emailSkipsPublicDiscoveryAndOAuth() {
        let login = LoginIdentifier(" a+art@example.invalid ")
        #expect(login.route == .email("a+art@example.invalid"))
        #expect(login.suggestionQuery == nil)
        #expect(LoginIdentifier("partial").suggestionQuery == nil)
        #expect(LoginIdentifier("@artist").suggestionQuery == "artist")
        for input in ["user@", "a@a", "a@.org", "a@a..org", "u s@a.org", "a@@b.org", "@user@example.org"] {
            #expect(LoginIdentifier(input).route == .incompleteEmail)
            #expect(LoginIdentifier(input).value.isEmpty)
            #expect(LoginIdentifier(input).suggestionQuery == nil)
        }
        #expect(LoginIdentifier(" @user.example ").route == .oauth("user.example"))
        #expect(LoginIdentifier("did:plc:a").route == .oauth("did:plc:a"))
        #expect(LoginIdentifier(nil).route == .oauth(nil))
    }

    @Test func emailRequestStaysOnHostedSessionEndpoint() throws {
        let address = "a+art@example.invalid"
        let password = "abcd-efgh-ijkl-mnop"
        for code in ["", " ABCDE-FGHIJ "] {
            let request = try HostedEmailLogin.request(email: address, password: password, code: code)
            #expect(request.httpMethod == "POST")
            #expect(request.url?.absoluteString == "https://bsky.social/xrpc/com.atproto.server.createSession")
            #expect(!request.httpShouldHandleCookies)
            #expect(request.value(forHTTPHeaderField: "Authorization") == nil)
            let data = try #require(request.httpBody)
            let body = try JSONDecoder().decode([String: String].self, from: data)
            #expect(body["identifier"] == address)
            #expect(body["password"] == password)
            #expect(body["authFactorToken"] == (code.isEmpty ? nil : "ABCDE-FGHIJ"))
        }
    }

    @Test func emailPreservesAccountPasswords() throws {
        for password in ["ordinary-password", "  PaSs+&%#!  ", "a9\u{1F33F}b"] {
            let request = try HostedEmailLogin.request(email: "a@example.invalid", password: password, code: "")
            let body = try JSONDecoder().decode([String: String].self, from: #require(request.httpBody))
            #expect(body["password"] == password)
            #expect(body["authFactorToken"] == nil)
            #expect(request.url == HostedEmailLogin.endpoint)
            #expect(request.value(forHTTPHeaderField: "Cache-Control") == "no-store")
        }
    }

    @Test func emailAcceptsCodeWithOrWithoutHyphen() throws {
        for code in ["abcde12345", " ABCDE-12345 ", "abcde-12345"] {
            let request = try HostedEmailLogin.request(email: "a@example.invalid", password: "test-only", code: code)
            let body = try JSONDecoder().decode([String: String].self, from: #require(request.httpBody))
            #expect(body["authFactorToken"] == "ABCDE-12345")
        }
    }

    @Test func emailDistinguishesIncorrectAndExpiredCodes() throws {
        let response = try #require(HTTPURLResponse(url: HostedEmailLogin.endpoint, statusCode: 400, httpVersion: nil, headerFields: nil))
        for (code, failure) in [("InvalidToken", HostedEmailLogin.Failure.invalidCode),
                                ("ExpiredToken", .expiredCode), ("AuthenticationRequired", .rejected)] {
            let data = try JSONEncoder().encode(["error": code])
            #expect(throws: failure) { try HostedEmailLogin.check(response, data: data) }
        }
    }

    @Test func emailRejectsInvalidInputLocally() {
        #expect(throws: HostedEmailLogin.Failure.missingPassword) {
            try HostedEmailLogin.request(email: "a@example.invalid", password: "", code: "")
        }
        #expect(throws: HostedEmailLogin.Failure.invalidEmail) {
            try HostedEmailLogin.request(email: "a@", password: "abcd-efgh-ijkl-mnop", code: "")
        }
    }

    @Test func emailResponseHandlesChallengesAndRejectsRedirects() throws {
        func check(_ status: Int, url: URL = HostedEmailLogin.endpoint) throws {
            let http = try #require(HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil))
            try HostedEmailLogin.check(http, data: Data(#"{"error":"AuthFactorTokenRequired"}"#.utf8))
        }
        try check(200)
        #expect(throws: HostedEmailLogin.Failure.verificationRequired) { try check(401) }
        #expect(throws: HostedEmailLogin.Failure.limited) { try check(429) }
        #expect(throws: HostedEmailLogin.Failure.unavailable) { try check(307) }
        #expect(throws: HostedEmailLogin.Failure.unavailable) {
            try check(200, url: URL(string: "https://other.invalid")!)
        }
    }

    private func item(_ key: String, _ author: String, _ reason: String = "subscribed-post",
                      collection: String = "post", subject: String? = nil) -> NotificationView {
        let profile = ProfileViewBasic(did: author, handle: "user.example", displayName: "Same name")
        return NotificationView(uri: "at://\(author)/app.bsky.feed.\(collection)/\(key)", cid: key,
                                author: profile, reason: reason, reasonSubject: subject)
    }

    @Test func notificationBlurProtectsOnlyTheMedia() {
        typealias Policy = NotificationPreviewPolicy
        #expect(Policy.decide(restricted: false, sensitive: true, preference: .blurred, hasMedia: true) == .blurMedia)
        #expect(Policy.decide(restricted: false, sensitive: true, preference: .blurred, hasMedia: false) == .hidden)
        #expect(Policy.decide(restricted: false, sensitive: true, preference: .sfw, hasMedia: true) == .hidden)
        for mode in NsfwPreference.allCases {
            #expect(Policy.decide(restricted: true, sensitive: true, preference: mode, hasMedia: true) == .hidden)
            #expect(Policy.decide(restricted: false, sensitive: false, preference: mode, hasMedia: true) == .clear)
        }
    }

    @Test func notificationPreviewsUseActualImagesAndRespectRestrictions() {
        let alert = item("new", "did:plc:test")
        let url = "https://cdn.example/art.jpg"
        let images = EmbedView(images: [EmbedImageView(thumb: url)])
        let quote = EmbedRecordView(uri: "at://did:plc:test/app.bsky.feed.post/q", author: alert.author, embeds: [images])
        var post = PostView(uri: alert.uri, cid: alert.cid, author: alert.author, labels: [ATLabel(val: "graphic-media")])
        func preview(_ preference: NsfwPreference = .blurred, restricted: Bool = false) -> NotificationPreview {
            NotificationPreview(post: post, restricted: restricted, preference: preference)
        }
        for embed in [images, EmbedView(record: quote), EmbedView(external: EmbedExternalView(uri: "https://example.org", thumb: url)),
                      EmbedView(type: "app.bsky.embed.video#view", thumbnail: url)] {
            post.embed = embed
            #expect(preview().policy == .blurMedia)
            #expect(preview().media?.previewURL?.absoluteString == url)
            #expect(preview().usesFallback == (embed.images == nil))
            #expect(preview(.sfw).policy == .hidden)
            #expect(preview(.sfw).media == nil)
            #expect(preview(restricted: true).media == nil)
        }
        var muted = quote
        muted.author?.viewer = ViewerState(muted: true)
        post.embed = EmbedView(record: muted)
        #expect(preview().policy == .hidden)
        #expect(preview().media == nil)
    }

    @Test func notificationPagerSettlesAfterDragOrReversal() {
        #expect(NotificationPage.progress(offset: 195, width: 390) == 0.5)
        #expect(NotificationPage.progress(offset: 600, width: 390) == 1)
        #expect(NotificationPage.landing(offset: -15, width: 390) == .all)
        #expect(NotificationPage.landing(offset: 24, width: 390) == .all)
        #expect(NotificationPage.landing(offset: 194, width: 390) == .all)
        #expect(NotificationPage.landing(offset: 301, width: 390) == .mentions)
        #expect(NotificationPage.landing(offset: 390, width: 390) == .mentions)
        #expect(NotificationPage.landing(offset: 0, width: 0) == nil)
    }

    @Test func notificationsGroupOnlyAdjacentEvents() {
        let a = item("new", "did:plc:a")
        let b = item("other", "did:plc:b")
        let reply = item("reply", "did:plc:a", "reply", subject: a.uri)
        let old = item("old", "did:plc:a")
        let second = item("second", "did:plc:a")
        let groups = NotificationGroup.group([a, second, second, b, old, reply, a])
        #expect(groups.map(\.items) == [[a, second], [b], [old], [reply]])
        #expect(Set(groups.map(\.id)).count == groups.count)
        #expect(groups.first?.summary == "posted 2 times")
        #expect(reply.postURI == reply.uri)
    }

    @Test func eachSubscribedPostResolvesItsOwnThumbnail() throws {
        let photo = item("photo", "did:plc:a")
        let video = item("video", "did:plc:a")
        let images = EmbedView(images: [EmbedImageView(thumb: "https://cdn.example/art.jpg")])
        let clip = EmbedView(type: "app.bsky.embed.video#view", playlist: "https://cdn.example/v.m3u8",
                             thumbnail: "https://cdn.example/poster.jpg")
        let subjects = [
            photo.uri: PostView(uri: photo.uri, cid: photo.cid, author: photo.author, embed: images),
            video.uri: PostView(uri: video.uri, cid: video.cid, author: video.author, embed: clip)
        ]
        let group = try #require(NotificationGroup.group([video, photo]).first)
        let previews = group.items.compactMap { item in
            item.postURI.flatMap { subjects[$0] }.flatMap { PostMedia.from($0) }
        }
        #expect(previews.map(\.isVideo) == [true, false])
        #expect(previews.compactMap { $0.items.first?.thumbURL?.lastPathComponent } == ["poster.jpg", "art.jpg"])
    }

    @Test func previewsFetchOnlyDistinctPostRecords() {
        let a = item("p", "did:plc:a")
        let like = item("l", "did:plc:b", "like", collection: "like", subject: a.uri)
        let repost = item("r", "did:plc:b", "repost", collection: "repost", subject: a.uri)
        let follow = item("f", "did:plc:b", "follow", collection: "follow")
        #expect(like.postURI == a.uri)
        #expect(repost.postURI == a.uri)
        #expect(follow.postURI == nil)
        #expect(NotificationView.previewURIs([like, a, follow, repost]) == [a.uri])
        #expect(NotificationView.previewURIs([like, a, repost], excluding: { uri, _ in uri == a.uri }).isEmpty)
        for bad in ["", "at:///app.bsky.feed.post/a", a.uri + "/extra", "at://did:plc:a/app.bsky.feed.post/"] {
            var malformed = a
            malformed.uri = bad
            #expect(malformed.postURI == nil)
        }
    }
}


struct ForumPostPlanTests {
    @Test func boundaryAndEmpty() {
        let exact = String(repeating: "z", count: 300)
        #expect(ForumPostPlan(exact).parts == [exact])
        #expect(ForumPostPlan(exact + "z").parts.map(\.count) == [300, 1])
        #expect(ForumPostPlan(exact + "z").forcedBreak)
        #expect(ForumPostPlan("  \n ").parts == [""])
    }

    @Test func prefersParagraphsAndSentences() {
        let first = String(repeating: "word ", count: 35) + "done."
        let second = String(repeating: "short. ", count: 20) + "end."
        for separator in ["\n\n", "\n"] {
            #expect(ForumPostPlan(first + separator + second).parts == [first, second])
        }
        let words = String(repeating: "word ", count: 38) + "end"
        #expect(ForumPostPlan(first + " " + words).parts == [first, words])
    }

    @Test func graphemesAndUTF8() {
        let family = "👨‍👩‍👧‍👦"
        let src = String(repeating: family, count: 260)
        let plan = ForumPostPlan(src)
        #expect(plan.parts.count == 3)
        #expect(plan.parts.allSatisfy(ForumPostPlan.fits))
        #expect(plan.parts.joined() == src)
        #expect(ForumPostPlan("a" + String(repeating: "\u{301}", count: 1501)).issue != nil)
    }

    @Test func avoidsBrokenTokens() {
        for token in ["https://example.org/some-path?long=2", "@alice.bsky.social", "#longtopic", "||hidden words||"] {
            let lead = String(repeating: "a", count: 294)
            let split = ForumPostPlan(lead + " " + token)
            #expect(split.parts == [lead, token])
            #expect(!split.forcedBreak)
        }
        let impossible = "https://example.org/" + String(repeating: "x", count: 298)
        #expect(ForumPostPlan(impossible).issue != nil)
        #expect(ForumPostPlan(impossible).parts.isEmpty)
    }

    @Test func reservesSpoilerDelimiters() {
        let text = String(repeating: "a", count: 297)
        let parts = ForumPostPlan(text, spoiler: true).parts
        #expect(parts.map(\.count) == [296, 1])
        #expect(parts.allSatisfy { ForumPostPlan.fits("||" + $0 + "||") })
    }

    @Test func preservesLongProseAndEmoji() {
        let source = String(repeating: "Thanks 👩🏾‍🎨 for helping me with this idea. 新しい話です。\n", count: 160)
        let parts = ForumPostPlan(source).parts
        #expect(parts.allSatisfy { !$0.isEmpty && ForumPostPlan.fits($0) })
        #expect(parts.joined().filter { !$0.isWhitespace } == source.filter { !$0.isWhitespace })
    }
}

struct ComposerPlanningTests {
    @Test @MainActor func composerCounterIncludesSpoilersAndTracksTheActivePart() {
        var segment = ComposeScreen.Segment()
        #expect(segment.charactersRemaining(autoThread: false) == 300)
        segment.text = "👩🏽‍🎨"
        #expect(segment.charactersRemaining(autoThread: false) == 299)
        segment.mediaSensitive = true
        #expect(segment.charactersRemaining(autoThread: false) == 299)
        segment.hasSpoiler = true
        #expect(segment.charactersRemaining(autoThread: false) == 295)
        segment.text = String(repeating: "a", count: 296)
        #expect(segment.charactersRemaining(autoThread: false) == 0)
        segment.text += "b"
        #expect(segment.charactersRemaining(autoThread: false) == -1)
        #expect(segment.charactersRemaining(autoThread: true) == 295)
        segment.hasSpoiler = false
        #expect(segment.charactersRemaining(autoThread: false) == 3)
    }

    @Test @MainActor func segmentTracksEditsAndSpoilerToggles() {
        var segment = ComposeScreen.Segment(text: String(repeating: "a", count: 297))
        #expect(segment.plan.parts == [segment.text])
        segment.hasSpoiler.toggle()
        #expect(segment.plan.parts.map(\.count) == [296, 1])
        segment.text += "\nhttps://example.org/" + String(repeating: "b", count: 300)
        #expect(segment.plan.issue != nil)
        #expect(segment.postCount(autoThread: false) == 1)
        #expect(segment.postCount(autoThread: true) == 0)
        segment.text = "Restored text"
        #expect(segment.plan.issue == nil)
        #expect(segment.plan.parts == ["Restored text"])
        let draft = ComposeScreen.Segment(text: String(repeating: "a", count: 297), hasSpoiler: true)
        #expect(draft.plan.parts.map(\.count) == [296, 1])
        #expect(draft.postCount(autoThread: false) == 1)
        #expect(draft.postCount(autoThread: true) == 2)
        #expect(ComposeScreen.Segment(text: " \n ").postCount(autoThread: true) == 0)
    }

    @Test func firstWebLinkSkipsEmailAndStopsBeforeSecondLink() {
        #expect(RichText.firstLink(in: "contact person@example.com") == nil)
        let text = "person@example.com 👩🏽‍🎨 https://example.org/one https://example.org/two"
        #expect(RichText.firstLink(in: text)?.absoluteString == "https://example.org/one")
    }
}

@MainActor
struct ForumAndPagingRegressionTests {
    private func post(_ uri: String) -> PostView {
        PostView(uri: uri, cid: "1", author: ProfileViewBasic(did: "a", handle: "a.test"),
                 record: PostRecord(text: ""))
    }

    @Test func forumShowsEveryPhotoAndKeepsAltTextForTextMode() {
        var topic = post("images")
        topic.author.labels = [ATLabel(val: "artist")]
        topic.embed = EmbedView(images: [
            EmbedImageView(thumb: "https://example.org/a", alt: "Sketch"),
            EmbedImageView(fullsize: "https://example.org/b", alt: "Final")
        ])
        let preview = ForumPreview(topic)
        #expect(preview.title.isEmpty && preview.excerpt.isEmpty)
        #expect(preview.items.compactMap(\.alt) == ["Sketch", "Final"])
        #expect(ForumPreview(topic, textOnly: true).title == "Sketch\nFinal")
        topic.labels = [ATLabel(val: "nudity")]
        #expect(ForumPreview(topic, textOnly: true).title == "2 photos")
        #expect(ForumPreview(topic, textOnly: true).items.isEmpty)
        topic.record?.text = "Heading\nCaption"
        #expect(ForumPreview(topic).title == "Heading")
        #expect(ForumPreview(topic).excerpt == "Caption")
    }

    @Test func forumMembershipIgnoresHomeMediaMode() throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = AppSettings(defaults: defaults)
        let visibility = ForumVisibility([])
        let discussion = post("text-discussion")
        var photos = post("media-discussion")
        photos.embed = EmbedView(images: [EmbedImageView(thumb: "https://example.org/a")])

        for mode in [MediaMode.all, .media, .text] {
            settings.mediaMode = mode
            #expect(visibility.allows(discussion, settings: settings))
            #expect(visibility.allows(photos, settings: settings))
            #expect(ForumPreview(photos, textOnly: settings.textOnly).items.isEmpty == (mode == .text))
        }
    }

    @Test func forumAlbumsLeaveRoomForTheNextPhotoAndBoundRowHeight() {
        for width: CGFloat in [320, 390, 430, 768] {
            let slide = ForumAlbumLayout.slideWidth(width)
            #expect(width - slide - 6 >= 30)
            let square = width / ForumAlbumLayout.aspect(first: 1)
            #expect(abs(square - slide) < 0.01)
            for aspect in [0.2, 0.8, 1, 1.6, 4, .nan, .infinity] {
                let height = width / ForumAlbumLayout.aspect(first: aspect)
                #expect(height >= slide * 0.5 - 0.01 && height <= slide * 1.25 + 0.01)
            }
        }
    }

    @Test func forumShowsVideoWithoutPoster() {
        var topic = post("movie")
        topic.embed = EmbedView(type: "app.bsky.embed.video#view", playlist: "https://example.org/video.m3u8")
        let preview = ForumPreview(topic)
        #expect(preview.title.isEmpty)
        #expect(preview.items.first?.playlistURL?.lastPathComponent == "video.m3u8")
        #expect(ForumPreview(topic, textOnly: true).title == "Video")
    }

    @Test func mutedWordsRespectExpiryAndFollowing() throws {
        let rule = try #require(ForumMutedWord(.object(["value": .string("pic"),
            "actorTarget": .string("exclude-following"), "expiresAt": .string("2026-01-01T00:00:00Z")])))
        #expect(rule.matches("Picture", following: false, now: .distantPast))
        #expect(!rule.matches("Picture", following: true, now: .distantPast))
        #expect(!rule.matches("Picture", following: false, now: .distantFuture))
        #expect(ForumMutedWord(.object(["value": .string("")])) == nil)
    }

    @Test func savedPostsSurviveRemovalFromOneBoard() {
        func board(_ name: String, _ items: [String]) -> Artboard {
            Artboard(uri: name, did: "a", rkey: name, title: name, isPrivate: true, items: items, createdAt: "")
        }
        let first = board("one", ["A", "B"]), second = board("two", ["A", "C"])
        let index = BoardMembership([first, second])
        #expect(["A", "B", "C"].allSatisfy(index.contains))
        index.replace(first.items, with: [])
        #expect(index.contains("A"))
        #expect(!index.contains("B"))
        index.replace(second.items, with: [])
        #expect(!index.contains("A"))
        #expect(!index.contains("C"))
    }

    @Test func pageIndexPreservesOrderAndResets() {
        var index = PostPageIndex()
        let a = post("a"), b = post("b"), c = post("c")
        #expect(index.newPosts([b, a, b]) == [b, a])
        #expect(index.newPosts([b, c, a]) == [c])
        #expect(index.newPosts([a], reset: true) == [a])
        #expect(index.newPosts([b, a]) == [b])
    }
}

struct ForumBehaviorTests {
    @Test func communityIdentityFollowsDIDAndUsesBlueskyTags() throws {
        let did = "did:plc:abcdefghijklmnopqrstuvwx"
        let a = try AtmosphereDirectory.group(did: did, handle: "first.example", host: "groups.example")
        let b = try AtmosphereDirectory.group(did: did, handle: "second.example", host: "another.example")
        let c = try AtmosphereDirectory.group(did: "did:plc:bbbbbbbbbbbbbbbbbbbbbbbb", handle: "first.example", host: "groups.example")
        #expect(a.channel == b.channel)
        #expect(c.channel != a.channel)
        #expect(a.channel.count == 37)
        let record = PostRecord(tags: [a.channel], text: "A discussion")
        let encoded = try JSONEncoder().encode(record)
        let decoded = try JSONDecoder().decode(PostRecord.self, from: encoded)
        #expect(decoded.tags == [a.channel])
        #expect(decoded.text == "A discussion")
        #expect(AtmosphereDirectory.domain("host.example/path") == nil)
        #expect(AtmosphereDirectory.domain("user@host.example") == nil)
    }

    private let viewer = "did:plc:viewer"
    private let now = "2026-12-18T12:00:00Z"
    private let key = "3lwcmto4tck2h"

    private func topic() -> PostView {
        PostView(uri: "at://did:plc:abc/app.bsky.feed.post/123", cid: "cid",
                 author: ProfileViewBasic(did: "did:plc:abc", handle: "author.example"),
                 record: PostRecord(text: "Original", createdAt: "2018-03-02T10:00:00Z"))
    }

    @Test func forumSwitchesOnlyOwnedVotes() throws {
        let root = topic()
        let writes = try ForumDownvote.writes(post: root, owner: viewer, liked: "at://\(viewer)/app.bsky.feed.like/123",
                                               keys: [], choice: .down, now: now)
        #expect(writes.map { $0.string("collection") } == ["app.bsky.feed.like", "social.coves.feed.vote"])
        #expect(writes[0].string("rkey") == "123")
        #expect(writes[1]["rkey"] == nil)
        let record = try #require(writes[1]["value"])
        let vote = try #require(ForumDownvote.Vote("at://\(viewer)/social.coves.feed.vote/\(key)", record))
        #expect(vote.down && vote.subject == root.uri)
        #expect(ForumDownvote.Vote("at://\(viewer)/social.coves.feed.vote/invalid", record) == nil)
        let up = try ForumDownvote.writes(post: root, owner: viewer, liked: nil, keys: [key, key], choice: .up, now: now)
        #expect(up.count == 2)
        #expect(up.first?.string("rkey") == key)
        #expect(up.last?.string("collection") == "app.bsky.feed.like")
        let remove = try ForumDownvote.writes(post: root, owner: viewer, liked: nil, keys: [key], choice: .clear, now: now)
        #expect(remove.count == 1 && remove[0].string("rkey") == key)
        #expect(throws: URLError.self) {
            try ForumDownvote.writes(post: root, owner: viewer, liked: "at://did:plc:other/app.bsky.feed.like/123",
                                     keys: [], choice: .down, now: now)
        }
    }

    @Test func voteIndexHydratesNewestFirstWithFallbackForDeletedRecords() async throws {
        let root = topic()
        let down = try #require(try ForumDownvote.writes(post: root, owner: viewer, liked: nil, keys: [], choice: .down, now: now).first?["value"])
        let newest = "3lwcmto4tck2z"
        let keys = Array("abcdefghijklmnopqrstuvwxy").map { "3lwcmto4tck2" + String($0) } + [newest, newest]
        var requests = [String]()
        let count = try await ForumVoteIndex.count(root.uri, excluding: viewer) { _ in
            .init(records: keys.map { .init(did: "did:plc:a", collection: ForumDownvote.collection, rkey: $0) }, cursor: nil)
        } resolve: { uri in
            requests.append(String(uri.suffix(13)))
            return uri.hasSuffix(newest) ? nil : down
        }
        #expect(count == 1)
        #expect(requests == [newest, "3lwcmto4tck2y"])
    }

    @Test func forumIndexChecksDirectionSubjectAndLatestPerAccount() async throws {
        let root = topic()
        let type = ForumDownvote.collection
        let writes = try ForumDownvote.writes(post: root, owner: viewer, liked: nil, keys: [], choice: .down, now: now)
        let down = try #require(writes.first?["value"])
        var fields = try #require(down.objectValue)
        fields["direction"] = .string("up")
        let up = JSONValue.object(fields)
        let count = try await ForumVoteIndex.count(root.uri, excluding: viewer) { cursor in
            if cursor == nil {
                return .init(records: ["did:plc:a", "did:plc:b", viewer].map { .init(did: $0, collection: type, rkey: key) }, cursor: "2")
            }
            return .init(records: [.init(did: "did:plc:b", collection: type, rkey: "3lwcmto4tck2i"),
                                   .init(did: "did:plc:a", collection: type, rkey: key)], cursor: nil)
        } resolve: { uri in uri.hasSuffix("2i") ? up : down }
        #expect(count == 1)
    }

    @Test func livingThreadIncludesEarlyLinksAndRecentSolutionsOnlyFromSameRoot() throws {
        let root = topic()
        let ref = StrongRef(uri: root.uri, cid: root.cid)
        var project = root
        project.record?.facets = [Facet(index: .init(byteStart: 0, byteEnd: 8),
            features: [FacetFeature(type: "app.bsky.richtext.facet#link", uri: "https://tangled.org/tangled.org/core")])]
        var solution = root
        solution.uri += "a"
        solution.record = PostRecord(text: "[Solution] Fix the dependency", createdAt: now, reply: ReplyRef(root: ref, parent: ref))
        var other = solution
        other.uri += "b"
        other.record?.reply?.root.uri += "elsewhere"
        let entries = ThreadContribution.collect(root: root.uri, posts: [project, other, solution, solution])
        #expect(entries.map(\.kind) == [.solution, .project])
        #expect(entries.first?.text == "Fix the dependency")
        #expect(entries.last?.links.first?.host == "tangled.org")
        #expect(ThreadContribution.reference(solution, kind: .resource) == "[Resource] https://bsky.app/profile/did:plc:abc/post/123a")
        #expect(TangledProject(URL(string: "https://tangled.org.example/one.test/project")!) == nil)
        #expect(LichenPage(URL(string: "https://lichen.wiki/@test.example/guide/home")!)?.slug == "home")
    }

    @Test func highlightsCreditOnlyVisibleOriginalReplies() throws {
        let root = topic()
        var source = root
        source.uri += "a"
        let ref = StrongRef(uri: root.uri, cid: root.cid)
        source.record = PostRecord(text: "Old solution", reply: ReplyRef(root: ref, parent: ref))
        var highlight = source
        highlight.uri += "b"
        let reference = try #require(ThreadContribution.reference(source, kind: .solution))
        highlight.record?.text = reference
        let shown = ThreadContribution.collect(root: root.uri, posts: [root, source, highlight])
        #expect(shown.first?.highlighted?.uri == source.uri)
        let removed = ThreadContribution.collect(root: root.uri, posts: [root, highlight])
        #expect(removed.first?.highlighted == nil)
    }

    @Test func wikiRevisionPreservesParentAndFirstWriteIsAtomic() throws {
        let wiki = "at://\(viewer)/wiki.lichen.wiki/example"
        let initial = try LichenPage.writes(wiki: wiki, did: viewer, original: nil, slug: "new", title: "Title", body: "Body", now: now)
        let noteKey = try #require(initial[0].string("rkey"))
        #expect(noteKey.count == 13)
        let uri = "at://\(viewer)/wiki.lichen.note/\(noteKey)"
        #expect(initial[1]["value"]?.string("noteRef") == uri)
        #expect(initial[1]["value"]?["parentRevision"] == nil)
        let head = "at://\(viewer)/wiki.lichen.noteRevision/\(key)"
        let original = JSONValue.object(["uri": .string(uri), "wiki": .string(wiki), "slug": .string("new"), "latestRevisionUri": .string(head)])
        let edit = try LichenPage.writes(wiki: wiki, did: viewer, original: original, slug: "new", title: "Title", body: "New", now: now)
        #expect(edit.count == 1)
        #expect(edit[0]["value"]?.string("parentRevision") == head)
        #expect(edit[0]["value"]?.string("diffFormat") == "full-text")
    }

    @Test func forumSharedScoreAffectsTopAndMixed() {
        let a = ForumCandidate(id: "a", created: .now, activity: .now, likes: 7, replies: 1, watched: false, joined: false, vote: 0, downvotes: 9)
        let b = ForumCandidate(id: "b", created: .now, activity: .now, likes: 2, replies: 1, watched: false, joined: false, vote: 0, downvotes: 1)
        #expect(a.score == -2)
        #expect(ForumCandidate.ordered([a, b], by: .votes) == ["b", "a"])
        #expect(ForumCandidate.ordered([a, b], by: .mix) == ["b", "a"])
    }

    @Test func forumMixBalancesDiscoveryAndOldDiscussions() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        func topic(_ id: String, days: Double, likes: Int = 0, replies: Int = 0,
                   watched: Bool = false, joined: Bool = false, vote: Int = 0, bumped: Bool = false) -> ForumCandidate {
            let created = now.addingTimeInterval(-days * 86400)
            return ForumCandidate(id: id, created: created, activity: bumped ? now : created,
                                  likes: likes, replies: replies, watched: watched, joined: joined, vote: vote)
        }
        let old = topic("old", days: 900, likes: 90)
        let topics = [
            topic("watch", days: 380, replies: 75, watched: true, bumped: true),
            topic("top", days: 5, likes: 100), topic("community", days: 2, joined: true),
            topic("new", days: 1), old, topic("lowered", days: 0, likes: 200, vote: -1)
        ]
        #expect(ForumCandidate.ordered(topics + [old], by: .mix, now: now) == ["watch", "top", "community", "new", "old", "lowered"])
        #expect(ForumCandidate.ordered(topics, by: .votes).prefix(2) == ["top", "old"])
        #expect(ForumCandidate.ordered(topics, by: .archive).first == "old")
        #expect(ForumCandidate.ordered(topics, by: .active).first == "watch")
        #expect(ForumCandidate.ordered(topics, by: .replies).first == "watch")
        for sort in ForumOrder.allCases {
            #expect(ForumCandidate.ordered(topics.reversed(), by: sort, now: now) == ForumCandidate.ordered(topics, by: sort, now: now))
            #expect(ForumCandidate.ordered([], by: sort).isEmpty)
            let copies = [old, topic("old", days: 1, vote: -1), topics[5]]
            #expect(ForumCandidate.ordered(topics + copies, by: sort, now: now) ==
                    ForumCandidate.ordered(topics, by: sort, now: now))
        }
    }

    @Test @MainActor func forumCommunityNamesMatchComposer() {
        let body = "Idea #GameDev #gamedev #アート"
        let record = PostRecord(text: body, facets: RichText.localFacets(in: body))
        let post = PostView(uri: "topic", cid: "1", author: ProfileViewBasic(did: "a", handle: "a.test"), record: record)
        #expect(ForumCommunity.tags(post) == ["gamedev", "アート"])
        #expect(ForumCommunity.name(" #GameDev ") == "gamedev")
        #expect(ForumCommunity.name("#two words") == nil)
        #expect(ForumCommunity.name("#") == nil)
        #expect(ForumCommunity.name(String(repeating: "a", count: 65)) == nil)
    }

    @Test @MainActor func forumInterestsMigrateAndStayAccountLocal() throws {
        let name = "ForumInterestsTests-" + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let original = ForumWatch(account: "a", defaults: defaults)
        original.setWatched(true, for: original.ticket("watched"))
        let key = "AppleSky.forum.v1.a"
        let data = try #require(defaults.data(forKey: key))
        var legacy = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        legacy.removeValue(forKey: "interests")
        defaults.set(try JSONSerialization.data(withJSONObject: legacy), forKey: key)
        let watch = ForumWatch(account: "a", defaults: defaults)
        #expect(watch.contains("watched"))
        #expect(watch.interests.joined.isEmpty)
        watch.toggleCommunity("art")
        watch.setVote(1, for: "one")
        watch.setVote(1, for: "two")
        watch.setVote(-1, for: "one")
        let restored = ForumWatch(account: "a", defaults: defaults)
        #expect(restored.interests.joined == ["art"])
        #expect(restored.interests.favorites == ["two"])
        #expect(restored.interests.votes["one"] == -1)
        #expect(restored.contains("watched"))
        #expect(!restored.contains("two"))
        let other = ForumWatch(account: "b", defaults: defaults)
        #expect(other.interests.joined.isEmpty && other.interests.votes.isEmpty)
        restored.setVote(0, for: "one")
        restored.toggleCommunity("art")
        #expect(restored.interests.votes["one"] == nil && restored.interests.joined.isEmpty)
    }

    @Test @MainActor func forumPreviewSeparatesTitleAndExcerpt() {
        let author = ProfileViewBasic(did: "a", handle: "a.test")
        func preview(_ text: String) -> ForumPreview {
            ForumPreview(PostView(uri: "topic", cid: "1", author: author, record: PostRecord(text: text)))
        }
        let multi = preview("  A new topic\n\nWhat do you think?  ")
        #expect(multi.title == "A new topic")
        #expect(multi.excerpt == "What do you think?")
        #expect(preview("A short post.").excerpt.isEmpty)
        let body = String(repeating: "Here is the rest. ", count: 7)
        let long = preview("How did you learn to draw? " + body)
        #expect(long.title == "How did you learn to draw?")
        #expect(long.excerpt == body.trimmingCharacters(in: .whitespaces))
    }

    @Test @MainActor func forumCachesOnlyCurrentVisibleSnapshots() throws {
        let name = "CachedForum-" + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let watch = ForumWatch(account: "one", defaults: defaults)
        let date = Date()
        watch.setWatched(true, for: watch.ticket("topic"))
        let ticket = watch.ticket("topic")
        let root = PostView(uri: "topic", cid: "1", author: ProfileViewBasic(did: "a", handle: "a.test"))
        let thread = SavedThread(root: root, replyCount: 0, lastActivity: date, latestReply: nil)
        let tree = ThreadView()
        tree.post = root
        watch.updatePreferences([])
        watch.remember(thread, for: ticket, mode: "safe", tree: tree, hidden: ["removed"], now: date)
        watch.setPinned(true, for: "topic")
        #expect(watch.cached(ticket, mode: "safe", now: date.addingTimeInterval(299))?.thread == thread)
        #expect(watch.cached(ticket, mode: "safe", now: date.addingTimeInterval(300)) == nil)
        #expect(watch.cached(ticket, mode: "other") == nil)
        #expect(watch.conversation(ticket, mode: "safe")?.hidden == ["removed"])
        watch.updatePreferences([.string("changed")])
        #expect(watch.cached(ticket, mode: "safe") == nil)
        watch.remember(thread, for: ticket, mode: "safe", tree: tree, hidden: [])
        watch.finishComment(ticket, confirmed: ForumActivity(reply: "reply", at: date))
        #expect(watch.conversation(ticket, mode: "safe") == nil)
        watch.remember(thread, for: ticket, mode: "safe", tree: tree, hidden: [])
        watch.setWatched(false, for: ticket)
        watch.setWatched(true, for: watch.ticket("topic"))
        #expect(watch.cached(watch.ticket("topic"), mode: "safe") == nil)
        watch.invalidate()
        #expect(watch.preferences == nil)
    }

    @Test func forumAuthorStaysWithItsMessageAndStopsBeforeTheEditor() {
        func position(_ y: CGFloat, body: CGFloat = 900, author: CGFloat = 140) -> CGFloat {
            y + ForumAuthorLayout.offset(top: y, body: body, author: author)
        }
        #expect(position(80) == 80)
        #expect(position(-12) == 0)
        #expect(position(-760) == 0)
        #expect(position(-790) == -30)
        #expect(position(-900) == -140)
        #expect(position(-42, body: 140) == -42)
        #expect(position(-42, body: 0) == -42)
        #expect(position(-790, author: 190) == -80)
    }

    @Test func forumOrdersVisibleMessagesAndQuotesOnlyTheirParents() throws {
        let a = ProfileViewBasic(did: "a", handle: "a.test")
        let b = ProfileViewBasic(did: "b", handle: "b.test")
        let root = PostView(uri: "topic", cid: "0", author: a)
        let start = StrongRef(uri: root.uri, cid: root.cid)
        func reply(_ id: String, by author: ProfileViewBasic, to parent: String) -> ThreadView {
            let node = ThreadView()
            let ref = StrongRef(uri: parent, cid: parent)
            node.post = PostView(uri: id, cid: id, author: author,
                                 record: PostRecord(reply: ReplyRef(root: start, parent: ref)))
            return node
        }
        let first = reply("1", by: b, to: root.uri)
        let second = reply("2", by: a, to: root.uri)
        let last = reply("3", by: a, to: "1")
        first.replies = [last]
        let hidden = reply("4", by: b, to: root.uri)
        hidden.replies = [reply("5", by: b, to: "4")]
        func postDate(_ node: ThreadView) -> Date {
            let seconds = Double(node.post?.uri ?? "") ?? 0
            return Date(timeIntervalSince1970: seconds)
        }
        let list = ForumSummary<ThreadView>(
            root: root.uri, replies: [hidden, second, first, second],
            id: { $0 === hidden ? "" : ($0.post?.uri ?? "") },
            date: postDate, children: { $0.replies ?? [] })
        let topic = ForumTranscript(root: root, summary: list)
        #expect(topic.posts.map(\.uri) == ["topic", "1", "2", "3"])
        #expect(topic.positions["3"] == 3)
        #expect(topic.contributions == ["a": 3, "b": 1])
        let nested = try #require(last.post)
        let direct = try #require(first.post)
        #expect(topic.quotedParent(of: nested)?.uri == direct.uri)
        #expect(topic.quotedParent(of: direct) == nil)
        let orphan = try #require(reply("6", by: a, to: "4").post)
        #expect(topic.quotedParent(of: orphan) == nil)
    }

    @Test func forumStartsWithOneAuthorAndNoReplies() {
        let root = PostView(uri: "root", cid: "0", author: ProfileViewBasic(did: "a", handle: "a.test"))
        let empty = ForumSummary<ThreadView>(root: root.uri, replies: [], id: { _ in "" },
                                             date: { _ in .distantPast }, children: { _ in [] })
        let topic = ForumTranscript(root: root, summary: empty)
        #expect(topic.posts == [root])
        #expect(topic.contributions["a"] == 1)
        #expect(topic.quotedParent(of: root) == nil)
    }

    @Test func forumPreviewAndSearchUseTheSameVisibleReply() throws {
        func post(_ id: String, _ name: String?, _ text: String) -> PostView {
            PostView(uri: id, cid: id, author: ProfileViewBasic(did: id, handle: id + ".example", displayName: name),
                     record: PostRecord(text: text))
        }
        let root = post("root", "Starter", "Topic")
        let parent = post("parent", "Earlier", "Old")
        let last = post("last", "Final Artist", "Recent message")
        let hidden = post("muted", "Filtered", "Hidden")
        let summary = ForumSummary(root: root.uri, replies: [parent, hidden],
            id: { $0.uri == hidden.uri ? "" : $0.uri },
            date: { Date(timeIntervalSince1970: $0.uri == parent.uri ? 1 : 2) },
            children: { $0.uri == parent.uri ? [last] : [] })
        let thread = SavedThread(root: root, replyCount: summary.replyCount,
                                 lastActivity: try #require(summary.activity.date), latestReply: summary.latest)
        #expect(thread.replyCount == 2)
        #expect(thread.latestReply?.author.name == "Final Artist")
        #expect(thread.latestReply?.text == "Recent message")
        for term in ["Topic", "Starter", "@root.example", "final artist", "@LAST.example", "recent message"] {
            #expect(thread.matches(term))
        }
        #expect(!thread.matches("Filtered"))
        #expect(!thread.matches("Earlier"))
    }

    @Test func forumHandlesMissingNamesAndQuietTopics() {
        let author = ProfileViewBasic(did: "a", handle: "artist.example", displayName: "  ")
        let root = PostView(uri: "topic", cid: "topic", author: author)
        let topic = SavedThread(root: root, replyCount: 0, lastActivity: .distantPast, latestReply: nil)
        #expect(topic.latestReply == nil)
        #expect(topic.matches("@artist.example"))
        #expect(!topic.matches("absent"))
        let reply = PostView(uri: "reply", cid: "reply", author: author)
        let active = SavedThread(root: root, replyCount: 1, lastActivity: .now, latestReply: reply)
        #expect(active.latestReply?.author.name == "@artist.example")
    }

    @Test @MainActor func savedImportIsPerAccountAndDoesNotUndoUnwatch() throws {
        let name = "ImportFixture-" + UUID().uuidString
        let d = try #require(UserDefaults(suiteName: name))
        defer { d.removePersistentDomain(forName: name) }
        let key = "AppleSky.forum.v1.a"
        d.set(Data(#"{"prior":{"latest":{"ids":[]},"unread":true,"pinned":true}}"#.utf8), forKey: key)
        d.set(["one", "two"], forKey: "board")
        let watch = ForumWatch(account: "a", defaults: d)
        #expect(watch.needsSavedImport && watch.isPinned("prior"))
        let before = watch.revision
        watch.setWatched(true, for: watch.ticket("skip"))
        watch.setWatched(false, for: watch.ticket("skip"))
        watch.importSavedThreads(["late"], expectedRevision: before)
        #expect(watch.needsSavedImport && !watch.contains("late"))
        let reopened = ForumWatch(account: "a", defaults: d)
        reopened.importSavedThreads(["prior", "root", "root", "skip", ""], expectedRevision: reopened.revision)
        #expect(reopened.roots == ["prior", "root"])
        #expect(reopened.isPinned("prior") && reopened.isUnread("prior"))
        let ticket = reopened.ticket("root")
        reopened.receive(ForumActivity(reply: "past", at: Date(timeIntervalSince1970: 100)), for: ticket)
        #expect(!reopened.isUnread("root"))
        reopened.receive(ForumActivity(reply: "new", at: Date(timeIntervalSince1970: 110)), for: ticket)
        #expect(reopened.isUnread("root"))
        reopened.setWatched(false, for: ticket)
        let again = ForumWatch(account: "a", defaults: d)
        again.importSavedThreads(["root"], expectedRevision: again.revision)
        #expect(!again.needsSavedImport && again.roots == ["prior"])
        #expect(d.stringArray(forKey: "board") == ["one", "two"])
        let other = ForumWatch(account: "b", defaults: d)
        #expect(other.needsSavedImport && other.roots.isEmpty)
        other.invalidate(); other.importSavedThreads(["wrong"], expectedRevision: other.revision)
        #expect(ForumWatch(account: "b", defaults: d).needsSavedImport)
    }

    @Test func legacyListMatchesOldBoardOrderAndLimit() {
        let items = [["a", "a", "b"], ["a"] + (0..<50).map(String.init)]
        #expect(ForumLegacy.candidates(items) == ["a", "b"] + (0..<38).map(String.init))
        #expect(ForumLegacy.candidates([]).isEmpty)
    }

    @Test @MainActor func confirmedReplyTimestampDoesNotCreateFalseUnread() throws {
        let name = "OwnFixture-" + UUID().uuidString
        let d = try #require(UserDefaults(suiteName: name))
        defer { d.removePersistentDomain(forName: name) }
        let watch = ForumWatch(account: "test", defaults: d)
        watch.finishComment(watch.ticket("topic"), confirmed: ForumActivity(reply: "mine", at: Date(timeIntervalSince1970: 9)))
        let ticket = watch.ticket("topic")
        var incoming = ForumActivity(reply: "mine", at: Date(timeIntervalSince1970: 10))
        watch.receive(incoming, for: ticket)
        #expect(!watch.isUnread("topic"))
        incoming.merge(ForumActivity(reply: "other", at: Date(timeIntervalSince1970: 10)))
        watch.receive(incoming, for: ticket)
        #expect(watch.isUnread("topic"))
    }

    @Test @MainActor func watchLifecycle() throws {
        let name = "ForumFixture-" + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        defaults.set(["saved"], forKey: "board")
        let a = ForumWatch(account: "a", defaults: defaults)
        let started = a.ticket("topic")
        a.finishComment(started, confirmed: nil)
        #expect(a.roots.isEmpty)
        let own = ForumActivity(reply: "mine", at: Date(timeIntervalSince1970: 12))
        a.finishComment(started, confirmed: own)
        #expect(a.roots == ["topic"])
        #expect(!a.isUnread("topic"))
        let active = a.ticket("topic")
        a.receive(ForumActivity(reply: "other", at: Date(timeIntervalSince1970: 12)), for: active)
        #expect(a.isUnread("topic"))
        let seen = try #require(a.snapshot(active))
        a.receive(ForumActivity(reply: "newer", at: Date(timeIntervalSince1970: 13)), for: active)
        a.markSeen([seen]); #expect(a.isUnread("topic"))
        a.setPinned(true, for: "topic")
        let b = ForumWatch(account: "b", defaults: defaults)
        #expect(b.roots.isEmpty)
        b.finishComment(active, confirmed: own); #expect(b.roots.isEmpty)
        let restored = ForumWatch(account: "a", defaults: defaults)
        #expect(restored.isPinned("topic") && restored.isUnread("topic"))
        a.setWatched(false, for: active)
        a.finishComment(active, confirmed: own); a.finishComment(started, confirmed: own)
        #expect(a.roots.isEmpty && !a.isPinned("topic"))
        #expect(ForumWatch(account: "a", defaults: defaults).roots.isEmpty)
        #expect(defaults.stringArray(forKey: "board") == ["saved"])
        let signout = a.ticket("late"); a.invalidate(); a.finishComment(signout, confirmed: own)
        #expect(a.roots.isEmpty)
    }

    @Test @MainActor func beyondFortyAndTies() throws {
        let name = "ForumFixture-" + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let a = ForumWatch(account: "a", defaults: defaults)
        for i in 0...50 { a.setWatched(true, for: a.ticket(String(i))) }
        #expect(a.roots.count == 51)
        let t = a.ticket("50")
        a.receive(ForumActivity(reply: "1", at: Date(timeIntervalSince1970: 10)), for: t)
        a.markSeen([try #require(a.snapshot(t))]); #expect(!a.isUnread("50"))
        a.receive(ForumActivity(reply: "2", at: Date(timeIntervalSince1970: 10)), for: t)
        #expect(a.isUnread("50"))
        a.finishComment(t, confirmed: ForumActivity(reply: "own", at: Date(timeIntervalSince1970: 11)))
        #expect(a.isUnread("50"))
        a.markSeen([try #require(a.snapshot(t))]); #expect(!a.isUnread("50"))
    }

    @Test func activityOrder() {
        struct Node { let id: String; let stamp: Double; var children: [Node] = [] }
        let deep = Node(id: "deep", stamp: 90)
        let tree = Node(id: "b", stamp: 4, children: [deep, Node(id: "root", stamp: 500)])
        let summary = ForumSummary(root: "root", replies: [tree, deep, Node(id: "a", stamp: 90)], id: { $0.id }, date: { Date(timeIntervalSince1970: $0.stamp) }, children: { $0.children })
        #expect(summary.latest?.id == "a")
        #expect(summary.activity.ids == ["deep", "a"])
        #expect(summary.replyCount == 3)
        let rows = [ForumRank(id: "none", reply: nil, created: 500, count: 0), ForumRank(id: "x", reply: 5, created: 2, count: 10), ForumRank(id: "b", reply: 90, created: 1, count: 2), ForumRank(id: "a", reply: 90, created: 1, count: 2)]
        #expect(rows.sorted(by: ForumRank.latest).map(\.id) == ["a", "b", "x", "none"])
        #expect(rows.sorted(by: ForumRank.most).first?.id == "x")
    }
}

struct NotificationAndTrendTests {
    @Test func incompleteItemsDoNotDiscardValidTrendingPosts() throws {
        let payload = #"""
        {"cursor":"next","feed":[
          {"post":{"uri":"a","cid":"1","author":{"did":"a","handle":"a.test"}}},
          {"post":{"uri":"missing","author":{"did":"b"}}},null,
          {"post":{"uri":"c","cid":"3","author":{"did":"c","handle":"c.test"}}}
        ]}
        """#
        let result = try JSONDecoder().decode(BskyAPI.FeedPage.self, from: Data(payload.utf8))
        #expect(result.cursor == "next")
        #expect(result.skippedRecords == 2)
        #expect(result.feed.map(\.post.uri) == ["a", "c"])
        #expect(throws: DecodingError.self) {
            try JSONDecoder().decode(BskyAPI.FeedPage.self, from: Data("{}".utf8))
        }
    }

    @Test func trendingKeepsGoodPagesAndStopsOnRepeatedCursor() async throws {
        let page = BskyAPI.FeedPage(cursor: "next", feed: [entry("one", 2)])
        let malformed = Data(#"{"cursor":"next","feed":[{}]}"#.utf8)
        let partial = try await BskyAPI.trendingPages { cursor in
            if cursor == nil { return page }
            return try JSONDecoder().decode(BskyAPI.FeedPage.self, from: Data("{}".utf8))
        }
        #expect(partial == page.feed)
        let recovered = try await BskyAPI.trendingPages { cursor in
            if cursor == nil { return try JSONDecoder().decode(BskyAPI.FeedPage.self, from: malformed) }
            return page
        }
        #expect(recovered == page.feed)
        do {
            _ = try await BskyAPI.trendingPages { cursor in
                if cursor == nil { return page }
                throw CancellationError()
            }
            Issue.record("Cancellation was swallowed")
        } catch is CancellationError {}
    }

    @MainActor @Test func notificationsReuseUnchangedPreviewsAndRespectAccountSwitches() {
        let router = Router()
        let cache = router.notificationCache
        let now = Date()
        let event = NotificationView(uri: "at://did:plc:a/app.bsky.feed.post/first", cid: "1", author: a, reason: "reply")
        let post = PostView(uri: event.uri, cid: event.cid, author: a)
        var snapshot = cache.snapshot(for: .all)
        #expect(snapshot.needsRefresh(version: cache.version))
        snapshot.apply([event], posts: [post], stream: .all, next: nil, returned: "page2",
                       reuse: false, version: cache.version, now: now)
        cache.remember(snapshot, for: .all)
        let reopened = cache.snapshot(for: .all)
        #expect(reopened.cursor == "page2")
        #expect(reopened.index.contains(event))
        #expect(!reopened.needsRefresh(version: cache.version, now: now.addingTimeInterval(59)))
        #expect(reopened.needsRefresh(version: cache.version, now: now.addingTimeInterval(60)))
        #expect(!reopened.canReusePreviews(now: now.addingTimeInterval(300)))
        #expect(reopened.missing([event], stream: .all, reuse: true).isEmpty)
        #expect(reopened.missing([event], stream: .all, reuse: false) == [post.uri])
        var edited = event
        edited.cid = "2"
        #expect(reopened.missing([edited], stream: .all, reuse: true) == [post.uri])
        snapshot.apply([edited], posts: [], stream: .all, next: nil, returned: nil, reuse: true, version: 0)
        #expect(snapshot.subjects.isEmpty)
        edited.reason = "subscribed-post"
        #expect(reopened.missing([edited], stream: .all, reuse: false).isEmpty)
        #expect(reopened.missing([edited], stream: .newPosts, reuse: false) == [edited.uri])
        #expect(cache.snapshot(for: .mentions).events.isEmpty)
        cache.invalidate()
        #expect(reopened.needsRefresh(version: cache.version, now: now))
        router.restore(for: "other", from: URL(fileURLWithPath: "/missing-\(UUID())"))
        #expect(router.notificationCache.snapshot(for: .all).events.isEmpty)
    }

    @Test func notificationUpdatesPreserveOnlyContinuousPages() {
        func event(_ key: String) -> NotificationView {
            NotificationView(uri: "at://did:plc:a/app.bsky.feed.post/" + key, cid: key, author: a, reason: "reply")
        }
        var data = NotificationSnapshot()
        data.apply([event("b")], posts: [], stream: .all, next: nil, returned: "2", reuse: false, version: 0)
        data.apply([event("c")], posts: [], stream: .all, next: "2", returned: "3", reuse: true, version: 0)
        data.apply([event("a"), event("b")], posts: [], stream: .all, next: nil, returned: "new", reuse: true, version: 1)
        #expect(data.events.map(\.cid) == ["a", "b", "c"])
        #expect(data.cursor == "3")
        data.apply([event("x")], posts: [], stream: .all, next: nil, returned: "gap", reuse: true, version: 2)
        #expect(data.events.map(\.cid) == ["x"])
        #expect(data.cursor == "gap")
        #expect(!data.index.contains(event("c")))
    }

    #if !targetEnvironment(macCatalyst)
    // The headless Catalyst runner has no application or window scene.
    @MainActor @Test func scrollingMenuAttachesToItsHostingControllersViewHierarchy() throws {
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        let owner = UIViewController()
        let page = UIViewController()
        window.rootViewController = owner
        owner.loadViewIfNeeded()
        if owner.view.superview == nil { window.addSubview(owner.view) }
        owner.view.frame = window.bounds
        owner.addChild(page)
        page.view.frame = window.bounds
        owner.view.addSubview(page.view)
        page.didMove(toParent: owner)
        window.layoutIfNeeded()
        let anchor = MenuSource(frame: CGRect(x: 320, y: 530, width: 44, height: 44))
        page.view.addSubview(anchor)

        for _ in 0..<2 {
            anchor.configure(content: AnyView(Text("Post tools")), width: 256, close: {})
            anchor.layoutSubviews()
            let menu = try #require(owner.children.first { $0 !== page })
            let view = try #require(menu.viewIfLoaded)
            #expect(view.isDescendant(of: owner.view))
            #expect(view.superview is UIScrollView)
            anchor.removePanel()
            #expect(owner.children == [page])
            #expect(view.superview == nil)
        }
    }

    #endif

    @Test func menuLeavesTheTriggerVisibleAndStaysInsideSafeArea() {
        let safe = CGRect(x: 0, y: 54, width: 390, height: 744)
        for x in [10, 165, 335] {
            for y in [60, 420, 750] {
                let button = CGRect(x: x, y: y, width: 44, height: 44)
                let menu = MenuPlacement(anchor: button, safe: safe, width: 256)
                #expect(safe.contains(menu.frame))
                #expect(!button.intersects(menu.frame))
                #expect(menu.above == (button.midY > safe.midY))
            }
        }
    }

    @Test func openingNotificationsClearsOnlyTheirHighlightsAcrossCachedLists() {
        let reply = NotificationView(uri: "post", cid: "1", author: a, reason: "reply", isRead: false)
        let other = NotificationView(uri: "post", cid: "1", author: a, reason: "mention", isRead: false)
        let like = NotificationView(uri: "like", cid: "2", author: b, reason: "like", isRead: false)
        let follow = NotificationView(uri: "follow", cid: "3", author: b, reason: "follow", isRead: true)
        var reads = NotificationReads()
        let start = reads.revision
        reads.applyBadge(3, requestedAt: start)
        reads.markOpened([reply, reply, follow])
        #expect(!reads.unread(reply))
        #expect(reads.unread(other))
        #expect(!reads.unread(follow))
        #expect(reads.badge == 2)
        reads.applyBadge(3, requestedAt: start)
        #expect(reads.badge == 2)
        reads.markOpened([other, like])
        #expect(reads.badge == 0)
        #expect(!reads.unread(like))
        #expect(NotificationReads().unread(reply))
    }

    @Test func openingInboxClearsBadgeWithoutErasingIndividualUnreadRows() {
        var reads = NotificationReads()
        let version = reads.revision
        reads.applyBadge(5, requestedAt: version)
        reads.clearBadge()
        reads.applyBadge(7, requestedAt: version)
        #expect(reads.badge == 0)
        let item = NotificationView(uri: "1", cid: "1", author: a, reason: "reply", isRead: false)
        #expect(reads.unread(item))
        reads.markOpened([item])
        #expect(reads.badge == 0)
    }

    @Test func olderPagesRequireForwardMotionAndStopAfterOneRequest() {
        var paging = NotificationPaging()
        let initialLayout = paging.advance(from: 0, to: 5)
        #expect(!initialLayout)
        paging.beginScroll()
        #expect(NotificationPaging.position(offset: -50, remaining: 0) == 0)
        #expect(NotificationPaging.position(offset: 400, remaining: 300) == 0)
        let backward = paging.advance(from: 12, to: 10)
        #expect(!backward)
        let shortList = paging.advance(from: 0, to: NotificationPaging.position(offset: 16, remaining: -60))
        #expect(shortList)
        let sameGesture = paging.advance(from: 2, to: 12)
        #expect(!sameGesture)
        paging.beginScroll()
        let nearEnd = paging.advance(from: 0, to: NotificationPaging.position(offset: 600, remaining: 85))
        #expect(nearEnd)
        paging.endScroll()
        let afterStop = paging.advance(from: 0, to: 20)
        #expect(!afterStop)
    }

    @Test func notificationLabelsStayCompact() {
        let reply = NotificationView(uri: "post", cid: "1", author: a, reason: "reply",
                                     indexedAt: "2020-02-14T12:00:00Z")
        #expect(reply.shortActivity == "Replied to you")
        #expect(reply.activityLabel == "Replied to your post")
        #expect(!reply.compactTime.contains("2020"))
    }

    private let a = ProfileViewBasic(did: "a", handle: "a.test", displayName: "Artist")
    private let b = ProfileViewBasic(did: "b", handle: "b.test", displayName: "Artist")

    @Test func newPostsBundleAcrossAuthorsAndPagesOnlyInTheInbox() throws {
        let first = NotificationView(uri: "1", cid: "1", author: a, reason: "subscribed-post", isRead: true)
        let like = NotificationView(uri: "2", cid: "2", author: a, reason: "like")
        let second = NotificationView(uri: "3", cid: "3", author: b, reason: "subscribed-post", isRead: false)
        let third = NotificationView(uri: "4", cid: "4", author: a, reason: "subscribed-post")
        let input = [like, first, second, second, third]
        let groups = NotificationGroup.group(input, bundlePosts: true)
        #expect(groups.map(\.first) == [like, first])
        let bundle = try #require(groups.last)
        #expect(bundle.items == [first, second, third])
        #expect(bundle.authors == [a, b])
        #expect(bundle.hasUnread)
        #expect(NotificationGroup.group(bundle.items).flatMap(\.items) == bundle.items)
    }

    @Test func notificationDividersSeparatePostsButKeepGroupedReactionsTogether() throws {
        func event(_ type: String, _ key: String) -> NotificationView {
            NotificationView(uri: "at://did:plc:a/app.bsky.feed.\(type)/\(key)", cid: key, author: a,
                             reason: type == "post" ? "reply" : "like",
                             reasonSubject: "at://did:plc:b/app.bsky.feed.post/subject")
        }
        let replies = [event("post", "1"), event("post", "2")]
        let likes = [event("like", "3"), event("like", "4")]
        let groups = NotificationGroup.group(replies + likes)
        let posts = try #require(groups.first)
        let reactions = try #require(groups.last)
        #expect(replies.allSatisfy { posts.showsDivider(after: $0) })
        #expect(!reactions.showsDivider(after: likes[0]))
        #expect(reactions.showsDivider(after: likes[1]))
    }

    @Test func nonSubscriptionEventsKeepTheirOrder() {
        let post = NotificationView(uri: "1", cid: "1", author: b, reason: "subscribed-post")
        let like = NotificationView(uri: "2", cid: "2", author: a, reason: "like")
        let reply = NotificationView(uri: "3", cid: "3", author: b, reason: "reply")
        let second = NotificationView(uri: "4", cid: "4", author: a, reason: "subscribed-post")
        let groups = NotificationGroup.group([post, like, second, reply], bundlePosts: true)
        #expect(groups.map(\.items) == [[post, second], [like], [reply]])
    }

    @Test func reactionsGroupByPostAndReasonAcrossPages() throws {
        let post = "at://did:plc:b/app.bsky.feed.post/1"
        func event(_ key: String, _ user: ProfileViewBasic, _ reason: String, _ uri: String) -> NotificationView {
            NotificationView(uri: "at://\(user.did)/app.bsky.feed.\(reason)/\(key)", cid: key,
                             author: user, reason: reason, reasonSubject: uri, isRead: user.did == "a")
        }
        let one = event("1", a, "like", post)
        let other = event("2", a, "like", post + "2")
        let repost = event("3", b, "repost", post)
        let two = event("4", b, "like", post)
        let groups = NotificationGroup.group([one, other, repost, two, two], bundlePosts: true)
        #expect(groups.map(\.items) == [[one, two], [other], [repost]])
        let group = try #require(groups.first)
        #expect(group.authors == [a, b])
        #expect(group.hasUnread)
        #expect(group.summary == "liked your post")
    }

    @Test func localTrendingIsDistinctAndOptIn() throws {
        let source = BuiltinFeeds.trendingPosts
        #expect(source.id != BuiltinFeeds.following.id)
        #expect(source.uri == nil)
        #expect(!BuiltinFeeds.guestSources.contains(source))
        #expect(!BuiltinFeeds.defaultHomeMix.contains { $0.source == source })
        let restored = try JSONDecoder().decode(FeedMixEntry.self, from: JSONEncoder().encode(FeedMixEntry(source: source, weight: 3)))
        #expect(restored.source == source)
        #expect(restored.weight == 3)
    }

    @Test func legacyTrendingReturnsToAll() {
        #expect(NotificationPage.allCases == [.all, .mentions])
        #expect(NotificationPage.restored(nil) == .all)
        #expect(NotificationPage.restored("likes") == .all)
        #expect(NotificationPage.restored("replies") == .mentions)
        #expect(NotificationPage.restored("trending") == .all)
        #expect(NotificationStream.all.reasons.isEmpty)
        #expect(NotificationStream.mentions.reasons == ["mention", "reply", "quote"])
        #expect(NotificationStream.newPosts.reasons == ["subscribed-post"])
    }

    private func entry(_ id: String, _ likes: Int, _ time: String = "2026-01-03T11:00:00Z") -> FeedViewPost {
        FeedViewPost(post: PostView(uri: id, cid: id, author: a, likeCount: likes, indexedAt: time))
    }

    @Test func orbitRewardsFreshEngagementAndDeduplicatesReposts() throws {
        let now = try #require(parseISODate("2026-01-03T12:00:00Z"))
        let recent = entry("recent", 12)
        let older = entry("older", 20, "2026-01-02T10:00:00Z")
        var shared = entry("shared", 1)
        shared.post.quoteCount = 5
        var repost = recent
        repost.reason = FeedReason(type: "reasonRepost", by: b)
        let result = OrbitTrending.ranked([older, recent, shared, repost], viewer: "me", now: now)
        #expect(result.map(\.post.uri) == ["shared", "recent", "older"])
        #expect(OrbitTrending.ranked([repost], viewer: "me", now: now, hiddenReposts: ["b"]).isEmpty)
    }

    @Test func orbitSkipsIneligiblePosts() throws {
        let now = try #require(parseISODate("2026-01-03T12:00:00Z"))
        var muted = entry("muted", 300)
        muted.post.author.viewer = ViewerState(muted: true)
        var blocked = entry("blocked", 50)
        blocked.post.author.viewer = ViewerState(blockedBy: true)
        var thread = entry("thread", 123)
        thread.post.viewer = ViewerState(threadMuted: true)
        var mine = entry("mine", 30)
        mine.post.author = b
        let result = OrbitTrending.ranked([muted, blocked, thread, mine, entry("quiet", 0),
            entry("old", 1000, "2026-01-01T11:59:59Z"), entry("bad", 900, "bad"),
            entry("future", 99, "2026-01-05T12:00:00Z")], viewer: "b", now: now)
        #expect(result.isEmpty)
    }

    @Test func trendUsesFeedLinkInsteadOfHeadline() {
        let uri = "at://did:plc:test/app.bsky.feed.generator/topic"
        let path = "/profile/did:plc:test/feed/topic"
        #expect(TrendFeed.uri(from: path) == uri)
        #expect(TrendFeed.uri(from: "https://bsky.app" + path + "?ref=trends") == uri)
        #expect(TrendFeed.uri(from: uri) == uri)
        #expect(TrendFeed.uri(from: "/profile/trending.bsky.app/feed/key") == "at://trending.bsky.app/app.bsky.feed.generator/key")
        #expect(TrendFeed.uri(from: "https://other.invalid" + path) == nil)
        #expect(TrendFeed.uri(from: "/profile/actor/post/topic") == nil)
    }

    @Test func onePostPageContinuesAndRepeatedCursorsStop() async throws {
        let one = entry("one", 3), two = entry("two", 4), three = entry("three", 5)
        var requests: [String?] = []
        let result = try await TrendFeed.batch(cursor: nil) { cursor in
            requests.append(cursor)
            if cursor == nil { return ([one], "more") }
            return ([one, two, three], "more")
        }
        #expect(requests == [nil, "more"])
        #expect(result.feed == [one, two, three])
        #expect(result.cursor == nil)
    }

    @Test func topicPagesKeepGeneratorOrderAndSortLatestByOriginalTime() {
        let first = entry("first", 40, "2026-01-01T11:00:00Z")
        let second = entry("second", 1)
        let third = entry("third", 4, "2026-01-02T10:00:00Z")
        let merged = TrendFeed.merging([first, second], [second, third, third])
        #expect(merged == [first, second, third])
        #expect(TrendFeed.latest(merged) == [second, third, first])
    }
}

@MainActor
struct TopCommentNavigationTests {
    private let ids = ["top-a", "top-b", "top-c"]

    @Test func alternatesDirectionsAndStopsAtBothEnds() {
        let jumps = TopCommentNavigator()
        #expect(jumps.move(.previous, in: ids) == nil)
        #expect(jumps.move(.next, in: ids) == "top-a")
        #expect(jumps.move(.previous, in: ids) == nil)
        #expect(jumps.move(.next, in: ids) == "top-b")
        #expect(jumps.move(.previous, in: ids) == "top-a")
        #expect(jumps.move(.next, in: ids) == "top-b")
        #expect(jumps.move(.next, in: ids) == "top-c")
        #expect(jumps.move(.next, in: ids) == nil)
        #expect(jumps.move(.previous, in: ids) == "top-b")
    }

    @Test func dragOverridesJumpAndSkipsNestedReplies() {
        let jumps = TopCommentNavigator()
        jumps.record("top-a", at: 180)
        jumps.record("top-b", at: 920)
        jumps.record("top-c", at: 1300)
        #expect(jumps.move(.next, in: ids) == "top-a")
        jumps.resumeManualScroll()
        jumps.offset = 920.4
        #expect(jumps.move(.previous, in: ids) == "top-a")
        jumps.resumeManualScroll()
        jumps.offset = 1150
        #expect(jumps.move(.next, in: ids) == "top-c")
        jumps.resumeManualScroll()
        #expect(jumps.move(.previous, in: ids) == "top-b")
    }

    @Test func shortFinalCommentsStillStepBackIndividually() {
        let jumps = TopCommentNavigator()
        for (index, id) in ids.enumerated() {
            jumps.record(id, at: CGFloat(100 * (index + 1)))
        }
        for id in ids { #expect(jumps.move(.next, in: ids) == id) }
        #expect(jumps.move(.previous, in: ids) == "top-b")
        #expect(jumps.move(.previous, in: ids) == "top-a")
    }

    @Test func changesInVisibleCommentsAndThreadDoNotReuseOldIndices() {
        let jumps = TopCommentNavigator()
        #expect(jumps.move(.next, in: ids) == "top-a")
        let reordered = ["top-b", "top-a", "top-c"]
        jumps.retain(reordered)
        #expect(jumps.move(.previous, in: reordered) == "top-b")
        jumps.retain(["top-a", "top-c"])
        #expect(jumps.move(.next, in: ["top-a", "top-c"]) == "top-a")
        jumps.record("top-a", at: 80)
        jumps.offset = 160
        jumps.reset()
        #expect(jumps.move(.next, in: []) == nil)
        #expect(jumps.move(.next, in: ids) == "top-a")
    }
}

@MainActor
struct AppPerformanceRegressionTests {
    @Test func feedPrefetchMatchesTheRenderedMediaWidth() {
        let cases: [(CardViewMode, CGFloat)] = [(.oneColumn, 304), (.artOnly, 390), (.full, 189), (.minimalist, 189)]
        for (mode, expected) in cases {
            let columns = mode.forcedColumns ?? AppSettings.columns(forWidth: 390)
            let width = MasonryColumns<FeedViewPost, PostCardView>.columnWidth(containerWidth: 390, columns: columns)
            #expect(PostCardView.mediaWidth(column: width, mode: mode) == expected)
        }
    }

    @Test func seenHistoryEvictsOnlyOldestAndPreservesSnapshot() {
        var history = SeenPostHistory(["a","b","c"], capacity: 3)
        let snapshot = history.members
        let inserted = history.insert("b")
        #expect(!inserted)
        for next in ["d","e","a","f"] { history.insert(next) }
        #expect(history.ordered == ["e","a","f"])
        #expect(history.members == ["a","e","f"])
        #expect(snapshot == ["a","b","c"])
        #expect(SeenPostHistory(history.ordered, capacity: 3).ordered == history.ordered)
    }

    @Test func textCacheTracksFacetsAndTranslations() {
        let cache = PostTextRenderCache()
        let text = "https://example.org"
        let facet = Facet(index: .init(byteStart: 0, byteEnd: text.utf8.count),
                          features: [FacetFeature(type: "app.bsky.richtext.facet#link", uri: "https://other.example")])
        let original = cache.value(text: text, facets: [facet], translated: false)
        #expect(original.link?.absoluteString == "https://other.example")
        #expect(cache.value(text: text, facets: nil, translated: false).link == nil)
        #expect(cache.value(text: text, facets: nil, translated: true).link?.host == "example.org")
        let composed = cache.value(text: "café", facets: nil, translated: false)
        let decomposed = cache.value(text: "cafe\u{301}", facets: nil, translated: false)
        #expect(Array(String(composed.characters).utf8) != Array(String(decomposed.characters).utf8))
    }

    @Test func inboxKeepsServerOrderAndUnknownStatuses() {
        let a = ConvoView(id: "1", members: [], status: "request")
        let b = ConvoView(id: "2", members: [], status: "accepted")
        let c = ConvoView(id: "3", members: [])
        var inbox = ConversationInbox([a,b,c])
        #expect(inbox.conversations(on: .messages) == [b,c])
        #expect(inbox.conversations(on: .requests) == [a])
        inbox.remove(id: a.id)
        #expect(inbox.conversations(on: .requests).isEmpty && !inbox.isEmpty)
        #expect(inbox.conversations(on: .messages) == [b,c])
        inbox.remove(id: b.id)
        #expect(inbox.accepted == [c])
    }

    @Test func groupedPagesPreserveReactionsAndBundlesAcrossOverlaps() {
        let author = ProfileViewBasic(did: "did:plc:test", handle: "test.example")
        func event(_ id: String, _ reason: String) -> NotificationView {
            NotificationView(uri: "at://did:plc:test/app.bsky.feed.like/" + id, cid: id,
                author: author, reason: reason, reasonSubject: "at://did:plc:other/app.bsky.feed.post/hi")
        }
        let events = [event("1","like"),event("2","subscribed-post"),event("3","mention"),
                      event("4","subscribed-post"),event("5","like")]
        for bundle in [true,false] {
            var index = NotificationGroup.Index()
            index.append(Array(events.prefix(3)), bundlePosts: bundle)
            index.append(Array(events.suffix(3)), bundlePosts: bundle)
            let expected = NotificationGroup.group(events, bundlePosts: bundle)
            #expect(index.groups.map(\.items) == expected.map(\.items))
            #expect(index.groups.first?.items == [events[0], events[4]])
            #expect(index.groups.count == (bundle ? 3 : 4))
        }
    }

    @Test func reactionsInvalidateOnlyTheirOwnPost() {
        let store = InteractionStore()
        let author = ProfileViewBasic(did: "did:plc:test", handle: "test.example")
        let a = PostView(uri: "a", cid: "a", author: author)
        let b = PostView(uri: "b", cid: "b", author: author)
        let changed = Mutex(false)
        withObservationTracking {
            _ = store.likeCount(for: a)
            _ = store.isHidden(a.uri)
        } onChange: { changed.withLock { $0 = true } }
        store.confirmForumLike(post: b, uri: "like-b")
        #expect(!changed.withLock { $0 })
        store.confirmForumLike(post: a, uri: "like-a")
        #expect(changed.withLock { $0 })
        #expect(store.likeCount(for: a) == 1)
        store.hide(a.uri)
        #expect(store.hiddenURIs == [a.uri])
        store.reset()
        #expect(!store.isHidden(a.uri))
        #expect(store.likeCount(for: a) == 0)
    }
}

struct ImageWorkTests {
    private func waitForReaders(_ count: Int, _ loader: SharedImageWork<String, Int>) async throws {
        let deadline = ContinuousClock.now + .seconds(3)
        while await loader.readerCount(for: "poster") != count {
            guard ContinuousClock.now < deadline else { throw CancellationError() }
            await Task.yield()
        }
    }

    @Test func cancellingOneCardKeepsTheOtherReaderAlive() async throws {
        let loader = SharedImageWork<String, Int>()
        let (values, signal) = AsyncStream.makeStream(of: Int.self)
        let first = Task {
            await loader.value(for: "poster") {
                for await value in values { return value }
                return nil
            }
        }
        defer { signal.finish(); first.cancel() }
        try await waitForReaders(1, loader)
        let second = Task { await loader.value(for: "poster") { -1 } }
        defer { second.cancel() }
        try await waitForReaders(2, loader)
        first.cancel()
        try await waitForReaders(1, loader)
        signal.yield(42)
        #expect(await second.value == 42)
        #expect(await first.value == nil)
        #expect(await loader.readerCount(for: "poster") == 0)
    }

    @Test func lastReaderCancelsWorkAndSameURLCanRestart() async throws {
        let loader = SharedImageWork<String, Int>()
        let task = Task {
            await loader.value(for: "poster") {
                do { try await Task.sleep(for: .seconds(5)) } catch { return nil }
                Issue.record("The abandoned request kept running")
                return 0
            }
        }
        defer { task.cancel() }
        try await waitForReaders(1, loader)
        task.cancel()
        try await waitForReaders(0, loader)
        #expect(await loader.value(for: "poster") { 7 } == 7)
        #expect(await task.value == nil)
    }
}

@MainActor
struct InboxAndGalleryTests {
    @Test func tappedImageAndSaveTargetFollowThePager() {
        let photos = (0..<4).map {
            PostMedia.Item(fullURL: URL(string: "https://example.org/\($0)"), aspect: 1, isVideo: false)
        }
        let gallery = PostMedia(items: photos)
        var selection = LightboxSelection(gallery, start: 2)
        #expect(selection.current == photos[2])
        selection.index -= 1
        let saving = selection.current
        selection.index += 2
        #expect(saving == photos[1])
        #expect(selection.current == photos[3])
        #expect(LightboxSelection(gallery, start: 4).current == photos[0])
        #expect(LightboxSelection(PostMedia(items: []), start: -1).current == nil)
    }

    @Test func shortInboxFillsUntilScrollableAndRejectsCursorCycles() {
        func fill(_ height: CGFloat, _ available: CGFloat = 660) -> Bool {
            NotificationPaging.Viewport(offset: 0, remaining: height - available,
                                        content: height, available: available).needsMore
        }
        #expect(fill(86))
        #expect(fill(660))
        #expect(!fill(800))
        #expect(!fill(0, 0))
        var pages = NotificationPaging()
        let first = pages.nextCursor(after: nil, returned: "a")
        let second = pages.nextCursor(after: first, returned: "b")
        #expect(first == "a" && second == "b")
        let loop = pages.nextCursor(after: second, returned: "a")
        #expect(loop == nil)
        let reset = pages.nextCursor(after: nil, returned: "a")
        #expect(reset == "a")
        let end = pages.nextCursor(after: reset, returned: nil)
        #expect(end == nil)
    }

    @Test func subscriptionAvatarsStayInPlaceWhenPostsAreRead() throws {
        var posts = (0..<9).map { i in
            let author = ProfileViewBasic(did: "did:\(i)", handle: "\(i).test")
            return NotificationView(uri: "post\(i)", cid: "\(i)", author: author,
                                    reason: "subscribed-post", isRead: i == 8)
        }
        posts.append(NotificationView(uri: "second", cid: "9", author: posts[0].author,
                                      reason: "subscribed-post", isRead: false))
        var index = NotificationGroup.Index()
        index.append(Array(posts.prefix(4)), bundlePosts: true)
        index.append(Array(posts.dropFirst(3)), bundlePosts: true)
        let bundle = try #require(index.groups.first)
        var reads = NotificationReads()
        reads.rememberSubscriptions(posts, alreadySeen: { $0 == "post7" })
        reads.clearBadge()
        let expected = (0...8).map { "did:\($0)" }
        #expect(bundle.authors.map(\.did) == expected)
        #expect(bundle.items.contains(where: reads.unread))
        var afterBadgeReset = posts[0]
        afterBadgeReset.isRead = true
        #expect(reads.unread(afterBadgeReset))
        reads.markOpened([afterBadgeReset])
        #expect(reads.unread(posts[9]))
        reads.markPostViewed("second")
        #expect(bundle.authors.map(\.did) == expected)
        reads.markOpened(posts)
        reads.rememberSubscriptions(posts)
        #expect(!bundle.items.contains(where: reads.unread))
        #expect(bundle.authors.map(\.did) == expected)
    }
}

struct FacetOffsetTests {
    @Test func repeatedLabelsKeepTheirOwnLinksAfterEmoji() {
        let text = "🐣 here here @tester"
        func link(_ start: Int, _ end: Int, _ path: String) -> Facet {
            Facet(index: .init(byteStart: start, byteEnd: end),
                  features: [FacetFeature(type: "app.bsky.richtext.facet#link", uri: "https://example.com/" + path)])
        }
        let facets = [link(10, 14, "b"), link(5, 9, "a"), link(1, 3, "invalid"),
                      link(-1, 9, "negative"), link(0, Int.max, "too-long")]
        let result = RichText.attributed(text: text, facets: facets)
        #expect(result.runs.compactMap { $0.link?.absoluteString } == [
            "https://example.com/a", "https://example.com/b", "applesky-mention://tester.bsky.social"
        ])
    }
}

struct CrossScreenPerformanceTests {
    @Test func trendPagesMatchStableFullSortWithDuplicatesAndTies() {
        let author = ProfileViewBasic(did: "user", handle: "user.test")
        let dates = ["2026-02-10T00:00:00Z", "2025-01-01T01:00:00.120Z", "bad", "2026-02-10T00:00:00Z"]
        let posts = (0..<92).map { i in
            FeedViewPost(post: PostView(uri: "post\(i)", cid: "c", author: author,
                record: PostRecord(text: "test", createdAt: dates[i % dates.count]),
                indexedAt: i.isMultiple(of: 3) ? dates[1] : nil))
        }
        var timeline = TrendFeed.Timeline()
        var all: [FeedViewPost] = []
        for start in stride(from: 0, to: posts.count, by: 11) {
            let page = Array(posts.dropFirst(start).prefix(16))
            timeline.append(page)
            all = TrendFeed.merging(all, page)
            #expect(timeline.top == all)
            #expect(timeline.latest == TrendFeed.latest(all))
        }
        timeline.append([])
        #expect(timeline.latest.count == posts.count)
    }

    @Test func chatReplyLookupUsesFirstMatchingMessageAndNewSnapshot() {
        let first = MessageView(id: "1", text: "first")
        let copy = MessageView(id: "1", text: "old")
        let page = ChatTranscript([first, copy, MessageView(id: "2")])
        #expect(page.message(id: "1") == first)
        #expect(page.message(id: "missing") == nil)
        #expect(ChatTranscript([copy]).message(id: "1") == copy)
        #expect(ChatTranscript().message(id: "1") == nil)
    }

    @MainActor @Test func boardMembershipHandlesDuplicatesAndEviction() {
        let index = BoardMembership()
        index.replace([], with: ["a", "a", "b"])
        index.replace([], with: ["b", "c"])
        index.replace(["a", "a", "b"], with: ["d", "b"])
        #expect(!index.contains("a"))
        #expect(index.contains("d"))
        index.replace(["b", "c"], with: [])
        #expect(index.contains("b"))
        #expect(!index.contains("c"))
    }

    @Test func cachedReactionAuthorsStayDistinctWhenOlderPagesArrive() throws {
        func event(_ id: String, _ author: String) -> NotificationView {
            NotificationView(uri: id, cid: id, author: ProfileViewBasic(did: author, handle: author),
                             reason: "like", reasonSubject: "at://did:plc:x/app.bsky.feed.post/1")
        }
        var index = NotificationGroup.Index()
        index.append([event("1", "a"), event("2", "b")], bundlePosts: true)
        let previous = try #require(index.groups.first)
        index.append([event("3", "a"), event("4", "c")], bundlePosts: true)
        #expect(previous.authors.map(\.did) == ["a", "b"])
        #expect(index.groups.first?.authors.map(\.did) == ["a", "b", "c"])
    }

    @Test func timestampsRemainAccurateAcrossConcurrentReadsAndEvictions() async throws {
        let instant = try #require(parseISODate("2025-02-03T04:05:06Z"))
        #expect(parseISODate("") == nil)
        #expect(parseISODate("broken") == nil)
        let passed = await withTaskGroup(of: Bool.self) { group in
            for worker in 0..<4 {
                group.addTask {
                    for i in 0..<1100 {
                        let stamp = String(format: "2025-02-03T04:05:%02d.%03dZ", 6 + worker + i / 1000, i % 1000)
                        guard let date = parseISODate(stamp), date == parseISODate(stamp),
                              abs(date.timeIntervalSince(instant) - Double(worker) - Double(i)/1000) < 0.00001 else { return false }
                    }
                    return true
                }
            }
            for await success in group where !success { return false }
            return true
        }
        #expect(passed)
        #expect(parseISODate("2025-02-03T04:05:06Z") == instant)
    }
}
