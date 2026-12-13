import Testing
import Foundation
@testable import AppleSky

/// Offline tests for the feed mixer and the state it hands to the grid — the interleaver's
/// fairness, the filters, refresh merging, and the transport/interaction layers' retry and
/// reconciliation rules. Anything that needs the network belongs in the smoke suite.

// MARK: - Feed mixing

@MainActor
struct FeedStoreTests {

    private func makeStore() -> FeedStore {
        FeedStore(session: SessionStore(), settings: AppSettings())
    }

    private func makeItem(_ uri: String, author: ProfileViewBasic? = nil,
                          viewer: ViewerState? = nil) -> FeedViewPost {
        let a = author ?? ProfileViewBasic(did: "did:plc:author", handle: "author.bsky.social",
                                           displayName: "Author", avatar: nil)
        let record = PostRecord(text: "post \(uri)", createdAt: isoNow())
        let post = PostView(uri: uri, cid: "cid-\(uri)", author: a, record: record,
                            replyCount: 0, repostCount: 0, likeCount: 0, quoteCount: 0,
                            indexedAt: isoNow(), viewer: viewer)
        return FeedViewPost(post: post)
    }

    private let feedA = FeedSource(kind: .custom, label: "A", uri: "at://did:plc:a/app.bsky.feed.generator/a")
    private let feedB = FeedSource(kind: .custom, label: "B", uri: "at://did:plc:b/app.bsky.feed.generator/b")

    @Test func equalFeedsAlternate() {
        let store = makeStore()
        store.pending[feedA.uri!] = (0..<4).map { makeItem("at://a/\($0)") }
        store.pending[feedB.uri!] = (0..<4).map { makeItem("at://b/\($0)") }
        let out = store.interleave([FeedMixEntry(source: feedA), FeedMixEntry(source: feedB)])
        #expect(out.count == 8)
        for pair in zip(out, out.dropFirst()) {
            let firstFromA = pair.0.post.uri.hasPrefix("at://a/")
            let secondFromA = pair.1.post.uri.hasPrefix("at://a/")
            #expect(firstFromA != secondFromA, "two equal feeds must alternate, got \(out.map(\.post.uri))")
        }
    }

    @Test func heavierFeedGetsItsWeight() {
        let store = makeStore()
        // Enough buffer for the 2:1 split to express itself before either runs dry.
        store.pending[feedA.uri!] = (0..<8).map { makeItem("at://a/\($0)") }
        store.pending[feedB.uri!] = (0..<4).map { makeItem("at://b/\($0)") }
        let out = store.interleave([FeedMixEntry(source: feedA, weight: 2), FeedMixEntry(source: feedB, weight: 1)])
        let fromA = out.filter { $0.post.uri.hasPrefix("at://a/") }.count
        let fromB = out.filter { $0.post.uri.hasPrefix("at://b/") }.count
        #expect(fromA == 8 && fromB == 4, "weight 2:1 over 12 posts, got \(fromA):\(fromB)")
    }

    @Test func emptyBufferDoesNotBlockTheOthers() {
        let store = makeStore()
        store.pending[feedA.uri!] = (0..<5).map { makeItem("at://a/\($0)") }
        store.pending[feedB.uri!] = []
        let out = store.interleave([FeedMixEntry(source: feedA), FeedMixEntry(source: feedB)])
        #expect(out.count == 5)

        // The empty source refills: it has had none of the feed, so it goes first — and
        // rebalance never lets it fall more than maxCatchUp behind.
        store.pending[feedB.uri!] = [makeItem("at://b/0")]
        let second = store.interleave([FeedMixEntry(source: feedA), FeedMixEntry(source: feedB)])
        #expect(second.first?.post.uri == "at://b/0")
    }

    @Test func exhaustedSourceStopsTheHandoutButNotTheFeed() {
        let store = makeStore()
        store.pending[feedA.uri!] = [makeItem("at://a/0")]
        store.exhausted.insert(feedB.uri!)   // B ran dry, A hasn't
        let out = store.interleave([FeedMixEntry(source: feedA), FeedMixEntry(source: feedB)])
        #expect(out.map(\.post.uri) == ["at://a/0"])
        #expect(store.reachedEnd == false)
    }

    @Test func finalFollowingPageStillMixesWithContinuingDiscovery() {
        let store = makeStore()
        let timeline = BuiltinFeeds.following.id
        let discovery = BuiltinFeeds.forYou.id
        store.pending[timeline] = (0..<3).map { makeItem("at://following/\($0)") }
        store.pending[discovery] = (0..<70).map { makeItem("at://discover/\($0)") }
        // getTimeline returned posts without another cursor. getFeed can keep paging.
        store.exhausted.insert(timeline)
        let page = store.interleave(BuiltinFeeds.defaultHomeMix)
        #expect(page.first?.post.uri == "at://following/0")
        #expect(page.filter { $0.post.uri.hasPrefix("at://following/") }.count == 3)
        #expect(store.pending[timeline]?.isEmpty == true)
        #expect(store.pending[discovery]?.isEmpty == false)
    }

    // MARK: Filtering

    @Test func filterDedupsAcrossPages() {
        let store = makeStore()
        let items = [makeItem("at://p/1"), makeItem("at://p/1"), makeItem("at://p/2")]
        #expect(store.filter(items).map { $0.post.uri } == ["at://p/1", "at://p/2"])
        // And a second pass sees nothing new.
        #expect(store.filter([makeItem("at://p/1")]).isEmpty)
    }

    @Test func filterDropsMutedAndBlockedAuthors() {
        let store = makeStore()
        let muted = ProfileViewBasic(did: "did:plc:muted", handle: "muted.bsky.social",
                                     displayName: "M", avatar: nil,
                                     viewer: ViewerState(muted: true))
        let blocked = ProfileViewBasic(did: "did:plc:blocked", handle: "blocked.bsky.social",
                                       displayName: "B", avatar: nil,
                                       viewer: ViewerState(blocking: "at://did:plc:me/app.bsky.graph.block/1"))
        let items = [makeItem("at://ok/1"), makeItem("at://m/1", author: muted),
                     makeItem("at://b/1", author: blocked)]
        #expect(store.filter(items).map { $0.post.uri } == ["at://ok/1"])
    }

    // MARK: Refresh merge

    @Test func mergedRefreshPrependsNewKeepsOldAndReseeds() {
        let store = makeStore()
        store.items = [makeItem("at://old/1"), makeItem("at://old/2")]
        let page = [makeItem("at://new/1"), makeItem("at://old/2"), makeItem("at://new/2")]
        let merged = store.mergedItems(page)
        #expect(merged.map(\.post.uri) == ["at://new/1", "at://new/2", "at://old/1", "at://old/2"])
        // Old items are in seenUris, so later pages can't serve them again.
        #expect(store.seenUris.contains(store.items[0].id))
        #expect(store.seenUris.contains(store.items[1].id))
    }

    @Test func mergeRemovesAlreadyVisiblePostsFromBufferedPages() {
        let store = makeStore()
        let old = makeItem("at://old")
        let more = makeItem("at://more")
        store.items = [old]
        store.pending["timeline"] = [old, more]
        _ = store.mergedItems([])
        #expect(store.pending["timeline"] == [more])
        #expect(store.filter([old]).isEmpty)
    }

    @Test func mergedRefreshCapsHistory() {
        let store = makeStore()
        store.items = (0..<FeedStore.maxLoadedItems).map { makeItem("at://old/\($0)") }
        let merged = store.mergedItems([makeItem("at://new/1")])
        #expect(merged.count == FeedStore.maxLoadedItems)
        #expect(merged.first?.post.uri == "at://new/1")
    }
}

// MARK: - Retry policy

struct XRPCRetryPolicyTests {

    @Test func transientURLErrorsAreRetryable() {
        #expect(XRPCRetryPolicy.isTransient(URLError(.networkConnectionLost)))
        #expect(XRPCRetryPolicy.isTransient(URLError(.timedOut)))
        #expect(XRPCRetryPolicy.isTransient(URLError(.notConnectedToInternet)))
        #expect(!XRPCRetryPolicy.isTransient(URLError(.badURL)))
        #expect(!XRPCRetryPolicy.isTransient(URLError(.cannotParseResponse)))
    }

    @Test func serverBlipsAreRetryable() {
        for status in [500, 502, 503, 504] {
            #expect(XRPCRetryPolicy.isRetryableStatus(XRPCError(status: status, code: nil, message: nil)))
        }
        #expect(!XRPCRetryPolicy.isRetryableStatus(XRPCError(status: 400, code: "InvalidRequest", message: nil)))
        #expect(!XRPCRetryPolicy.isRetryableStatus(XRPCError(status: 401, code: "ExpiredToken", message: nil)))
    }

    @Test func rateLimitsOnlyRetryWithAServerHint() {
        #expect(!XRPCRetryPolicy.isRetryableStatus(XRPCError(status: 429, code: "RateLimitExceeded", message: nil)))
        #expect(XRPCRetryPolicy.isRetryableStatus(
            XRPCError(status: 429, code: "RateLimitExceeded", message: nil, retryAfterMs: 2000)))
    }

    @Test func delaysBackOffAndHonourRetryAfter() {
        let first = XRPCRetryPolicy.delay(for: XRPCError(status: 503, code: nil, message: nil), attempt: 0)
        let second = XRPCRetryPolicy.delay(for: XRPCError(status: 503, code: nil, message: nil), attempt: 1)
        #expect((500...750).contains(first))
        #expect((1000...1250).contains(second))
        for status in [429, 503] {
            let longWait = XRPCError(status: status, code: nil, message: nil, retryAfterMs: 60_000)
            #expect(!XRPCRetryPolicy.isRetryableStatus(longWait))
        }
    }
}

// MARK: - Optimistic interactions

@MainActor
struct InteractionStoreTests {

    private func makePost(uri: String, like: String? = nil, repost: String? = nil) -> PostView {
        let author = ProfileViewBasic(did: "did:plc:author", handle: "author.bsky.social",
                                      displayName: "Author", avatar: nil)
        var viewer: ViewerState?
        if like != nil || repost != nil { viewer = ViewerState(like: like, repost: repost) }
        return PostView(uri: uri, cid: "cid-\(uri)", author: author,
                        record: PostRecord(text: "text", createdAt: isoNow()),
                        replyCount: 0, repostCount: 0, likeCount: 0, quoteCount: 0,
                        indexedAt: isoNow(), viewer: viewer)
    }

    @Test func reconcileDropsConfirmedOverrides() {
        let store = InteractionStore()
        // We optimistically liked; the server now reports the same like record.
        store.posts["at://p/1"] = InteractionStore.PostOverride(
            likeUri: .some("at://did:plc:me/app.bsky.feed.like/1"), likeDelta: 1)
        // We optimistically unliked; the server agrees it's gone.
        store.posts["at://p/2"] = InteractionStore.PostOverride(likeUri: .some(nil), likeDelta: -1)
        store.reconcile(with: [makePost(uri: "at://p/1", like: "at://did:plc:me/app.bsky.feed.like/1"),
                               makePost(uri: "at://p/2", like: nil)])
        #expect(store.override(for: "at://p/1")?.likeUri == nil)
        #expect(store.override(for: "at://p/2")?.likeUri == nil)
    }

    @Test func reconcileBelievesOldContradictionsNotFreshOnes() {
        let store = InteractionStore()
        // Fresh override contradicted by the fetch: the write may still be racing — keep it.
        store.posts["at://p/fresh"] = InteractionStore.PostOverride(
            likeUri: .some("at://did:plc:me/app.bsky.feed.like/f"), likeDelta: 1, updatedAt: Date())
        // Stale one: the write never landed; the server's truth stands.
        store.posts["at://p/stale"] = InteractionStore.PostOverride(
            likeUri: .some("at://did:plc:me/app.bsky.feed.like/s"), likeDelta: 1,
            updatedAt: Date().addingTimeInterval(-600))
        store.reconcile(with: [makePost(uri: "at://p/fresh", like: nil),
                               makePost(uri: "at://p/stale", like: nil)])
        #expect(store.override(for: "at://p/fresh")?.likeUri == .some("at://did:plc:me/app.bsky.feed.like/f"))
        #expect(store.override(for: "at://p/stale")?.likeUri == nil)
    }

    @Test func overridesSurviveAccountSwitchRoundTrip() async {
        let store = InteractionStore()
        store.activate(did: "did:plc:roundtrip")
        store.posts["at://p/1"] = InteractionStore.PostOverride(
            likeUri: .some("at://did:plc:me/app.bsky.feed.like/1"), likeDelta: 1)
        store.follows["did:plc:other"] = "at://did:plc:me/app.bsky.graph.follow/1"
        store.hide("at://p/hidden")
        // "pending" is a write with an unknown outcome — it must not come back.
        store.follows["did:plc:pending"] = "pending"
        store.flushSave()

        store.activate(did: "did:plc:somebody-else")
        #expect(store.posts.isEmpty && store.follows.isEmpty)

        store.activate(did: "did:plc:roundtrip")
        #expect(store.override(for: "at://p/1")?.likeUri == .some("at://did:plc:me/app.bsky.feed.like/1"))
        #expect(store.isHidden("at://p/hidden"))
        let followed = ProfileViewBasic(did: "did:plc:other", handle: "other.bsky.social",
                                        displayName: "O", avatar: nil)
        #expect(store.followUri(for: followed) == "at://did:plc:me/app.bsky.graph.follow/1")
        let pending = ProfileViewBasic(did: "did:plc:pending", handle: "pending.bsky.social",
                                       displayName: "P", avatar: nil)
        #expect(store.followUri(for: pending) == nil)

        // Same sequence Settings' clear-all runs: reset (which flushes), then wipe.
        store.reset()
        InteractionStore.deleteAllData()
        store.activate(did: "did:plc:roundtrip")
        #expect(store.posts.isEmpty)
    }
}
