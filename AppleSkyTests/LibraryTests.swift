import Foundation
import Testing
@testable import AppleSky

@MainActor struct LibraryTests {
    func post(_ text: String, key: String = "first") -> PostView {
        let a = ProfileViewBasic(did: "did:plc:creator", handle: "artist.test", displayName: "Artist", avatar: nil)
        return PostView(uri: "at://did:plc:creator/app.bsky.feed.post/" + key, cid: key, author: a,
                        record: PostRecord(text: text, createdAt: isoNow()))
    }

    @Test func recentVisitsRefreshAcrossEditsAccountsAndClear() {
        let dir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let log = ReadingLog()
        let first = dir.appending(path: "one")
        log.activate("one", directory: first)
        for key in [2, 1, 3] {
            log.record(Visit(kind: .post, target: String(key), title: "Post", date: Date(timeIntervalSince1970: Double(key))))
        }
        #expect(log.recent.map(\.target) == ["3", "2", "1"])
        #expect(log.recent.count == 3)
        log.record(Visit(kind: .post, target: "1", title: "Edited"))
        #expect(log.recent.first?.title == "Edited")
        log.activate("two", directory: dir.appending(path: "two"))
        #expect(log.recent.isEmpty)
        log.activate("one", directory: first)
        #expect(log.recent.first?.title == "Edited")
        log.clear()
        log.activate("one", directory: first)
        #expect(log.recent.isEmpty)
    }

    @Test func historySearchCombinesWordsAcrossFieldsAndFiltersWithoutReordering() async throws {
        let visits = [
            Visit(kind: .profile, target: "did:plc:fox", title: "Café Fox", detail: "@fox.test"),
            Visit(kind: .post, target: "at://did:plc:fox/app.bsky.feed.post/abc", title: "@fox.test", detail: "A café #sketch"),
            Visit(kind: .video, target: "clip", title: "@fox.test", detail: "Sketch tutorial", seconds: 12),
            Visit(kind: .video, target: "done", title: "@fox.test", detail: "Sketch complete"),
            Visit(kind: .link, target: "https://art.test/fox", title: "art.test", detail: "/fox")
        ]
        func targets(_ query: String, _ category: HistorySearch.Filter = .all) async throws -> [String] {
            try await HistorySearch(query: query, filter: category, recent: visits).results().map(\.target)
        }
        #expect(try await targets("  \n ") == visits.map(\.target))
        #expect(try await targets("CAFE  @fox") == Array(visits.prefix(2)).map(\.target))
        #expect(try await targets("fox #sketch", .posts) == [visits[1].target])
        #expect(try await targets("fox", .profiles) == [visits[0].target])
        #expect(try await targets("sketch", .videos) == ["clip", "done"])
        #expect(try await targets("fox", .resume) == ["clip"])
        #expect(try await targets("https://art.test/fox", .links) == [visits[4].target])
        #expect(try await targets("sketch fox missing").isEmpty)
    }

    @Test func historySearchIsRedactedAndLocalToActiveAccount() async throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let log = ReadingLog()
        log.activate("a", directory: dir.appending(path: "a"))
        var art = post("Landscape")
        art.author.displayName = "Pine Studio"
        log.post(art)
        var flagged = post("hiddenword", key: "flagged")
        flagged.labels = [ATLabel(val: "nudity")]
        log.progress(flagged, seconds: 5, duration: 20)
        func search(_ query: String) async throws -> [Visit] {
            try await HistorySearch(query: query, filter: .all, recent: log.recent).results()
        }
        #expect(try await search("hiddenword").isEmpty)
        #expect(try await search("pine landscape").first?.target == art.uri)
        log.activate("b", directory: dir.appending(path: "b"))
        #expect(try await search("landscape").isEmpty)
        log.activate("a", directory: dir.appending(path: "a"))
        #expect(try await search("pine landscape").count == 1)
        log.clear()
        #expect(try await search("pine").isEmpty)
        log.activate(nil, directory: dir.appending(path: "guest"))
    }

    @Test func historyFilterNeverBuildsABlueskySearchRequest() {
        let query = "  fox sketch\n"
        #expect(SearchFilter.history.remoteRequest(for: query) == nil)
        #expect(SearchFilter.history.remoteRequest(for: "") == nil)
        for sort in PostSearchSort.allCases {
            #expect(SearchFilter.bluesky(sort).remoteRequest(for: " \n ") == nil)
            let request = SearchFilter.bluesky(sort).remoteRequest(for: query)
            #expect(request?.query == "fox sketch")
            #expect(request?.sort == sort)
        }
    }

    @Test func topicDragTracksPartialTravelAndCanReturnToEitherPage() {
        #expect(TwoPageMotion.fraction(offset: 100, width: 400) == 0.25)
        #expect(TwoPageMotion.fraction(offset: 300, width: 400) == 0.75)
        #expect(PostSearchSort.landing(offset: 1, width: 400) == .top)
        #expect(PostSearchSort.landing(offset: 399, width: 400) == .latest)
        #expect(PostSearchSort.landing(offset: 0, width: 0) == nil)
        #expect(PostSearchSort.landing(offset: .nan, width: 400) == nil)
    }

    @Test func relativeTimestampsNeverShowSeconds() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        for seconds in -10...59 {
            #expect(relativeTime(now.addingTimeInterval(-Double(seconds)), now: now) == "now")
        }
        for (seconds, label) in [(60, "1m"), (119, "1m"), (3599, "59m"), (3600, "1h"), (86400, "1d")] {
            #expect(relativeTime(now.addingTimeInterval(-Double(seconds)), now: now) == label)
        }
        #expect(relativeTime(isoNow()) == "now")
        #expect(relativeTime(nil) == "")
    }

    @Test func exclusionsRefreshAfterRuleChanges() {
        let library = DiscoveryLibrary()
        let item = post("A café in town")
        library.prefs.excluded = ["FROM:ArTiSt.TeSt", "studio"]
        #expect(library.excluded(item))
        library.prefs.excluded[0] = "from:another.test"
        #expect(!library.excluded(item))
        library.prefs.excluded.append("CAFÉ")
        #expect(library.excluded(item))
        library.prefs = Preferences()
        #expect(!library.excluded(item))
    }

    @Test func historyIsPrivateBoundedAndResumable() throws {
        let temp = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: temp) }
        let log = ReadingLog()
        let first = temp.appending(path: "one")
        log.activate("one", directory: first)
        let p = post("watch")
        log.link(try #require(URL(string: "https://example.com/login?code=abc")))
        log.link(try #require(URL(string: "https://example.com/#access_token=abc")))
        #expect(log.records.isEmpty)
        log.post(p); log.post(p)
        log.progress(p, seconds: 22.7, duration: 60)
        #expect(log.records.count == 2)
        #expect(log.records["video" + p.uri]?.seconds == 22)
        log.paused = true
        log.post(post("private", key: "other"))
        log.activate("two", directory: temp.appending(path: "two"))
        #expect(log.records.isEmpty)
        #expect(!log.paused)
        log.activate("one", directory: first)
        #expect(log.paused)
        #expect(log.records.count == 2)
        log.paused = false
        log.progress(p, seconds: 59, duration: 60)
        #expect(log.records["video" + p.uri]?.seconds == nil)
        for n in 1...2050 { log.record(Visit(kind: .post, target: String(n), title: "Test")) }
        #expect(log.records.count <= 2000)
        log.clear()
        log.activate("one", directory: first)
        #expect(log.records.isEmpty)
    }

    @Test func videoCheckpointsPreserveLegacyHistoryAndDoNotRewriteIt() throws {
        let temp = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: temp) }
        let archive = temp.appending(path: "history.json")
        let recent = temp.appending(path: "history-recent.json")
        let entry = Visit.entry(post("legacy"))
        try PrivateFiles.write([entry.id: entry], at: archive)
        let log = ReadingLog()
        log.activate("a", directory: temp)
        #expect(log.records[entry.id]?.detail == "legacy")
        let clip = post("clip", key: "movie")
        for n in 0..<1998 { log.record(Visit(kind: .post, target: String(n), title: "Post")) }
        log.progress(clip, seconds: 5, duration: 90)
        log.activate("a", directory: temp)
        let original = try Data(contentsOf: archive)
        for time in [10, 15, 20] {
            log.progress(clip, seconds: Double(time), duration: 90)
            log.flush()
        }
        log.activate("a", directory: temp)
        #expect(log.records.count == 2000)
        #expect(log.records["video" + clip.uri]?.seconds == 20)
        #expect(try Data(contentsOf: archive) == original)
        let checkpoint = try Data(contentsOf: recent)
        #expect(checkpoint.count < original.count / 100)
        log.post(post("new", key: "extra"))
        log.activate("a", directory: temp)
        #expect(log.records.count == 1901)
        #expect(!FileManager.default.fileExists(atPath: recent.path))
        log.clear()
        log.activate("a", directory: temp)
        try checkpoint.write(to: recent)
        log.activate("a", directory: temp)
        #expect(log.records.isEmpty)
    }

    @Test func historyEvictsExactlyOneBatchByDateIncludingTies() {
        let log = ReadingLog()
        let temp = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: temp) }
        log.activate("test", directory: temp)
        func visit(_ id: Int, _ time: Int) {
            log.record(Visit(kind: .post, target: String(id), title: "Test",
                             date: Date(timeIntervalSince1970: Double(time))))
        }
        for n in (0..<2000).reversed() { visit(n, n / 10) }
        visit(0, 300)
        visit(2000, 400)
        #expect(log.records.count == 1901)
        #expect(log.records["post0"] != nil)
        #expect(log.records["post2000"] != nil)
        #expect(log.records.values.allSatisfy { $0.date.timeIntervalSince1970 >= 10 })
        #expect(log.records.values.filter { $0.date.timeIntervalSince1970 == 10 }.count == 9)
    }

    @Test func naturalLanguageAndWeightedRotation() {
        let terms = Interest.suggestions("I want to see posts about GTA recompilation projects")
        #expect(terms == ["gta recompilation", "gta recomp"])
        let library = DiscoveryLibrary()
        library.prefs.interests = [Interest(name: "A", queries: ["one"], frequency: 2),
                                   Interest(name: "B", queries: ["two"]),
                                   Interest(name: "C", queries: ["off"], frequency: 0)]
        #expect(library.nextRotation() == ["one", "two", "one"])
        #expect(library.nextRotation() == ["two", "one", "one"])
        library.prefs.mixIn = false
        #expect(library.rotations.isEmpty)
        library.prefs.excluded = ["Crypto"]
        #expect(library.excluded(post("crypto advertising")))
        #expect(!library.excluded(post("GTA recomp")))
        let example = post("I want    to see recompilations")
        for term in Interest.hideOptions(example) {
            library.prefs.excluded = [term]
            #expect(library.excluded(example))
        }
    }

    @Test func catchUpDeduplicatesSharedSources() {
        let a = Interest(name: "project", queries: ["recomp"], project: true,
                         repository: "https://github.com/user/repo", contributors: ["author.test"], threads: ["root"])
        let list = UpdateSource.sources([a, a], watched: ["root", "second"])
        #expect(list.count == 5)
        #expect(list.contains(.discussion("second")))
        #expect(list.contains(.person("author.test")))
    }

    @Test func smartBoardsRetainUniqueMatchesAndRespectFilters() {
        var board = SmartBoard(name: "Tutorials", terms: " blender, #gameDev ")
        let a = post("Blender tutorial")
        let added = board.collect([a, a, post("unrelated", key: "b")])
        let duplicate = board.collect([a])
        #expect(added)
        #expect(!duplicate)
        #expect(board.items.count == 1)
        board.filter = .projects
        #expect(!board.matches(a))
        var linked = a
        linked.embed = EmbedView(external: EmbedExternalView(uri: "https://github.com/org/editor"))
        #expect(board.matches(linked))
        #expect(ThreadContribution.collect(root: a.uri, posts: [linked]).first?.categories.contains(.project) == true)
    }

    @Test func noteEditingAndReplyRemindersAreIndependent() {
        let n = Notebook()
        let p = post("Discuss")
        n.note(Note(id: p.uri, label: "A", text: "first"))
        n.note(Note(id: p.uri, label: "A", text: "revision"))
        #expect(n.data.notes.map(\.text) == ["revision"])
        n.note(Note(id: p.uri, label: "A", text: ""))
        #expect(n.data.notes.isEmpty)
        let reminder = PostReminder(item: .entry(p), root: p.uri)
        n.data.reminders = [reminder]
        n.receivedReply(root: p.uri, date: .distantPast, viewer: nil)
        n.receivedReply(root: p.uri, date: .distantFuture, viewer: "other")
        #expect(n.data.reminders[0].due == nil)
        n.receivedReply(root: p.uri, date: .distantFuture, viewer: nil)
        #expect(n.data.reminders[0].due == .distantFuture)
    }

    @Test func presetRestoresWeightsAndLeavesTrackedProjectsIntact() throws {
        let name = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let settings = AppSettings(defaults: defaults)
        let library = DiscoveryLibrary()
        settings.soloFeed(BuiltinFeeds.following)
        settings.setShare(3, for: BuiltinFeeds.art)
        settings.matchHomeFeeds()
        let original = settings.activeFeeds
        let preset = FeedPreset(name: "Art", settings: settings, preferences: library.prefs)
        settings.soloFeed(BuiltinFeeds.forYou)
        library.save(Interest(name: "Project", queries: ["project"], project: true))
        let saved = try JSONDecoder().decode(FeedPreset.self, from: JSONEncoder().encode(preset))
        saved.apply(to: settings, library: library)
        #expect(settings.activeFeeds == original)
        #expect(!settings.onePostHasOwnFeeds)
        #expect(library.prefs.interests.first?.project == true)
        #expect(library.prefs.interests.first?.frequency == 0)
    }

    @Test func archiveCanBeReadAndDeletedWithoutNetwork() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = Download(title: "Offline", count: 1)
        let page = ReadingPage(id: "1", text: "Readable", author: "@test")
        let archive = ArchiveFiles.shared
        try await archive.save(file, pages: [page], folder: folder)
        let list = try await archive.list(folder)
        #expect(list == [file])
        let pages = try await archive.read(folder.appending(path: file.id.uuidString))
        #expect(pages.first?.text == page.text)
        try await archive.delete(file, from: folder)
        let remaining = try await archive.list(folder)
        #expect(remaining.isEmpty)
    }
}
