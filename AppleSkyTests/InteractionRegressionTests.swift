import Foundation
import Testing
@testable import AppleSky

@MainActor
struct InteractionRegressionTests {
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

    @Test func emailSkipsHandleDiscoveryAndLoginHint() {
        for input in ["user@example.org", "user@", "  @user@example.org "] {
            #expect(LoginIdentifier(input).isEmail)
            #expect(LoginIdentifier(input).value.isEmpty)
        }
        #expect(LoginIdentifier(" @user.example ").value == "user.example")
        #expect(LoginIdentifier("did:plc:a").value == "did:plc:a")
        #expect(LoginIdentifier(nil).value.isEmpty)
    }

    private func item(_ key: String, _ author: String, _ reason: String = "subscribed-post",
                      collection: String = "post", subject: String? = nil) -> NotificationView {
        let profile = ProfileViewBasic(did: author, handle: "user.example", displayName: "Same name")
        return NotificationView(uri: "at://\(author)/app.bsky.feed.\(collection)/\(key)", cid: key,
                                author: profile, reason: reason, reasonSubject: subject)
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
        #expect(NotificationView.previewURIs([like, a, repost], excluding: [a.uri]).isEmpty)
    }
}
