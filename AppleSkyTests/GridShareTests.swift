import Foundation
import Testing
import SwiftUI
@testable import AppleSky

struct GridShareTests {
    @Test func liveRefreshKeepsRecipientsInPlaceUntilNextOpen() {
        func peer(_ name: String, _ conversation: String) -> GridPeer {
            GridPeer(profile: ProfileViewBasic(did: name, handle: name), conversation: conversation)
        }
        let visible = [peer("A", "old"), peer("B", "b"), peer("C", "removed")]
        let latest = [peer("D", "d"), peer("B", "b"), peer("A", "new")]
        let result = GridPeer.keepingOrder(visible, refreshed: latest)
        #expect(result.map(\.id) == ["A", "B", "D"])
        #expect(result.first?.conversation == "new")
        #expect(GridPeer.keepingOrder([], refreshed: latest).map(\.id) == ["D", "B", "A"])
        #expect(GridPeer.keepingOrder(visible, refreshed: []).isEmpty)
    }

    @Test func imageExportIncludesLinkOnlyCardsAndRespectsRestrictions() {
        let author = ProfileViewBasic(did: "did:plc:artist", handle: "artist.example")
        var post = PostView(uri: "at://test", cid: "c", author: author, record: PostRecord(text: ""))
        #expect(!PostImagePolicy.allows(post))
        post.embed = EmbedView(external: EmbedExternalView(uri: "https://example.org/post", title: "Example"))
        #expect(PostImagePolicy.allows(post))
        #expect(PostImagePolicy.link(post)?.title == "Example")
        post.embed?.external?.labels = [ATLabel(val: "!hide")]
        #expect(!PostImagePolicy.allows(post))
        post.embed = EmbedView(external: EmbedExternalView(uri: "file:///local"))
        #expect(!PostImagePolicy.allows(post))
    }

    @Test func downloadsOnlyIncludeTheAuthorsOwnFullSizeMedia() throws {
        let author = ProfileViewBasic(did: "did:plc:artist", handle: "artist.example")
        var post = PostView(uri: "at://test", cid: "c", author: author, record: PostRecord(text: "Post"))
        #expect(PostDownload(post) == nil)
        let urls = ["one", "two"].compactMap { URL(string: "https://example.org/\($0).jpg") }
        let images = urls.map { EmbedImageView(thumb: "https://example.org/thumb", fullsize: $0.absoluteString) }
        post.embed = EmbedView(images: images)
        #expect(PostDownload(post) == .photos(urls))
        post.author.handle = ""
        #expect(PostDownload(post) == nil)
        post.author = author
        let quote = EmbedRecordView(uri: "other", author: author, value: PostRecord(text: "Quoted"),
                                    embeds: [EmbedView(images: images)])
        post.embed = EmbedView(record: quote)
        #expect(PostDownload(post) == nil)
        post.embed?.media = EmbedMediaBox(images: [images[1]])
        #expect(PostDownload(post) == .photos([urls[1]]))
        post.labels = [ATLabel(val: "!hide")]
        #expect(PostDownload(post) == nil)
        post.labels = nil
        post.embed = EmbedView(images: [EmbedImageView(thumb: "https://example.org/thumb")])
        #expect(PostDownload(post) == nil)
        post.embed = EmbedView(external: EmbedExternalView(uri: "https://example.org/file.gif"))
        #expect(PostDownload(post) == nil)
    }

    @Test func videoDownloadNeedsTheOriginalVideoReference() throws {
        let author = ProfileViewBasic(did: "did:plc:artist", handle: "artist.example")
        var post = PostView(uri: "at://test", cid: "post", author: author, record: PostRecord(text: "Video"),
                            embed: EmbedView(type: "app.bsky.embed.video#view", playlist: "https://example.org/master.m3u8"))
        #expect(PostDownload(post) == nil)
        let raw = #"{"$type":"app.bsky.embed.video","video":{"ref":{"$link":"original"}}}"#
        post.record?.embed = try JSONDecoder().decode(RawEmbed.self, from: Data(raw.utf8))
        #expect(PostDownload(post) == .video(did: author.did, cid: "original"))
    }

    @MainActor @Test func relatedActionRequiresUsableSource() {
        let index = PostMatchIndex()
        let author = ProfileViewBasic(did: "did:plc:artist", handle: "artist.example")
        var post = PostView(uri: "at://test", cid: "c", author: author, record: PostRecord(text: "Post"))
        #expect(!index.canFindRelated(post))
        post.embed = EmbedView(images: [EmbedImageView(fullsize: "https://example.org/photo.jpg")])
        #expect(index.canFindRelated(post))
        post.labels = [ATLabel(val: "!hide")]
        #expect(!index.canFindRelated(post))
    }

    @MainActor @Test func shareFooterFitsPhoneWidths() throws {
        let url = try #require(URL(string: "https://example.org/post"))
        let author = ProfileViewBasic(did: "did:plc:artist", handle: "artist.example")
        let post = PostView(uri: "at://test", cid: "c", author: author, record: PostRecord(text: "Post"),
                            embed: EmbedView(images: [EmbedImageView(fullsize: "https://example.org/photo.jpg")]))
        for width: CGFloat in [320, 375, 390, 430] {
            let row = ShareActionRow(url: url, post: post, onImage: {}, onBoard: {}, onSimilar: {}).environment(\.dynamicTypeSize, .large)
            let renderer = ImageRenderer(content: row)
            renderer.proposedSize = ProposedViewSize(width: width, height: nil)
            var measured = CGSize.zero
            renderer.render { size, _ in measured = size }
            #expect(abs(measured.width - width) < 0.5)
            #expect(measured.height >= 68)
            #expect(measured.height <= 96)
        }
    }

    @MainActor @Test func coverCannotResizeItsColumn() throws {
        for width: CGFloat in [160, 177, 208, 300] {
            for size in [CGSize(width: 900, height: 120), CGSize(width: 60, height: 960)] {
                let cover = BoardCoverFrame { Color.blue.frame(width: size.width, height: size.height) }
                let renderer = ImageRenderer(content: cover)
                renderer.proposedSize = ProposedViewSize(width: width, height: nil)
                renderer.scale = 1
                let image = try #require(renderer.cgImage)
                #expect(image.width == Int(width))
                #expect(image.height == 120)
            }
        }
    }

    @Test func frequencyWinsThenRecencyThenStableID() {
        var index = GridShareIndex(owner: "me")
        for (peer, id, time) in [("a","1",1), ("a","2",2), ("c","1",9), ("b","1",9), ("d","1",7), ("d","1",7)] {
            index.add(peer: peer, sender: "me", message: id, at: Date(timeIntervalSince1970: Double(time)))
        }
        #expect(index.ordered == ["a", "b", "c", "d"])
    }

    @Test func ignoresInboundDeletedMissingAndSelf() {
        var index = GridShareIndex(owner: "me")
        index.add(peer: "peer", sender: "peer", message: "a", at: .now)
        index.add(peer: "peer", sender: "other", message: "b", at: .now)
        index.add(peer: "me", sender: "me", message: "c", at: .now)
        index.add(peer: "peer", sender: "me", message: "d", at: .now, deleted: true)
        index.add(peer: "peer", sender: "me", message: "", at: .now)
        #expect(index.ordered.isEmpty)
    }

    @Test func countAcrossOverlappingPagesAndIgnoreDeleted() async throws {
        let result = try await GridShareIndex.count(owner: "me", peer: "peer") { cursor in
            let one = GridMessagePage.Stamp(id: "1", sender: .init(did: "me"), sentAt: "2025-01-01T00:00:00Z", type: nil)
            if cursor == nil { return GridMessagePage(messages: [one], cursor: "next") }
            let two = GridMessagePage.Stamp(id: "2", sender: .init(did: "me"), sentAt: "2024-01-01T00:00:00Z", type: "chat.bsky.convo.defs#messageView")
            let deleted = GridMessagePage.Stamp(id: "3", sender: .init(did: "me"), sentAt: nil, type: "chat.bsky.convo.defs#deletedMessageView")
            return GridMessagePage(messages: [one, two, deleted], cursor: nil)
        }
        #expect(result.count == 2)
        #expect(result.latest == parseISODate("2025-01-01T00:00:00Z"))
    }

    @Test func largeHistoryFitsFiftyRequestsWithoutChangingScores() async throws {
        var requests = 0
        let score = try await GridShareIndex.count(owner: "me", peer: "them") { cursor in
            requests += 1
            let start = cursor.flatMap(Int.init) ?? 0
            let end = min(5000, start + GridMessagePage.limit)
            let stamps = (start..<end).map { id in
                GridMessagePage.Stamp(id: String(id), sender: .init(did: id.isMultiple(of: 2) ? "me" : "them"),
                                      sentAt: nil, type: nil)
            }
            return GridMessagePage(messages: stamps, cursor: end < 5000 ? String(end) : nil)
        }
        #expect(requests == 50)
        #expect(score.count == 2500)
    }

    @Test func interruptedHistoryDoesNotReturnPartialCounts() async {
        do {
            _ = try await GridShareIndex.count(owner: "me", peer: "peer") { cursor in
                if cursor != nil { throw URLError(.timedOut) }
                let one = GridMessagePage.Stamp(id: "first", sender: .init(did: "me"), sentAt: nil, type: nil)
                return GridMessagePage(messages: [one], cursor: "more")
            }
            Issue.record("An interrupted count must not enter the cache")
        } catch { #expect((error as? URLError)?.code == .timedOut) }
    }

    @Test func repeatedCursorStopsInsteadOfLooping() async {
        do {
            _ = try await GridShareIndex.count(owner: "me", peer: "peer") { _ in
                GridMessagePage(messages: [], cursor: "repeat")
            }
            Issue.record("Repeated cursor was accepted")
        } catch { #expect((error as? URLError)?.code == .cannotParseResponse) }
    }

    @Test func searchUsesNameAndHandleWithoutChangingFrequencyOrder() {
        let peers = ["z", "a", "b"].map { id in
            GridPeer(profile: ProfileViewBasic(did: id, handle: id + ".test", displayName: id == "b" ? "Other" : "Match"), conversation: id)
        }
        #expect(GridPeer.filter(peers, query: " mAtch ").map(\.id) == ["z", "a"])
        #expect(GridPeer.filter(peers, query: "@A.test").map(\.id) == ["a"])
        #expect(GridPeer.filter(peers, query: "  ").map(\.id) == ["z", "a", "b"])
        #expect(GridPeer.filter(peers, query: "unknown").isEmpty)
    }

    @Test func onlyAcceptedDirectChatsForThisAccount() {
        let me = ProfileViewBasic(did: "me", handle: "me.test")
        var peer = ProfileViewBasic(did: "p", handle: "p.test")
        var convo = ConvoView(id: "thread", members: [me,peer], status: "accepted")
        #expect(GridPeer.direct(convo, owner: "me")?.id == "p")
        #expect(GridPeer.direct(convo, owner: "elsewhere") == nil)
        convo.status = "request"
        #expect(GridPeer.direct(convo, owner: "me") == nil)
        convo.status = "accepted"
        convo.members.append(ProfileViewBasic(did: "q", handle: "q.test"))
        #expect(GridPeer.direct(convo, owner: "me") == nil)
        peer.viewer = ViewerState(blockedBy: true)
        convo.members = [me,peer]
        #expect(GridPeer.direct(convo, owner: "me") == nil)
    }

    @Test func inlineReplyUsesNewestAllowedDescendant() {
        struct Node { let id: String; let time: Double; let text: String; var replies: [Node] = [] }
        let newest = Node(id: "nested", time: 9, text: "Nested")
        let parent = Node(id: "parent", time: 1, text: "Old", replies: [newest])
        let hidden = Node(id: "hidden", time: 11, text: "Hidden")
        let result = ForumSummary(root: "root", replies: [parent, hidden], id: { $0.id == "hidden" ? "" : $0.id },
                                  date: { Date(timeIntervalSince1970: $0.time) }, children: { $0.replies })
        #expect(result.latest?.text == "Nested")
    }
}
