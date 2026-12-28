import Testing
import Foundation
import Observation
import Synchronization
@testable import AppleSky

/// Offline tests for the feed mixer and the state it hands to the grid — the interleaver's
/// fairness, the filters, refresh merging, and the transport/interaction layers' retry and
/// reconciliation rules. Anything that needs the network belongs in the smoke suite.

// MARK: - Feed mixing

@MainActor
struct FeedStoreTests {
    @Test func downloadsCanBeFoundByAuthorOrSavedText() async throws {
        let files = ArchiveFiles()
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let copy = Download(title: "Old notes", count: 1)
        let page = ReadingPage(id: "1", text: "Preserve this port", author: "@dev")
        try await files.save(copy, pages: [page], folder: folder)
        let hits = try await files.matchingContents([copy], query: "dev PORT", folder: folder)
        #expect(hits == [copy.id])
        #expect(Interest.suggestions("Recompiling old video games, especially GTA").contains("gta recomp"))
    }

    @Test func notificationGroupingPreservesEachReactionAndReply() throws {
        let uri = "at://did:plc:me/app.bsky.feed.post/1"
        let events = ["like", "repost", "reply"].map {
            NotificationView(uri: "at://sender/\($0)/1", cid: "x", author: makeItem("a").post.author,
                             reason: $0, reasonSubject: uri)
        }
        let raw = NotificationGroup.group(events)
        let groups = ActivityBundle.make(raw, filter: .everything, roots: [])
        #expect(groups.count == 1)
        #expect(groups.first?.detail == "1 like · 1 reply · 1 repost")
        #expect(ActivityBundle.make(raw, filter: .replies, roots: []).first?.events.count == 1)
        #expect(ActivityBundle.make(raw, filter: .watched, roots: []).isEmpty)
    }

    @Test func repeatedNavigationAndScrollWorkStayBounded() {
        let cache = PostSeed()
        let rows = (0..<1000).map { i -> FeedViewPost in
            var row = makeItem("post-\(i)")
            row.post.embed = EmbedView(type: "app.bsky.embed.video#view", playlist: "https://example.org/\(i).m3u8",
                                       thumbnail: "https://example.org/\(i).jpg")
            return row
        }
        var hits = 0, windows = 0, clips = 0
        let clock = ContinuousClock()
        let duration = clock.measure {
            for i in rows.indices {
                cache.store(rows[i].post, warmMedia: false)
                if cache.post(for: rows[i].post.uri) != nil { hits += 1 }
                if ReelPreload.playlist(after: i, in: rows, allowSensitive: false) != nil { clips += 1 }
                let previews = MediaWindow.plan(after: i, count: rows.count, backward: false, width: 320,
                    layout: .cards, wifi: true, allowSensitive: false, fast: true) { rows[$0].post }
                windows += previews.pictures.count
            }
        }
        #expect(hits == 1000 && clips == 999 && windows == 9945)
        #expect(cache.post(for: "post-0") == nil)
        #expect(duration < .seconds(3))
        print("1,000 offline post opens, video lookups and scroll windows in \(duration)")
    }

    @Test func collectionTermsNeverReachPublicSearch() {
        for scope in CollectionScope.allCases {
            #expect(SearchFilter.collection(scope).remoteRequest(for: "private project") == nil)
        }
        let post = makeItem("recompilation").post
        #expect(CollectionScope.matches(post, "Author RECOMP"))
        #expect(!CollectionScope.matches(post, "amiga"))
    }

    @Test func groupingKeepsDistinctCaptionsAndCanExtendAcrossPages() {
        var first = makeItem("original")
        first.post.embed = EmbedView(external: EmbedExternalView(uri: "https://example.org/game?utm_medium=feed"))
        var second = makeItem("different")
        second.post.embed = EmbedView(external: EmbedExternalView(uri: "https://example.org/game"))
        var other = makeItem("third")
        other.post.embed = EmbedView(external: EmbedExternalView(uri: "https://example.org/other"))
        var groups = HomeGroups()
        groups.update([first])
        groups.update([first, second, other])
        groups.update([first, second, other])
        #expect(groups.rows.map(\.id) == [first.id, other.id])
        #expect(groups.groups[first.id]?.map(\.text) == [second.post.text])
        #expect(groups.positions.byID[other.id] == 1)
        #expect(CreatorPortfolio.Filter.links.includes(first.post))
        #expect(!CreatorPortfolio.Filter.images.includes(other.post))
    }

    @Test func fastSwipesWarmOnePreviewPerPostWithoutStartingAStream() {
        var photos = (0...12).map { n -> PostView in
            var post = makeItem("photo-\(n)").post
            post.embed = EmbedView(images: (0...3).map { EmbedImageView(thumb: "https://test.example/\(n)/\($0)") })
            return post
        }
        photos[2].embed = EmbedView(type: "app.bsky.embed.video#view", playlist: "https://test.example/clip.m3u8", thumbnail: "https://test.example/2/0")
        let window = MediaWindow.plan(after: 0, count: photos.count, backward: false, width: 330,
                                      layout: .cards, wifi: true, allowSensitive: false, fast: true) { photos[$0] }
        #expect(window.clip == nil)
        #expect(window.pictures.map(\.url.path) == (1...10).map { "/\($0)/0" })
    }

    @Test func relatedAutoplayLooksForwardOnlyAndSkipsNonVideoItems() {
        var rows = ["a","b","c","d"].map { makeItem($0) }
        for i in [0, 1, 3] { rows[i].post.embed = EmbedView(type: "app.bsky.embed.video#view", playlist: "https://media.example/\(i).m3u8") }
        #expect(ReelPreload.related(after: 1, in: rows, allowSensitive: false) == 3)
        #expect(ReelPreload.related(after: 3, in: rows, allowSensitive: false) == nil)
        #expect(ReelPreload.related(after: 2, in: rows, allowSensitive: false) == nil)
    }

    @Test func oldUndoCannotAffectANewerAction() throws {
        let center = UndoCenter()
        var count = 0
        center.offer("a") { count += 1 }
        let old = try #require(center.current?.id)
        center.offer("b") { count += 2 }
        center.undo(old)
        let new = try #require(center.current?.id)
        center.undo(new)
        center.undo(new)
        #expect(count == 2)
    }

    @Test func forumDraftSuggestionsStayOnTopic() async {
        let posts = ["Game console recompilation", "Console repair", "Sailing"].map { makeItem($0).post }
        let matches = await DiscussionMatch.suggestions("console recompilation", posts: posts)
        #expect(matches.map(\.uri) == [posts[0].uri])
    }

    @Test func weeklyThreadActivityWaitsForNextDigestAndSurvivesRestart() throws {
        let name = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let watch = ForumWatch(account: "viewer", defaults: defaults)
        let start = Date(timeIntervalSince1970: 1000)
        watch.setWatched(true, for: watch.ticket("thread"))
        #expect(watch.preference(for: "thread") == .all)
        watch.setPreference(.weekly, for: "thread", now: start)
        let reply = ForumActivity(reply: "reply", at: start.addingTimeInterval(600))
        watch.receive([.init(ticket: watch.ticket("thread"), activity: reply, ownIDs: [])], now: start.addingTimeInterval(660))
        #expect(!watch.isUnread("thread"))
        let restored = ForumWatch(account: "viewer", defaults: defaults)
        #expect(restored.preference(for: "thread") == .weekly)
        restored.receive([.init(ticket: restored.ticket("thread"), activity: reply, ownIDs: [])], now: start.addingTimeInterval(604800))
        #expect(restored.isUnread("thread"))
    }

    @Test func tentativeReelIDsDoNotInvalidateMotionObservers() {
        let swipe = ReelSwipe()
        swipe.begin()
        let changes = Mutex(0)
        _ = withObservationTracking { swipe.moving } onChange: { changes.withLock { $0 += 1 } }
        for index in 0..<10_000 { swipe.track(String(index)) }
        #expect(changes.withLock { $0 } == 0)
        #expect(swipe.finish() == "9999")
        #expect(changes.withLock { $0 } == 1)
    }

    @Test func carouselObservationIsLimitedToTheDisplayedPost() {
        let images = OnePostImages()
        let changed = Mutex(false)
        _ = withObservationTracking { images.position(for: "a") } onChange: { changed.withLock { $0 = true } }
        images.set(1, for: "b")
        images.set(0, for: "a")
        #expect(!changed.withLock { $0 })
        images.set(2, for: "a")
        #expect(changed.withLock { $0 })
        #expect(images.position(for: "a") == 2 && images.position(for: "b") == 1)
    }

    @Test func threadHistoryPreservesVisibleIDsAcrossOverlappingAndStalePages() {
        func post(_ uri: String, parent: String) -> PostView {
            var post = makeItem(uri).post
            post.record?.reply = ReplyRef(root: StrongRef(uri: "root", cid: "root"),
                                          parent: StrongRef(uri: parent, cid: parent))
            return post
        }
        let parents = [post("3", parent: "2"), post("4", parent: "3")]
        var history = ThreadHistory()
        #expect(history.continuation(for: parents, focus: "5") == "2")
        let page = ThreadView()
        page.post = post("2", parent: "1")
        let first = ThreadView()
        first.post = post("1", parent: "root")
        page.parent = first
        first.parent = ThreadView()
        first.parent?.post = parents[0]
        history.prepend(page, requested: "2", before: parents, focus: "5")
        history.prepend(page, requested: "2", before: parents, focus: "5")
        let expanded = history.posts(before: parents)
        #expect(expanded.map(\.uri) == ["1", "2", "3", "4"])
        #expect(history.continuation(for: expanded, focus: "5") == "root")
        #expect(history.posts(before: [parents[1]]) == [parents[1]])
        history.prepend(ThreadView(), requested: "root", before: parents, focus: "5")
        #expect(history.continuation(for: expanded, focus: "5") == nil)
        #expect(history.continuation(for: [post("1", parent: "5")], focus: "5") == nil)
    }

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

    @Test func prefetchPlansOnlyTheLastMountedRowPerColumnAndCancelsOnExit() {
        let batch = LookaheadBatch()
        var planned = [Int]()
        var reconciled = [[Int]]()
        for index in 0..<20 {
            batch.submit(lane: index % 2) { isLast in
                planned.append(index)
                if isLast { reconciled.append(planned.sorted()) }
            }
        }
        batch.flush()
        #expect(planned.sorted() == [18, 19])
        #expect(reconciled == [[18, 19]])
        batch.submit(lane: 1) { _ in planned.append(20) }
        batch.cancel()
        batch.flush()
        #expect(planned.count == 2)
        batch.submit(lane: 0) { isLast in
            if isLast { reconciled.append([21]) }
        }
        batch.flush()
        #expect(reconciled == [[18, 19], [21]])
    }

    @Test func imagePersistenceDoesNotBlockDecodingOrResurrectClearedFiles() throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let queue = DispatchQueue(label: "image.testing")
        let cache = ImageDiskWrites(queue: queue, limit: 4)
        let generation = cache.generation
        let file = dir.appending(path: "one")
        let other = dir.appending(path: "two")
        let bytes = Data([1, 2, 3])
        queue.suspend()
        cache.enqueue(bytes, at: file, generation: generation)
        cache.enqueue(Data([4]), at: file, generation: generation)
        cache.enqueue(bytes, at: other, generation: generation)
        #expect(cache.pending(file) == bytes)
        #expect(cache.pending(other) == nil)
        #expect(!FileManager.default.fileExists(atPath: file.path))
        queue.resume()
        queue.sync {}
        #expect(cache.pending(file) == nil)
        #expect(try Data(contentsOf: file) == bytes)
        cache.enqueue(bytes, at: other, generation: generation)
        cache.clear(directory: dir)
        cache.enqueue(bytes, at: file, generation: generation)
        queue.sync {}
        #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path).isEmpty)
        cache.enqueue(bytes, at: file, generation: cache.generation)
        queue.sync {}
        #expect(try Data(contentsOf: file) == bytes)
    }

    @Test func diskTrimQueuesBehindWritesAndPreservesLaterImages() throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let queue = DispatchQueue(label: "image.trim.testing")
        let cache = ImageDiskWrites(queue: queue)
        let bytes = Data([1, 2, 3])
        queue.suspend()
        for n in 1...5 {
            cache.enqueue(bytes, at: dir.appending(path: String(n)), generation: cache.generation)
        }
        cache.trim(directory: dir, cap: 12)
        let latest = dir.appending(path: "latest")
        cache.enqueue(bytes, at: latest, generation: cache.generation)
        queue.resume()
        queue.sync {}
        #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path).count == 4)
        #expect(try Data(contentsOf: latest) == bytes)
    }

    @Test func mediaWindowFollowsBothDirectionsAndHonorsDisplayWidths() {
        let photos = (0..<12).map { index -> PostView in
            var post = makeItem("post-\(index)").post
            post.embed = EmbedView(images: [EmbedImageView(thumb: "https://test.example/\(index)",
                                                           fullsize: "https://test.example/full/\(index)")])
            return post
        }
        func window(_ i: Int, _ backward: Bool, _ layout: MediaWindow.Layout, wifi: Bool = true) -> MediaWindow {
            MediaWindow.plan(after: i, count: photos.count, backward: backward, width: 304,
                             layout: layout, wifi: wifi, allowSensitive: false) { photos[$0] }
        }
        let urls = PreviewURLs()
        for i in 0..<6 {
            let cached = MediaWindow.plan(after: i, count: photos.count, backward: false, width: 304,
                                          layout: .cards, wifi: true, allowSensitive: false,
                                          parse: urls.resolve) { photos[$0] }
            #expect(cached.pictures == window(i, false, .cards).pictures)
        }
        #expect(urls.misses == 11)
        let forward = window(2, false, .cards)
        #expect(forward.pictures.map(\.url.lastPathComponent) == ["3","4","5","6","7","8","9","10","11"])
        #expect(forward.pictures.allSatisfy { $0.width == 304 })
        #expect(window(2, true, .cards).pictures.map(\.url.lastPathComponent) == ["1","0"])
        #expect(window(11, false, .cards).pictures.isEmpty)
        #expect(window(0, true, .cards).pictures.isEmpty)
        let photosAhead = window(4, false, .photos)
        #expect(photosAhead.pictures.filter { $0.width == 608 }.map(\.url.path) == ["/full/5"])
        let cellular = window(4, false, .photos, wifi: false)
        #expect(cellular.pictures.count == 5)
        #expect(cellular.pictures.allSatisfy { $0.width == 304 })
    }

    @Test func pagePreviewBudgetCountsDistinctAllowedMediaInsteadOfText() {
        var rows = (0..<24).map { makeItem(String($0)) }
        for i in 10..<24 {
            let key = i == 12 ? 11 : i
            var post = rows[i].post
            post.embed = EmbedView(images: [EmbedImageView(thumb: "https://test.example/\(key)")])
            if i == 10 { post.labels = [ATLabel(val: "graphic-media")] }
            rows[i] = FeedViewPost(post: post)
        }
        let previews = FeedStore.pagePreviews(rows, width: 390, allowSensitive: false)
        #expect(previews.map(\.lastPathComponent) == ["11", "13", "14"])
        #expect(FeedStore.pagePreviews(rows, width: 180, allowSensitive: true).count == 10)
    }

    @Test func homePreloadsPastTextRowsAndKeepsTheNearestAvatars() {
        let author = ProfileViewBasic(did: "a", handle: "a.test", avatar: "https://test.example/face")
        var rows = (0..<21).map { makeItem(String($0)).post }
        rows[1] = makeItem("1", author: author).post
        rows[2] = makeItem("2", author: author).post
        rows[2].author.viewer = ViewerState(muted: true)
        rows[2].author.avatar = "https://test.example/muted"
        rows[12].embed = EmbedView(images: [EmbedImageView(thumb: "https://test.example/near")])
        rows[20].embed = EmbedView(images: [EmbedImageView(thumb: "https://test.example/far")])
        let window = MediaWindow.plan(after: 0, count: rows.count, backward: false,
                                      width: 182, layout: .cards, wifi: true,
                                      allowSensitive: false) { rows[$0] }
        #expect(window.pictures.map(\.url.lastPathComponent) == ["near", "face"])
        #expect(window.pictures.map(\.width) == [182, 44])
    }

    @Test func mediaWindowHandlesGalleriesAndUnplayableRows() {
        var gallery = makeItem("gallery").post
        gallery.embed = EmbedView(items: [EmbedGalleryImageView(thumbnail: "https://test.example/a"),
                                          EmbedGalleryImageView(fullsize: "https://test.example/b"),
                                          EmbedGalleryImageView(thumbnail: "https://test.example/c")])
        var movie = makeItem("movie").post
        movie.embed = EmbedView(type: "app.bsky.embed.video#view", playlist: "https://test.example/watch.m3u8",
                                thumbnail: "https://test.example/poster")
        var muted = movie
        muted.author.viewer = ViewerState(muted: true)
        var flagged = movie
        flagged.labels = [ATLabel(val: "graphic-media")]
        func window(_ posts: [PostView], _ layout: MediaWindow.Layout, wifi: Bool = true) -> MediaWindow {
            MediaWindow.plan(after: 0, count: posts.count + 1, backward: false, width: 390,
                             layout: layout, wifi: wifi, allowSensitive: false) { posts[$0 - 1] }
        }
        let grid = window([gallery, movie], .cards)
        #expect(grid.pictures.map(\.url.lastPathComponent) == ["a", "b", "c", "poster"])
        #expect(grid.clip?.url.lastPathComponent == "watch.m3u8")
        let album = window([gallery], .forum)
        #expect(album.pictures.map(\.url.lastPathComponent) == ["a", "b"])
        #expect(album.pictures.allSatisfy { $0.width == ForumAlbumLayout.slideWidth(390) })
        var photo = makeItem("photo").post
        photo.embed = EmbedView(images: [EmbedImageView(thumb: "https://test.example/photo")])
        #expect(window([photo, movie], .forum).pictures.map(\.width) == [390, 390])
        #expect(window([movie], .reels).pictures.first?.width == 600)
        #expect(window([movie], .profile).clip == nil)
        #expect(window([movie], .cards, wifi: false).clip == nil)
        #expect(window([flagged, muted], .cards).pictures.isEmpty)
        #expect(window([flagged, muted], .cards).clip == nil)
        #expect(window(Array(repeating: gallery, count: 30), .cards).pictures.count <= 10)
        movie.embed?.playlist = "file:///private/movie"
        #expect(window([movie], .cards).clip == nil)
    }

    @Test func discoveryUpdatesOnlyRevivedThreads() {
        let original = makeItem("root").post
        let thread = SavedThread.discovered(original, activity: .distantPast)
        #expect(thread.lastActivity == thread.created)
        #expect(thread.updatingActivity(nil) === thread)
        #expect(thread.updatingActivity(thread.created) === thread)
        let later = thread.created.addingTimeInterval(86400)
        let revived = thread.updatingActivity(later)
        #expect(revived.root == original)
        #expect(revived.created == thread.created)
        #expect(revived.lastActivity == later)
        #expect(revived.updatingActivity(thread.created) === revived)
    }

    @Test func renderedFeedRowsResolveOnlyTheirOwnMatchingRevision() {
        let store = InteractionStore()
        let row = makeItem("reel")
        let changed = Mutex(false)
        _ = withObservationTracking { store.currentRow(row) } onChange: { changed.withLock { $0 = true } }
        store.confirmEdit(makeItem("different").post, replacing: row.post.cid)
        #expect(!changed.withLock { $0 })
        var revision = row.post
        revision.cid = "edited"
        store.confirmEdit(revision, replacing: row.post.cid)
        #expect(changed.withLock { $0 })
        #expect(store.currentRow(row).id == row.id)
        #expect(store.currentRow(row).post.cid == "edited")
        var newer = row
        newer.post.cid = "latest"
        #expect(store.currentRow(newer).post.cid == "latest")
    }

    @Test func editChangesOnlyInvalidateObserversOfThatPost() {
        let store = InteractionStore()
        let a = makeItem("observed").post
        let b = makeItem("unrelated").post
        let changed = Mutex(false)
        _ = withObservationTracking {
            store.currentVersion(of: a)
        } onChange: { changed.withLock { $0 = true } }
        store.confirmEdit(b, replacing: b.cid)
        #expect(!changed.withLock { $0 })
        store.confirmEdit(a, replacing: a.cid)
        #expect(changed.withLock { $0 })
    }

    @Test func imageDisplayPinsExactHitsUpgradesPreviewsAndIgnoresOldLoads() {
        let display = ImageDisplay<String, Int>()
        let hit = display.resolve("a") { (1, true) }
        #expect(hit?.exact == true)
        #expect(display.resolve("a") { nil }?.image == 1)
        let changed = Mutex(false)
        let preview = withObservationTracking {
            display.resolve("b") { (2, false) }
        } onChange: { changed.withLock { $0 = true } }
        #expect(preview?.exact == false)
        display.finish("a", image: 9)
        #expect(!changed.withLock { $0 })
        #expect(display.resolve("b") { nil } == nil)
        display.finish("b", image: 3)
        #expect(changed.withLock { $0 })
        #expect(display.resolve("b") { nil }?.image == 3)
        #expect(display.resolve("c") { nil } == nil)
    }

    @Test func threadLayoutReusesRowsAndInvalidatesForVisibilitySortAndRefresh() {
        func node(_ id: String, likes: Int = 0, children: [ThreadView] = []) -> ThreadView {
            let result = ThreadView()
            result.post = makeItem(id).post
            result.post?.likeCount = likes
            result.replies = children
            return result
        }
        let branch = node("a", children: [node("nested"), ThreadView(), node("hidden")])
        let root = node("root", children: [branch, node("b", likes: 2), node("owner-hidden")])
        let cache = ThreadReplyLayout.Cache()
        var options = ThreadReplyLayout.Options(hidden: ["hidden"], hiddenByOwner: ["owner-hidden"])
        let first = cache.layout(for: root, options: options)
        #expect(first === cache.layout(for: root, options: options))
        #expect(first.topIDs == ["top-a", "top-b"])
        #expect(first.rows.map(\.id) == ["top-a", "nest-nested", "top-b"])
        #expect(first.rows.first?.childCount == 2)
        options.sort = .mostLikes
        #expect(cache.layout(for: root, options: options).topIDs == ["top-b", "top-a"])
        options.showingHidden = true
        #expect(cache.layout(for: root, options: options).rows.last?.hiddenByOwner == true)
        options.hidden = []
        #expect(cache.layout(for: root, options: options).rows.map(\.id).contains("nest-hidden"))
        options.collapsed = ["a"]
        let folded = cache.layout(for: root, options: options)
        #expect(folded.rows.map(\.id) == ["top-b", "top-a", "top-owner-hidden"])
        #expect(folded.rows[1].collapsed && !folded.rows[1].continues)
        let fresh = node("root", children: [node("new")])
        #expect(cache.layout(for: fresh, options: options).topIDs == ["top-new"])
    }

    @Test func threadLayoutCapsIndentAndKeepsContinuationLinks() {
        let root = ThreadView()
        let partial = ThreadView()
        partial.post = makeItem("partial").post
        partial.post?.replyCount = 3
        var parent = root
        for index in 0..<18 {
            let child = ThreadView()
            child.post = makeItem(String(index)).post
            parent.replies = [child]
            parent = child
        }
        root.replies?.append(partial)
        let rows = ThreadReplyLayout.Cache().layout(for: root, options: .init()).rows
        #expect(rows.count == 14)
        #expect(rows.map(\.indent).max() == 5)
        #expect(rows.filter(\.continues).compactMap { $0.node.post?.uri } == ["12", "partial"])
    }

    private let feedA = FeedSource(kind: .custom, label: "A", uri: "at://did:plc:a/app.bsky.feed.generator/a")
    private let feedB = FeedSource(kind: .custom, label: "B", uri: "at://did:plc:b/app.bsky.feed.generator/b")

    private func recoveryStore(_ sources: [FeedSource], loader: @escaping FeedStore.SourceLoader) throws -> FeedStore {
        let suite = "Recovery-" + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = AppSettings(defaults: defaults)
        settings.restoreMix(home: sources.map { FeedMixEntry(source: $0) }, reels: [])
        settings.mediaMode = .all
        settings.hideSeen = false
        return FeedStore(session: SessionStore(), settings: settings, sourceLoader: loader)
    }

    private func waitForRecovery(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(6)
        while !condition() && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        try #require(condition())
    }

    @Test func aFailedGeneratorDoesNotSkipLaterFeedsOrReplayHealthyReads() async throws {
        let other = FeedSource(kind: .custom, label: "C", uri: "at://c")
        var calls: [String: Int] = [:]
        let store = try recoveryStore([feedA, feedB, other, BuiltinFeeds.following]) { source, _ in
            calls[source.id, default: 0] += 1
            if source == feedA && calls[source.id] == 1 {
                throw XRPCError(status: 503, message: "Upstream service unreachable")
            }
            if source == feedB || source == other { try await Task.sleep(for: .milliseconds(40)) }
            if source == feedA { return .init(feed: [makeItem(feedB.id), makeItem(feedA.id)]) }
            return .init(feed: [makeItem(source.id)])
        }
        await store.refresh()
        let original = store.items
        #expect(store.error == nil)
        #expect(Set(original.map(\.post.uri)) == [feedB.id, other.id, "timeline"])
        try await waitForRecovery { store.items.count == 4 }
        #expect(store.items.dropLast() == original[...])
        #expect(store.items.last?.post.uri == feedA.id)
        #expect(calls == [feedA.id: 2, feedB.id: 1, other.id: 1, "timeline": 1])
    }

    @Test func firstUsablePostsAppearBeforeSlowFeedAndStayInPlace() async throws {
        let (gate, release) = AsyncStream<Void>.makeStream()
        let store = try recoveryStore([feedA, feedB]) { source, _ in
            if source == feedB {
                for await _ in gate {}
            }
            return .init(feed: (0..<20).map { makeItem("\(source.id)/\($0)") })
        }
        let task = Task { await store.refresh() }
        defer { task.cancel() }
        try await waitForRecovery { !store.items.isEmpty }
        let first = store.items
        #expect(store.isLoading)
        release.finish()
        await task.value
        #expect(store.items.starts(with: first))
        #expect(Set(store.items.map(\.id)).count == 40)
    }

    @Test func allSourcesRecoverWithoutScrollingAndKeepTheFailedCursor() async throws {
        var cursors: [String?] = []
        let store = try recoveryStore([feedA]) { _, cursor in
            cursors.append(cursor)
            switch cursors.count {
            case 1: throw XRPCError(status: 502, message: "Upstream service unreachable")
            case 2: return .init(cursor: "next", feed: [makeItem("first")])
            case 3: throw URLError(.timedOut)
            default: return .init(feed: [makeItem("first"), makeItem("next")])
            }
        }
        await store.refresh()
        #expect(store.error?.contains("Retrying") == true)
        try await waitForRecovery { store.items.count == 1 }
        #expect(store.error == nil)
        await store.loadMore()
        #expect(store.items.map(\.post.uri) == ["first"])
        try await waitForRecovery { store.items.count == 2 }
        #expect(store.items.map(\.post.uri) == ["first", "next"])
        #expect(cursors == [nil, nil, "next", "next"])
        #expect(store.error == nil)
    }

    @Test func healthyFeedCanPageDuringARecoveryRequest() async throws {
        let (gate, release) = AsyncStream<Void>.makeStream()
        var attempts = 0
        let store = try recoveryStore([feedA, feedB]) { source, cursor in
            if source == feedA {
                attempts += 1
                if attempts == 1 { throw XRPCError(status: 502) }
                for await _ in gate {}
                return .init(feed: [makeItem("recovered")])
            }
            if cursor == nil {
                return .init(cursor: "b2", feed: (0..<20).map { makeItem("first-\($0)") })
            }
            return .init(feed: [makeItem("second")])
        }
        await store.refresh()
        let retry = Task { await store.retry() }
        defer { retry.cancel() }
        try await waitForRecovery { attempts == 2 }
        await store.loadMore()
        #expect(store.items.last?.post.uri == "second")
        release.finish()
        await retry.value
        #expect(store.items.last?.post.uri == "recovered")
        #expect(store.items.count == 22)
        #expect(attempts == 2)
    }

    @Test func newMixDiscardsScheduledRetries() async throws {
        var reads = 0
        let store = try recoveryStore([feedA, feedB]) { source, _ in
            if source == feedA {
                reads += 1
                throw XRPCError(status: 502)
            }
            return .init(feed: [makeItem("b")])
        }
        await store.refresh()
        store.settings.soloFeed(feedB)
        await store.refresh()
        try await Task.sleep(for: .milliseconds(2200))
        #expect(reads == 1)
        #expect(store.items.map(\.post.uri) == ["b"])
    }

    @Test func retryDelaysRespectServerHintsAndStopForPermanentFailures() throws {
        let now = ContinuousClock.now
        let first = try #require(FeedFailure(error: URLError(.timedOut), previous: nil, now: now))
        #expect(first.retryAt == now + .seconds(2))
        let second = FeedFailure(error: XRPCError(status: 502), previous: first, now: now)
        #expect(second?.retryAt == now + .seconds(4))
        let limited = XRPCError(status: 429, retryAfterMs: 65_000)
        #expect(FeedFailure(error: limited, previous: nil, now: now)?.retryAt == now + .seconds(65))
        for status in [400, 401, 403, 404, 429] {
            #expect(FeedFailure(error: XRPCError(status: status), previous: nil)?.retryAt == nil)
        }
        #expect(FeedFailure(error: XRPCError(status: 503, retryAfterMs: Int.max), previous: nil)?.retryAt == nil)
        #expect(FeedFailure(error: CancellationError(), previous: nil) == nil)
    }

    @Test func gridPopulatesBothColumnsAfterSingleColumnModesAndPagination() {
        let rows = (0..<40).map { makeItem("at://\($0)") }
        let packing = MasonryDistributeCache<FeedViewPost>()
        let scope = UUID()
        func pack(_ mode: CardViewMode, _ count: Int) -> [[Int]] {
            let columns = mode.forcedColumns ?? 2
            let result = packing.pack(Array(rows.prefix(count)), columns: columns, width: columns == 1 ? 390 : 189,
                                      mode: mode, textOnly: false, typeSize: .large, appendScope: scope, spacing: 4) { item, _ in
                item.id == rows[0].id ? .nan : 80
            }
            return result.map { column in column.indices.map { column.sourceIndex($0) } }
        }
        for mode in [CardViewMode.oneColumn, .artOnly, .oneColumn] {
            #expect(pack(mode, 25) == [Array(0..<25)])
            for count in [2, 25, 40] {
                let columns = pack(.full, count)
                #expect(columns.count == 2)
                #expect(columns.allSatisfy { !$0.isEmpty })
                #expect(columns.flatMap { $0 }.sorted() == Array(0..<count))
            }
        }
    }

    @Test func unchangedGridSkipsReadingExistingIDsAndOnlyMeasuresNewRows() {
        final class Row: Identifiable {
            let key: Int
            var reads = 0
            init(_ key: Int) { self.key = key }
            var id: Int { reads += 1; return key }
        }
        let rows = (0..<1020).map(Row.init)
        let cache = MasonryDistributeCache<Row>()
        var measured = 0
        func pack(_ count: Int, _ scope: UUID) -> [MasonryColumn<Row>] {
            cache.pack(Array(rows.prefix(count)), columns: 2, width: 180,
                       mode: .full, textOnly: false, typeSize: .large,
                       appendScope: scope, trustedPrefix: true, spacing: 4) { _, _ in
                measured += 1
                return 85
            }
        }
        let scope = UUID()
        _ = pack(1000, scope)
        _ = pack(1000, scope)
        let result = pack(1020, scope)
        #expect(rows.allSatisfy { $0.reads == 0 })
        #expect(measured == 1020)
        #expect(result.map(\.count) == [510, 510])
        _ = pack(1020, UUID())
        #expect(measured == 2040)
    }

    @Test func profileVisibilityFollowsAppendsHidesAndRefreshes() {
        let first = ProfileRowData(makeItem("first"))
        var reply = makeItem("reply")
        reply.reply = FeedReplyRef(root: ThreadPostBox(uri: "first"))
        let second = ProfileRowData(reply)
        let cache = ProfileVisibleRows()
        var source = UUID()
        func visible(_ rows: [ProfileRowData], hidden: Set<String> = [], mode: MediaMode = .all) -> [ProfileRowData] {
            cache.update(rows, source: source, mode: mode, safeOnly: false, followsMode: true, hidden: hidden)
        }
        #expect(visible([first]) == [first])
        let scope = cache.scope
        #expect(visible([first, second]) == [first, second])
        #expect(cache.scope == scope)
        #expect(cache.roots == ["first"])
        #expect(visible([first, second], hidden: ["reply"]) == [first])
        #expect(cache.scope != scope)
        #expect(cache.roots.isEmpty)
        #expect(visible([first, second], mode: .video).isEmpty)
        #expect(visible([first, second]) == [first, second])
        source = UUID()
        #expect(visible([second, first]) == [second, first])
    }

    @Test func spoilerDetectionMatchesSegmentParsing() {
        for text in ["plain", "|", "||", "|||", "||||", "😀||hidden||", "line||a\nb||more||", "a|b|c"] {
            #expect(RichText.hasSpoilers(text) == RichText.spoilerSegments(text).contains { $0.isSpoiler })
        }
    }

    @Test func linkRepliesKeepOrderAndLimitDepth() {
        let root = ThreadView()
        let sibling = ThreadView()
        sibling.post = makeItem("last").post
        var parent = root
        for depth in 0...10 {
            let child = ThreadView()
            child.post = makeItem(String(depth)).post
            parent.replies = [child]
            parent = child
        }
        root.replies?.append(contentsOf: [ThreadView(), sibling])
        let rows = LinkReplyRow.rows(root)
        #expect(rows.map { $0.post.uri } == (0...8).map { String($0) } + ["last"])
        #expect(rows.map { $0.indent } == [0, 1, 2, 3, 4, 5, 5, 5, 5, 0])
    }

    @Test func firstReelWaitsForItsOwnFeedAndHonorsMediaRestrictions() {
        let store = FeedStore(session: SessionStore(), settings: AppSettings(), channel: .onePost)
        #expect(store.shownItems.isEmpty && store.awaitingFirstPage)
        var post = makeItem("first").post
        #expect(ReelPreload.playlist(for: post, allowSensitive: true) == nil)
        let playlist = "https://video.example/first.m3u8"
        post.embed = EmbedView(type: "app.bsky.embed.video#view", playlist: playlist)
        #expect(ReelPreload.playlist(for: post, allowSensitive: false)?.absoluteString == playlist)
        post.labels = [ATLabel(val: "graphic-media")]
        #expect(ReelPreload.playlist(for: post, allowSensitive: false) == nil)
        post.author.viewer = ViewerState(muted: true)
        #expect(ReelPreload.playlist(for: post, allowSensitive: true) == nil)
    }

    @Test func reelPreparationOnlyChecksTheAdjacentPlayablePost() {
        let first = makeItem("first")
        var next = makeItem("next")
        let playlist = "https://video.example/watch.m3u8"
        var post = next.post
        post.embed = EmbedView(type: "app.bsky.embed.video#view", playlist: playlist)
        next = FeedViewPost(post: post)
        #expect(ReelPreload.playlist(after: 0, in: [first, next], allowSensitive: false)?.absoluteString == playlist)
        #expect(ReelPreload.playlist(after: 0, in: [first, first, next], allowSensitive: true) == nil)
        #expect(ReelPreload.playlist(after: 0, in: [next, next], allowSensitive: true) == nil)
        #expect(ReelPreload.playlist(after: 1, in: [first, next], allowSensitive: true) == nil)
        post.labels = [ATLabel(val: "graphic-media")]
        let sensitive = FeedViewPost(post: post)
        #expect(ReelPreload.playlist(after: 1, in: [next, first], allowSensitive: false, backward: true)?.absoluteString == playlist)
        #expect(ReelPreload.playlist(after: 0, in: [first, next], allowSensitive: true, backward: true) == nil)
        #expect(ReelPreload.playlist(after: 1, in: [sensitive, first], allowSensitive: false, backward: true) == nil)
        #expect(ReelPreload.playlist(after: 0, in: [first, sensitive], allowSensitive: false) == nil)
        #expect(ReelPreload.playlist(after: 0, in: [first, sensitive], allowSensitive: true) != nil)
        post.embed?.playlist = "file:///private/movie"
        #expect(ReelPreload.playlist(after: 0, in: [first, FeedViewPost(post: post)], allowSensitive: true) == nil)
    }

    @Test func mediaCacheTracksUpdatedURLsAndCaptions() {
        let cache = PostMediaCache()
        var post = makeItem("image").post
        post.embed = EmbedView(images: [EmbedImageView(thumb: "https://test.example/a", alt: "original")])
        #expect(cache.media(for: post) == PostMedia.from(post))
        #expect(cache.media(for: post)?.items.first?.alt == "original")
        post.embed?.images?[0].alt = "updated"
        post.embed?.images?[0].thumb = "https://test.example/b"
        #expect(cache.media(for: post)?.items.first?.alt == "updated")
        #expect(cache.media(for: post)?.items.first?.thumbURL?.lastPathComponent == "b")
        let original = post
        post.embed = nil
        #expect(cache.media(for: post) == nil)
        #expect(cache.media(for: post) == nil)
        post.embed = EmbedView(type: "app.bsky.embed.video#view", playlist: "https://test.example/video")
        #expect(cache.media(for: post)?.isVideo == true)
        post.likeCount = 100
        #expect(cache.media(for: post)?.isVideo == true)
        post.embed?.playlist = "https://test.example/replaced"
        #expect(cache.media(for: post)?.items.first?.playlistURL?.lastPathComponent == "replaced")
        #expect(cache.media(for: original)?.items.first?.alt == "updated")
    }

    @Test func masonryReadsTheLatestRowsAtTheirOriginalOffsets() {
        let rows = ["a", "b", "c", "d", "e"]
        let column = MasonryColumn(rows: rows, offsets: [0, 2, 4])
        #expect(Array(column) == ["a", "c", "e"])
        #expect(column.sourceIndex(1) == 2)
        #expect(Array(MasonryColumn(rows: rows, offsets: nil)) == rows)
        #expect(MasonryColumn(rows: rows, offsets: []).isEmpty)
    }

    @Test func paginationExtendsOnlyCurrentVisibilityAndPreservesFirstOccurrence() {
        let store = makeStore()
        let a = makeItem("at://a/\(UUID())")
        let b = makeItem("at://b/\(UUID())")
        var reply = makeItem("at://c/\(UUID())")
        reply.reply = FeedReplyRef(root: ThreadPostBox(uri: a.post.uri))
        let interactions = InteractionStore.shared
        defer { interactions.posts.removeValue(forKey: b.post.uri) }
        store.items = [a]
        #expect(store.positions.byID[a.id] == 0)
        let before = store.packingScope
        store.appendPage([b, a])
        #expect(store.packingScope == before)
        #expect(store.positions.byURI[a.post.uri] == 0)
        #expect(store.positions.byID[b.id] == 1)
        interactions.posts[b.post.uri] = .init(hidden: true)
        store.appendPage([reply])
        #expect(store.packingScope != before)
        #expect(store.positions.byID[reply.id] == 2)
        #expect(store.positions.roots == [a.post.uri])
        store.appendPage([b, reply])
        #expect(store.shownItems == [a, a, reply, reply])
        #expect(store.positions.byID[reply.id] == 2)
        interactions.posts.removeValue(forKey: b.post.uri)
        store.appendPage([a])
        #expect(store.positions.byID[reply.id] == 3)
        #expect(store.positions.byID[b.id] == 1)
        let after = store.packingScope
        store.items = Array(store.items.reversed())
        #expect(store.packingScope != after)
    }

    @Test func visiblePositionsFollowRepostsAndRefreshes() {
        let store = makeStore()
        let original = makeItem("at://author/post/a")
        var repost = original
        repost.reason = FeedReason(type: "reasonRepost", by: ProfileViewBasic(did: "did:plc:b", handle: "b.test"))
        var reply = makeItem("at://author/post/b")
        reply.reply = FeedReplyRef(root: ThreadPostBox(uri: original.post.uri))
        store.items = [repost, reply, original]
        #expect(store.shownItem(id: original.id) == original)
        #expect(store.shownItem(id: repost.id) == repost)
        #expect(store.firstVisible(in: [original.post.uri, reply.post.uri]) == repost)
        #expect(store.positions.roots == [original.post.uri])
        store.items = [original]
        #expect(store.positions.roots.isEmpty)
        #expect(store.shownItem(id: repost.id) == nil)
        #expect(store.firstVisible(in: [original.post.uri]) == original)
    }

    @Test func visibilityCacheFollowsContentAndHides() {
        let store = makeStore()
        let id = "at://did:plc:test/app.bsky.feed.post/" + UUID().uuidString
        let item = makeItem(id)
        let replacement = makeItem(id + "b")
        let interactions = InteractionStore.shared
        defer { interactions.posts.removeValue(forKey: id) }
        store.items = [item, replacement]
        #expect(store.positions.byID[replacement.id] == 1)
        interactions.posts[id] = .init(hidden: true)
        #expect(store.shownItems == [replacement])
        #expect(store.positions.byID[replacement.id] == 0)
        #expect(store.shownItem(id: item.id) == nil)
        store.items[1].post.likeCount = 7
        #expect(store.shownItems.first?.post.likeCount == 7)
        interactions.posts.removeValue(forKey: id)
        #expect(store.shownItems == store.items)
        #expect(store.positions.byID[replacement.id] == 1)
    }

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

    @Test func refreshFiltersNewAndRetainedPostsOnlyWhenEnabled() throws {
        let suite = "ReadFilter-" + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = AppSettings(defaults: defaults)
        let store = FeedStore(session: SessionStore(), settings: settings)
        let old = makeItem("at://old"), fresh = makeItem("at://fresh"), unread = makeItem("at://unread")
        store.items = [old, unread]
        settings.hideSeen = false
        settings.seenPostUris = [old.post.uri]
        store.updateReadSnapshot()
        #expect(!settings.hideSeen)
        #expect(store.shownItems == [old, unread])
        settings.hideSeen = true
        store.updateReadSnapshot()
        #expect(store.shownItems == [unread])
        store.items = store.mergedItems([fresh, old])
        settings.seenPostUris.append(fresh.post.uri)
        #expect(store.shownItems == [fresh, unread])
        store.updateReadSnapshot()
        #expect(store.shownItems == [unread])
        store.showRead()
        #expect(store.shownItems == [fresh, old, unread])
    }

    @Test func pullHidesVisibleAndReadCardsWithoutMarkingPrefetchedCards() throws {
        let suite = "HomePull-" + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = AppSettings(defaults: defaults)
        let store = FeedStore(session: SessionStore(), settings: settings)
        let first = makeItem("at://top"), old = makeItem("at://past"), next = makeItem("at://next")
        store.items = [first, old, next]
        settings.hideSeen = false
        settings.markSeen(old.post.uri)
        store.applyPullReadFilter(visible: [first.post.uri])
        #expect(!settings.hasSeen(first.post.uri))
        #expect(store.shownItems.count == 3)
        settings.hideSeen = true
        store.applyPullReadFilter(visible: [first.post.uri, "at://stale"])
        #expect(store.shownItems == [next])
        #expect(!settings.hasSeen(next.post.uri))
        #expect(!settings.hasSeen("at://stale"))
        #expect(AppSettings(defaults: defaults).hideSeen)
        settings.accountDid = "did:plc:other"
        #expect(settings.hideSeen)
        settings.hideSeen = false
        settings.accountDid = nil
        #expect(settings.hideSeen)
        store.showRead()
        #expect(store.shownItems == [first, old, next])
        settings.clearSeen()
    }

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
    @Test func unfollowWaitsForConfirmationAndRejectsStaleRequests() async throws {
        let store = InteractionStore()
        let viewer = "did:plc:viewer"
        let uri = "at://\(viewer)/app.bsky.graph.follow/first"
        let author = ProfileViewBasic(did: "did:plc:author", handle: "artist.example",
                                      viewer: ViewerState(following: uri))
        let prompt = try #require(store.unfollowRequest(for: author, viewer: viewer))
        #expect(prompt.profile.handle == author.handle)
        #expect(store.followUri(for: author) == uri)
        #expect(!store.canQuickFollow(author, viewer: viewer))

        var deletes: [String] = []
        await store.confirmUnfollow(prompt, viewer: "did:plc:other") { deletes.append($0) }
        store.follows[author.did] = uri + "2"
        await store.confirmUnfollow(prompt, viewer: viewer) { deletes.append($0) }
        #expect(deletes.isEmpty)
        #expect(store.followUri(for: author) == uri + "2")

        let current = try #require(store.unfollowRequest(for: author, viewer: viewer))
        await store.confirmUnfollow(current, viewer: viewer) { _ in throw CancellationError() }
        #expect(store.followUri(for: author) == uri + "2")
        await store.confirmUnfollow(current, viewer: viewer) { deletes.append($0) }
        await store.confirmUnfollow(current, viewer: viewer) { deletes.append($0) }
        #expect(deletes == [uri + "2"])
        #expect(store.followUri(for: author) == nil)
        #expect(store.unfollowRequest(for: author, viewer: viewer) == nil)
    }

    @Test func pendingOrUnrelatedRecordsCannotBeUnfollowed() {
        let store = InteractionStore()
        let author = ProfileViewBasic(did: "did:plc:author", handle: "artist.example")
        for uri in ["pending", "", "at://did:plc:viewer/app.bsky.feed.like/key",
                    "at://did:plc:other/app.bsky.graph.follow/key"] {
            store.follows[author.did] = uri
            #expect(store.unfollowRequest(for: author, viewer: "did:plc:viewer") == nil)
        }
    }

    @Test func quickFollowOnlyOffersAnEligibleNewFollow() {
        let store = InteractionStore()
        var author = ProfileViewBasic(did: "did:plc:author", handle: "person.example")
        let viewer = "did:plc:viewer"
        #expect(store.canQuickFollow(author, viewer: viewer))
        #expect(!store.canQuickFollow(author, viewer: nil))
        #expect(!store.canQuickFollow(author, viewer: author.did))
        author.viewer = ViewerState(blockedBy: true)
        #expect(!store.canQuickFollow(author, viewer: viewer))
        author.viewer = ViewerState(blocking: "at://block")
        #expect(!store.canQuickFollow(author, viewer: viewer))
        author.viewer = ViewerState(following: "at://follow")
        #expect(!store.canQuickFollow(author, viewer: viewer))
        store.follows[author.did] = ""
        #expect(store.canQuickFollow(author, viewer: viewer))
        store.follows[author.did] = "pending"
        #expect(!store.canQuickFollow(author, viewer: viewer))
    }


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

    @Test func doubleTapOnlyAddsAndNormalLikeCanStillUndo() async {
        let store = InteractionStore()
        let post = makePost(uri: "double")
        await store.changeReaction(.like, post: post, addOnly: true) { _ in
            #expect(store.actionState(for: post).likes == 1)
            #expect(store.likeState(for: post).liked)
            #expect(store.actionState(for: post).liked)
            #expect(store.likeUri(for: post) == nil)
            #expect(store.likeState(for: post).likes == 1)
            await store.changeReaction(.like, post: post, addOnly: true) { _ in
                Issue.record("A pending like should not start a second write")
                return nil
            }
            return "like"
        }
        await store.changeReaction(.like, post: post, addOnly: true) { _ in
            Issue.record("Double tapping should never delete a like")
            return nil
        }
        #expect(store.actionState(for: post).liked)
        await store.changeReaction(.like, post: post) { current in
            #expect(current == "like")
            return nil
        }
        #expect(!store.actionState(for: post).liked)
        #expect(store.actionState(for: post).likes == 0)
    }

    @Test func failedLikeDoesNotUndoRepostOrHide() async {
        let store = InteractionStore()
        let post = makePost(uri: "concurrent")
        await store.changeReaction(.like, post: post) { current in
            #expect(current == nil)
            #expect(store.likeCount(for: post) == 1)
            #expect(store.posts.isEmpty)
            await store.changeReaction(.like, post: post) { _ in
                Issue.record("duplicate request")
                return "duplicate"
            }
            await store.changeReaction(.repost, post: post) { _ in "repost" }
            store.hide(post.uri)
            throw URLError(.notConnectedToInternet)
        }
        #expect(store.likeCount(for: post) == 0)
        #expect(store.repostUri(for: post) == "repost")
        #expect(store.repostCount(for: post) == 1)
        #expect(store.isHidden(post.uri))
        let state = store.actionState(for: post)
        #expect(!state.liked && state.likes == 0)
        #expect(state.reposted && state.reposts == 1)
    }

    @Test func lateReactionsCannotOverwriteAnotherAccountOrForumVote() async {
        let store = InteractionStore()
        let post = makePost(uri: "same")
        await store.changeReaction(.like, post: post) { _ in
            store.reset()
            store.confirmForumLike(post: post, uri: "second-account")
            return "first-account"
        }
        #expect(store.likeUri(for: post) == "second-account")
        await store.changeReaction(.like, post: post) { current in
            #expect(current == "second-account")
            #expect(store.likeUri(for: post) == nil)
            store.confirmForumLike(post: post, uri: "new-vote")
            return nil
        }
        #expect(store.likeUri(for: post) == "new-vote")
    }

    @Test func likeFromDetailIsVisibleBeforeTheFirstReturnFrame() async throws {
        let store = InteractionStore()
        var card = makePost(uri: "home")
        card.likeCount = 4
        let frame = CGRect(x: 12, y: -45, width: 180, height: 390)
        let outline = try #require(GridLikeOutline(frame: frame, gridLiked: store.likeState(for: card).liked))
        #expect(outline.visibleFrame(for: card.uri, in: store) == nil)
        let detail = makePost(uri: card.uri)
        await store.changeReaction(.like, post: detail) { _ in
            #expect(outline.visibleFrame(for: card.uri, in: store) == frame)
            #expect(outline.visibleFrame(for: "another", in: store) == nil)
            #expect(store.likeState(for: card).liked)
            #expect(store.likeCount(for: card) == 5)
            return "like"
        }
        let refreshed = makePost(uri: card.uri, like: "like")
        store.reconcile(with: [refreshed])
        #expect(outline.visibleFrame(for: card.uri, in: store) == frame)
        #expect(store.likeState(for: card).liked)
        await store.changeReaction(.like, post: refreshed) { _ in
            #expect(outline.visibleFrame(for: card.uri, in: store) == nil)
            #expect(!store.likeState(for: refreshed).liked)
            return nil
        }
        #expect(outline.visibleFrame(for: card.uri, in: store) == nil)
        #expect(store.likeCount(for: card) == 4)
    }

    @Test func initiallyLikedCardLosesOutlineBeforeUnlikeCompletes() async throws {
        let store = InteractionStore()
        let card = makePost(uri: "liked", like: "original")
        let frame = CGRect(x: 194, y: -80, width: 180, height: 370)
        let outline = try #require(GridLikeOutline(frame: frame, gridLiked: store.likeState(for: card).liked))
        #expect(outline.visibleFrame(for: card.uri, in: store) == frame)
        await store.changeReaction(.like, post: card) { current in
            #expect(current == "original")
            #expect(outline.visibleFrame(for: card.uri, in: store) == nil)
            #expect(!store.likeState(for: card).liked)
            throw URLError(.notConnectedToInternet)
        }
        #expect(outline.visibleFrame(for: card.uri, in: store) == frame)
        #expect(store.likeState(for: card).liked)
        await store.changeReaction(.like, post: card) { _ in
            #expect(outline.visibleFrame(for: card.uri, in: store) == nil)
            return nil
        }
        #expect(outline.visibleFrame(for: card.uri, in: store) == nil)
        store.reconcile(with: [makePost(uri: card.uri)])
        #expect(outline.visibleFrame(for: card.uri, in: store) == nil)
        #expect(!store.likeState(for: card).liked)
        await store.changeReaction(.like, post: card) { current in
            #expect(current == nil)
            #expect(outline.visibleFrame(for: card.uri, in: store) == frame)
            return "new"
        }
        #expect(outline.visibleFrame(for: card.uri, in: store) == frame)
    }

    @Test func rejectedLikeDropsBothPreviewAndCardOutline() async throws {
        let store = InteractionStore()
        let card = makePost(uri: "failed")
        let outline = try #require(GridLikeOutline(frame: CGRect(x: 0, y: 0, width: 148, height: 100), gridLiked: false))
        await store.changeReaction(.like, post: card) { _ in
            #expect(outline.visibleFrame(for: card.uri, in: store) != nil)
            throw URLError(.notConnectedToInternet)
        }
        #expect(!store.likeState(for: card).liked)
        #expect(!store.actionState(for: card).liked)
        #expect(outline.visibleFrame(for: card.uri, in: store) == nil)
    }

    @Test func returningFromDetailKeepsReactionsOnOlderCards() {
        let store = InteractionStore()
        var home = makePost(uri: "post")
        home.likeCount = 10
        home.repostCount = 4
        var detail = makePost(uri: "post", like: "like", repost: "repost")
        detail.likeCount = 11
        detail.repostCount = 5
        store.posts["post"] = .init(likeUri: "like", likeDelta: 1, repostUri: "repost", repostDelta: 1)
        #expect(store.likeCount(for: detail) == 11)
        store.reconcile(with: [detail, home])
        #expect(store.override(for: "post") == nil)
        for card in [home, detail] {
            let state = store.actionState(for: card)
            #expect(state.liked && state.likes == 11)
            #expect(store.likeState(for: card).liked)
            #expect(state.reposted && state.reposts == 5)
            #expect(store.likeUri(for: card) == "like")
            #expect(store.likeCount(for: card) == 11)
            #expect(store.repostUri(for: card) == "repost")
            #expect(store.repostCount(for: card) == 5)
        }
        store.posts["post"] = .init(likeUri: .some(nil), likeDelta: -1, repostUri: .some(nil), repostDelta: -1)
        store.reconcile(with: [home, detail])
        #expect(store.likeUri(for: detail) == nil)
        #expect(store.likeCount(for: detail) == 10)
        #expect(store.repostUri(for: detail) == nil)
        #expect(store.repostCount(for: detail) == 4)
        let removed = store.actionState(for: detail)
        #expect(!removed.liked && removed.likes == 10)
        #expect(!store.likeState(for: detail).liked)
        #expect(!removed.reposted && removed.reposts == 4)
        store.reset()
        #expect(store.likeUri(for: detail) == "like")
        #expect(store.repostUri(for: detail) == "repost")
    }

    @Test func serverChangesEventuallyReplaceConfirmedReactions() {
        let store = InteractionStore()
        let card = makePost(uri: "post")
        let detail = makePost(uri: "post", like: "original")
        store.posts["post"] = .init(likeUri: "original", likeDelta: 1, updatedAt: .distantPast)
        store.reconcile(with: [detail])
        #expect(store.likeUri(for: card) == "original")
        store.reconcile(with: [card])
        #expect(store.likeUri(for: detail) == nil)
        store.reconcile(with: [makePost(uri: "post", like: "new")])
        #expect(store.likeUri(for: card) == "new")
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

struct FeedSnapshotTests {
    private func makeRow() -> FeedViewPost {
        let author = ProfileViewBasic(did: "did:plc:abc", handle: "abc.example")
        let post = PostView(uri: "at://did:plc:abc/app.bsky.feed.post/abc", cid: "c",
                            author: author, record: PostRecord(text: "hello"), likeCount: 3)
        return FeedViewPost(post: post, reply: FeedReplyRef(parent: ThreadPostBox(uri: "parent")),
                            reason: FeedReason(type: "reasonRepost", by: author))
    }

    @Test func copiedFeedSlotsKeepIndependentDataAndIdentity() {
        let a = makeRow()
        var b = a
        #expect(a == b)
        b.post.likeCount = 4
        #expect(a != b)
        #expect(a.id == b.id)
        #expect(a.post.likeCount == 3)
        #expect(Set([a, b]).count == 2)
        b.post.uri = "changed"
        b.reply?.parent?.uri = "new parent"
        b.reason?.by?.did = "did:plc:other"
        #expect(b.id == "changed|did:plc:other")
        #expect(a.id == "at://did:plc:abc/app.bsky.feed.post/abc|did:plc:abc")
        #expect(a.reply?.parent?.uri == "parent")
        b.reason = nil
        #expect(b.id == "changed|")
        #expect(MemoryLayout<FeedViewPost>.stride <= 64)
    }

    @Test func passingAPostSharesStorageUntilNestedFieldsChange() throws {
        let original = makeRow().post
        var copy = original
        copy.author.handle = "changed.test"
        copy.record = PostRecord(text: "draft")
        copy.embed = EmbedView(images: [EmbedImageView(alt: "original")])
        copy.viewer = ViewerState(like: "at://like")
        var edited = copy
        edited.viewer?.like = nil
        edited.record?.text = "changed"
        edited.embed?.images?[0].alt = "updated"
        #expect(copy.record?.text == "draft")
        #expect(copy.embed?.images?.first?.alt == "original")
        #expect(copy.viewer?.like == "at://like")
        #expect(original.author.handle != copy.author.handle)
        #expect(MemoryLayout<PostView>.stride == MemoryLayout<UnsafeRawPointer>.stride)
        let data = try JSONEncoder().encode(copy)
        let json = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(json["uri"] as? String == original.uri)
        #expect(json["author"] != nil && json["storage"] == nil)
        let decoded = try JSONDecoder().decode(PostView.self, from: data)
        #expect(Set([copy, edited, decoded]).count == 2)
    }

    @Test func feedSlotsUseTheOriginalWireShape() throws {
        let full = makeRow()
        for item in [full, FeedViewPost(post: full.post)] {
            let data = try JSONEncoder().encode(item)
            let fields = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
            let expected = item.reply == nil ? ["post"] : ["post", "reason", "reply"]
            #expect(fields.keys.sorted() == expected)
            let decoded = try JSONDecoder().decode(FeedViewPost.self, from: data)
            #expect(decoded == item)
            #expect(decoded.id == item.id)
            #expect(Set([item, decoded]).count == 1)
        }
    }

    @Test func lightweightMediaMatchesDisplayedItems() throws {
        let ratio = AspectRatio(width: 4, height: 5)
        let image = EmbedImageView(thumb: "https://example.org/s.jpg", aspectRatio: ratio)
        let gallery = EmbedGalleryImageView(thumbnail: image.thumb, fullsize: "https://example.org/l.jpg")
        let link = EmbedExternalView(uri: "https://example.org/a.gif?large=true")
        let playlist = "https://example.org/movie.m3u8"
        let type = "app.bsky.embed.video#view"
        let cases: [EmbedView] = [
            EmbedView(images: [image, image]), EmbedView(images: [], items: [gallery]),
            EmbedView(type: type, playlist: playlist, alt: "clip", aspectRatio: ratio),
            EmbedView(media: EmbedMediaBox(images: [image])),
            EmbedView(media: EmbedMediaBox(items: [gallery, gallery])),
            EmbedView(media: EmbedMediaBox(type: type, playlist: playlist)),
            EmbedView(external: link)
        ]
        let descriptions = ["2 images, no descriptions", "Image, no description", "Video: clip",
                            "Image, no description", "2 images, no descriptions", "Video, no description",
                            "Image, no description"]
        let heights: [CGFloat] = [250, 100, 125, 125, 200, 56.25, 100]
        for (i, embed) in cases.enumerated() {
            let source = try #require(PostMedia.source(embed))
            let media = try #require(PostMedia.from(embed: embed))
            #expect(source.isVideo == (i == 2 || i == 5))
            #expect(source.count == media.items.count)
            #expect(source.first == media.items.first)
            #expect(source.previewURL == (media.items.first?.thumbURL ?? media.items.first?.fullURL))
            #expect(source.textAlternative(sensitive: true) == (source.isVideo ? "Video" : (source.count == 1 ? "Photo" : "2 photos")))
            #expect(source.accessibilityDescription == descriptions[i])
            #expect(source.sumHeights { 100 / $0 } == heights[i])
        }
        #expect(PostMedia.source(EmbedView(images: [], items: [])) == nil)
        #expect(PostMedia.source(EmbedView(type: type)) == nil)
        #expect(PostMedia.from(embed: cases[0])?.items.first?.fullURL?.absoluteString == image.thumb)
        #expect(PostMedia.from(embed: cases[1])?.items.first?.fullURL?.absoluteString == gallery.fullsize)
        #expect(PostMedia.from(embed: cases[5])?.items.first?.playlistURL?.absoluteString == playlist)
    }
}
