import SwiftUI
import Testing
@testable import AppleSky

struct PostSurfaceTests {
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
            let available = (width - 28 - 2 * 44 - 5 * 5) / 4 - 6
            for type in [DynamicTypeSize.large, .accessibility3] {
                for (symbol, count) in [("bubble.left", 16), ("arrow.2.squarepath", 129),
                                        ("heart", 495), ("bookmark", 40), ("heart.fill", 999_900)] {
                    let label = InlineActionLabel(system: symbol, count: count).dynamicTypeSize(type)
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
