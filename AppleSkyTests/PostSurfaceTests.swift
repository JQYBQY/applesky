import SwiftUI
import Testing
@testable import AppleSky

struct PostSurfaceTests {
    @Test func tallCardsCountAsVisibleWhenTheyFillTheViewport() {
        let tallCard = CGSize(width: 320, height: 1_600)
        let viewport = CGRect(x: 0, y: -600, width: 320, height: 700)
        #expect(FeedCardVisibility(card: tallCard, viewport: viewport) == .partial)
        #expect(FeedCardVisibility(card: tallCard, viewport: viewport.offsetBy(dx: 0, dy: 800)) == .visible)
        #expect(FeedCardVisibility(card: tallCard, viewport: viewport.offsetBy(dx: 0, dy: 2_100)) == .partial)
        #expect(FeedCardVisibility(card: tallCard, viewport: viewport.offsetBy(dx: 0, dy: 2_200)) == .offscreen)
        let shortCard = CGSize(width: 320, height: 300)
        #expect(FeedCardVisibility(card: shortCard, viewport: viewport) == .partial)
        #expect(FeedCardVisibility(card: shortCard, viewport: viewport.offsetBy(dx: 0, dy: 100)) == .visible)
    }

    @Test func compactTotalsMatchOriginalRounding() {
        #expect(compactCount(nil).isEmpty)
        #expect(compactCount(0).isEmpty)
        #expect(compactCount(999) == "999")
        for n in [1_000, 1_049, 1_050, 1_051, 1_250, 1_950, 99_999, 999_949, 999_950,
                  1_000_000, 1_050_000, 1_050_001, 999_999_999, Int.max] {
            let k = n < 1_000_000
            let expected = String(format: k ? "%.1fK" : "%.1fM", Double(n) / (k ? 1_000 : 1_000_000))
                .replacingOccurrences(of: ".0", with: "")
            #expect(compactCount(n) == expected)
        }
    }

    @Test func onlyPositiveBookmarkCountsAppearOnPosts() {
        let author = ProfileViewBasic(did: "did:plc:test", handle: "author.test")
        for count in [nil, -1, 0, 1, 7500] as [Int?] {
            let post = PostView(uri: "post", cid: "cid", author: author, bookmarkCount: count)
            #expect(post.visibleBookmarkCount == ((count ?? 0) > 0 ? count : nil))
        }
    }

    @MainActor @Test func photosActionsUseCompactIntrinsicWidthsAndFitSmallScreens() {
        let author = ProfileViewBasic(did: "did:plc:test", handle: "author.test")
        let session = SessionStore()
        let router = Router()
        func measure(count: Int, width: CGFloat?, type: DynamicTypeSize) -> CGSize {
            let post = PostView(uri: "at://did:plc:test/app.bsky.feed.post/a", cid: "a", author: author,
                                replyCount: count, repostCount: count, likeCount: count)
            let row = PostActionCluster(post: post, onReply: {}, artFeed: true)
                .environment(session).environment(router).dynamicTypeSize(type)
            let renderer = ImageRenderer(content: row)
            renderer.proposedSize = ProposedViewSize(width: width, height: nil)
            var size = CGSize.zero
            renderer.render { measured, _ in size = measured }
            return size
        }
        let compact = measure(count: 0, width: nil, type: .large)
        #expect(compact.width >= 6 * 44 && compact.width < 300)
        for type in [DynamicTypeSize.large, .accessibility3] {
            for width: CGFloat in [304, 374, 414] {
                let size = measure(count: 999_900, width: width, type: type)
                #expect(size.width <= width + 1)
                #expect(size.height == 44)
            }
        }
    }

    @MainActor @Test func actionGroupsLeaveRoomBeforeBookmarksAndFitNarrowRows() {
        let author = ProfileViewBasic(did: "did:plc:test", handle: "author.test")
        let session = SessionStore()
        let router = Router()
        for count in [0, 129, 9_999, 999_900] {
            let post = PostView(uri: "at://did:plc:test/app.bsky.feed.post/a", cid: "a", author: author,
                                replyCount: count, repostCount: count, likeCount: count, bookmarkCount: count)
            let rows = [
                PostActionCluster(post: post, onReply: {}, timeline: true),
                PostActionCluster(post: post, onReply: {}, compact: true, showsMore: false, comment: true),
                PostActionCluster(post: post, onReply: {}, browserDock: true),
                PostActionCluster(post: post, onReply: {}, pills: true, showsMore: false),
                PostActionCluster(post: post, onReply: {})
            ]
            for row in rows {
                let extra: CGFloat = row.showsMore ? 0 : (row.pills ? 53 : 44)
                let renderer = ImageRenderer(content: row.environment(session).environment(router)
                    .dynamicTypeSize(.accessibility3))
                if count == 0 {
                    // Even with no width constraint the buttons form a compact group.
                    renderer.render { size, _ in
                        #expect(size.width + extra < (row.pills ? 345 : 300))
                    }
                }
                for width: CGFloat in [292, 358, 414] {
                    renderer.proposedSize = ProposedViewSize(width: width - extra, height: nil)
                    renderer.render { size, _ in
                        #expect(size.width + extra <= width + 1,
                                "Reels \(row.pills), browser \(row.browserDock), comments \(row.comment), timeline \(row.timeline), count \(count)")
                        #expect(size.height == (row.browserDock ? BrowserDock.minimumActionHeight : 44))
                    }
                }
            }
        }
    }

    @MainActor @Test func timelineActionsUseAvailableSpaceBeforeTrailingShare() throws {
        let author = ProfileViewBasic(did: "did:plc:test", handle: "author.test")
        let post = PostView(uri: "at://did:plc:test/app.bsky.feed.post/a", cid: "a", author: author)
        let row = PostActionCluster(post: post, onReply: {}, timeline: true)
            .frame(width: 368).environment(SessionStore()).environment(Router())
        let image = try #require(ImageRenderer(content: row).cgImage)
        var pixels = [UInt8](repeating: 0, count: 4 * image.width * image.height)
        pixels.withUnsafeMutableBytes { bytes in
            let ctx = CGContext(data: bytes.baseAddress, width: image.width, height: image.height,
                                bitsPerComponent: 8, bytesPerRow: 4 * image.width, space: CGColorSpaceCreateDeviceRGB(),
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
            ctx?.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        }
        func painted(_ x: Int) -> Bool {
            stride(from: x * 4 + 3, to: pixels.count, by: image.width * 4).contains { pixels[$0] > 32 }
        }
        // With a 390pt screen, 16pt leading and 6pt trailing margins, the
        // heart, reply and bookmark centers should be around 30, 150 and 210.
        #expect((19...24).contains(where: painted))
        #expect((144...156).contains(where: painted))
        #expect((204...216).contains(where: painted))
        #expect(!(236...270).contains(where: painted))
    }

    @MainActor @Test func multiDigitCountsKeepTheirNaturalWidthWhenThereIsSpace() throws {
        let author = ProfileViewBasic(did: "did:plc:test", handle: "author.test")
        let session = SessionStore()
        let router = Router()
        // Measure the rendered ink, since a row can fit while a label inside it is truncated.
        func columns(_ view: some View, threshold: UInt8 = 32) throws -> [Int] {
            let renderer = ImageRenderer(content: view)
            renderer.scale = 2
            let image = try #require(renderer.cgImage)
            var pixels = [UInt8](repeating: 0, count: 4 * image.width * image.height)
            pixels.withUnsafeMutableBytes { bytes in
                let ctx = CGContext(data: bytes.baseAddress, width: image.width, height: image.height,
                                    bitsPerComponent: 8, bytesPerRow: image.width * 4, space: CGColorSpaceCreateDeviceRGB(),
                                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
                ctx?.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
            }
            return (0..<image.width).map { x in
                stride(from: x * 4 + 3, to: pixels.count, by: image.width * 4).filter { pixels[$0] > threshold }.count
            }
        }
        for (likes, reposts, replies) in [(512, 79, 2), (5_400, 1_200, 18), (888, 888, 888)] {
            let post = PostView(uri: "at://did:plc:test/app.bsky.feed.post/a", cid: "a", author: author,
                                replyCount: replies, repostCount: reposts, likeCount: likes, bookmarkCount: reposts)
            // On a 390pt phone the Reels group gets 317pt after More and margins.
            // Filter out the translucent pill and measure the first icon at 2x.
            let reels = PostActionCluster(post: post, onReply: {}, pills: true, showsMore: false)
                .environment(session).environment(router)
            let ink = try columns(reels.frame(width: 317), threshold: 180)
            let leading = try #require(ink.firstIndex(where: { $0 > 0 }))
            #expect(leading >= 14 && leading < 42)
            for photos in [true, false] {
                let row = PostActionCluster(post: post, onReply: {}, artFeed: photos)
                    .environment(session).environment(router)
                let roomy = try columns(row.frame(width: 600)).reduce(0, +)
                let phone = try columns(row.frame(width: 368)).reduce(0, +)
                #expect(roomy > 0 && phone >= roomy * 97 / 100, "Lost count pixels for \(likes), \(reposts), \(replies)")
            }
        }
    }

    @MainActor @Test func gridRendersBothSidesAfterFullWidthLayouts() throws {
        let suite = "grid-" + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = AppSettings(defaults: defaults)
        let author = ProfileViewBasic(did: "did:plc:test", handle: "author.test")
        let rows = (0..<16).map { FeedViewPost(post: PostView(uri: "post-\($0)", cid: "cid", author: author)) }
        let packing = MasonryDistributeCache<FeedViewPost>()
        let scope = UUID()
        for mode in [CardViewMode.oneColumn, .full, .artOnly, .full] {
            settings.cardView = mode
            let grid = MasonryColumns(items: rows, containerWidth: 390, onReachEnd: nil,
                                      appendScope: scope, trustedPrefix: true, packing: packing,
                                      preloadEnabled: false) { item, width in
                Color.red.frame(width: width, height: 50)
            }
            let view = grid.frame(width: 390, height: 200, alignment: .top).clipped().environment(settings)
            let renderer = ImageRenderer(content: view)
            renderer.scale = 1
            let image = try #require(renderer.cgImage)
            // A single opaque row must cover both quarter points. Sample below
            // the first row too, to catch a column that stops after its first card.
            for x in [95, 195, 295] {
                for y in [20, 80, 135] {
                    let pixel = try #require(image.cropping(to: CGRect(x: x, y: y, width: 1, height: 1)))
                    var rgba = [UInt8](repeating: 0, count: 4)
                    rgba.withUnsafeMutableBytes { bytes in
                        let ctx = CGContext(data: bytes.baseAddress, width: 1, height: 1, bitsPerComponent: 8,
                                            bytesPerRow: 4, space: CGColorSpaceCreateDeviceRGB(),
                                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
                        ctx?.draw(pixel, in: CGRect(x: 0, y: 0, width: 1, height: 1))
                    }
                    // A stale full-width view would also paint both sides, but
                    // would fill the four-point gutter in the middle.
                    let gutter = mode == .full && x == 195
                    #expect(rgba[3] == (gutter ? 0 : 255))
                }
            }
        }
    }

    @MainActor @Test func photoRepostUsesItsNaturalWidthAtFullIconHeight() {
        let label = InlineActionLabel(system: "arrow.2.squarepath", count: nil, side: 19, matchHeight: true)
        var size = CGSize.zero
        ImageRenderer(content: label).render { measured, _ in size = measured }
        #expect(size.height == 19)
        #expect(size.width > size.height && size.width <= 32)
    }

    @MainActor @Test func reelCountsStayBesideTheirIcons() {
        #expect(InlineActionLabel.total(0) == "0")
        #expect(InlineActionLabel.total(129) == "129")
        for width: CGFloat in [320, 375, 390, 430] {
            // Subtract the row margins, Share and More, the five gaps and each capsule's padding.
            let available = (width - 20 - 44 - 48 - 4 * 4 - 5) / 4 - 16
            for type in [DynamicTypeSize.large, .accessibility3] {
                for (symbol, count) in [("bubble.left", 16), ("arrow.2.squarepath", 129),
                                        ("heart", 495), ("bookmark", 40), ("heart.fill", 999_900)] {
                    let label = InlineActionLabel(system: symbol, count: count, pill: true).dynamicTypeSize(type)
                    let renderer = ImageRenderer(content: label)
                    renderer.proposedSize = ProposedViewSize(width: available, height: nil)
                    var size = CGSize.zero
                    renderer.render { measured, _ in size = measured }
                    #expect(size.height >= 17 && size.height <= 22)
                    #expect(size.width > 20 && size.width <= available + 1)
                }
            }
        }
    }

    @MainActor @Test func emptyReplyDrawsItsQuoteInRegularAndTextOnlyThreads() throws {
        let suite = "quote-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = AppSettings(defaults: defaults)
        let author = ProfileViewBasic(did: "did:plc:test", handle: "author.test")
        let parent = StrongRef(uri: "at://did:plc:test/app.bsky.feed.post/a", cid: "a")
        let record = PostRecord(text: "", reply: ReplyRef(root: parent, parent: parent))
        let quote = EmbedRecordView(type: "app.bsky.embed.record#viewRecord",
                                    uri: "at://did:plc:test/app.bsky.feed.post/b", author: author,
                                    value: PostRecord(text: "This is the entire content of the reply."), embeds: [])
        var reply = PostView(uri: "at://did:plc:test/app.bsky.feed.post/c", cid: "c", author: author, record: record)
        func height(_ post: PostView) -> CGFloat {
            let view = CompactPostRow(post: post, indent: 1).frame(width: 390)
                .environment(settings).environment(SessionStore()).environment(Router())
            var h: CGFloat = 0
            ImageRenderer(content: view).render { size, _ in h = size.height }
            return h
        }
        for textOnly in [false, true] {
            settings.textOnly = textOnly
            reply.embed = nil
            let empty = height(reply)
            reply.embed = EmbedView(type: "app.bsky.embed.record#view", record: quote)
            #expect(height(reply) > empty + 32)
        }
    }

    @Test func unavailableQuotesStillHaveAPlaceholder() {
        for kind in ["viewBlocked", "viewNotFound", "viewDetached"] {
            let record = EmbedRecordView(type: "app.bsky.embed.record#" + kind, uri: "quote")
            #expect(EmbedView(record: record).quotedRecord == record)
            #expect(record.isBlocked || record.isNotFound || record.isDetached)
        }
    }

    @Test func threadLabelsUseReplyReferencesEvenWithoutParentSnapshots() {
        let root = StrongRef(uri: "at://did:plc:one/app.bsky.feed.post/a", cid: "a")
        let parent = StrongRef(uri: "at://did:plc:two/app.bsky.feed.post/b", cid: "b")
        let author = ProfileViewBasic(did: "did:plc:three", handle: "three.test")
        var item = FeedViewPost(post: PostView(uri: "post", cid: "c", author: author,
                                              record: PostRecord(reply: ReplyRef(root: root, parent: parent))))
        #expect(item.threadContext(roots: [])?.kind == .nestedReply)
        #expect(item.threadContext(roots: [])?.parentURI == parent.uri)
        #expect(item.threadContext(roots: [])?.title == "Thread reply")
        item.post.author.did = "did:plc:two"
        #expect(item.threadContext(roots: [])?.kind == .continuation)
        item.post.record?.reply?.parent = root
        #expect(item.threadContext(roots: [])?.kind == .reply)
        item.post.record?.reply = nil
        item.reply = FeedReplyRef(root: ThreadPostBox(uri: root.uri),
                                  parent: ThreadPostBox(uri: parent.uri, author: author))
        #expect(item.threadContext(roots: [])?.title == "Thread reply to @three.test")
        item.reply?.parent?.uri = root.uri
        #expect(item.threadContext(roots: [])?.title == "Replying to @three.test")
    }

    @Test func onlyReferencedRootsShowThreadStart() {
        let author = ProfileViewBasic(did: "did:plc:one", handle: "one.test")
        let item = FeedViewPost(post: PostView(uri: "root", cid: "a", author: author, replyCount: 42))
        #expect(item.threadContext(roots: []) == nil)
        #expect(item.threadContext(roots: ["other"]) == nil)
        #expect(item.threadContext(roots: ["root"])?.kind == .start)
    }

    @Test(arguments: [ColorScheme.light, .dark])
    func postsUseTheEffectiveScheme(_ scheme: ColorScheme) {
        var environment = EnvironmentValues()
        environment.colorScheme = scheme
        func brightness(_ surface: PostSurface) -> Float {
            let color = surface.resolve(in: environment).resolve(in: environment)
            #expect(color.opacity == 1)
            #expect(abs(color.red - color.green) < 0.001)
            #expect(abs(color.green - color.blue) < 0.001)
            return color.red
        }
        if scheme == .dark {
            #expect(brightness(.homeBackdrop) > brightness(.homePreview) + 0.06)
            #expect(brightness(.homePreview) < 0.08)
            #expect(brightness(.homePreview) > brightness(.readCard))
            #expect(PostSurface.backdrop.resolve(in: environment) == Color.canvas)
            #expect(brightness(.readCard) > brightness(.card))
            #expect(brightness(.card) == 0)
        } else {
            #expect(brightness(.homePreview) == brightness(.preview))
            #expect(brightness(.homeBackdrop) == brightness(.backdrop))
            #expect(brightness(.preview) == 1)
            #expect(brightness(.readCard) < brightness(.preview))
            #expect(brightness(.readCard) > brightness(.backdrop))
            #expect(brightness(.card) == 1)
            #expect((0.90...0.95).contains(brightness(.backdrop)))
        }
    }

    @MainActor @Test(arguments: [false, true])
    func timelineUsesContentHeightForNestedImageQuotes(profile: Bool) throws {
        let suite = "timeline-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = AppSettings(defaults: defaults)
        settings.cardView = .oneColumn
        let author = ProfileViewBasic(did: "did:plc:test", handle: "author.test")
        let text = PostRecord(text: String(repeating: "A paragraph of text that wraps.\n\n", count: 5))
        let photo = EmbedImageView(thumb: "https://example.invalid/photo",
                                   aspectRatio: AspectRatio(width: 782, height: 955))
        let inner = EmbedRecordView(uri: "inner", author: author, value: text,
                                    embeds: [EmbedView(images: [photo])])
        let quote = EmbedRecordView(uri: "quote", author: author, value: text,
                                    embeds: [EmbedView(images: [photo]), EmbedView(record: inner)])
        let post = PostView(uri: "outer", cid: "c", author: author, record: text,
                            embed: EmbedView(record: quote, media: EmbedMediaBox(images: [photo])))
        let row = PostCardView(item: FeedViewPost(post: post), width: 390, profileCard: profile)
            .environment(settings).environment(SessionStore()).environment(Router())
        let renderer = ImageRenderer(content: row)
        func height(_ proposal: CGFloat?) -> CGFloat {
            renderer.proposedSize = ProposedViewSize(width: 390, height: proposal)
            var measured: CGFloat = 0
            renderer.render { size, _ in measured = size.height }
            return measured
        }
        let natural = height(nil)
        #expect(natural > 900)
        #expect(abs(height(natural + 600) - natural) < 1)
    }

    @MainActor @Test func feedAuthorKeepsTheHandleWhenSpaceIsTight() {
        func measure(_ displayName: String?, width: CGFloat) -> CGSize {
            let author = ProfileViewBasic(did: "did:plc:test", handle: "artist.bsky.social", displayName: displayName)
            let renderer = ImageRenderer(content: FeedAuthorLabel(author: author, badgeSize: 12)
                .dynamicTypeSize(.large))
            renderer.proposedSize = ProposedViewSize(width: width, height: nil)
            var size = CGSize.zero
            renderer.render { measured, _ in size = measured }
            return size
        }
        let inline = measure("Artist", width: 300)
        let stacked = measure("Artist", width: 110)
        #expect(inline.width > 110)
        #expect(stacked.width <= 110)
        #expect(stacked.height > inline.height)
        #expect(measure(nil, width: 110).height == inline.height)
        #expect(measure("@artist.bsky.social", width: 110).height == inline.height)
    }
}
