import Foundation
import Observation
import SwiftUI

enum ForumOrder: String, CaseIterable {
    case mix = "Mixed", votes = "Top", active = "Recent activity", replies = "Most replies", archive = "Revisit"
    var icon: String {
        switch self {
        case .mix: "shuffle"
        case .votes: "trophy"
        case .active: "clock"
        case .replies: "bubble.left.and.bubble.right"
        case .archive: "clock.arrow.circlepath"
        }
    }
}

enum ForumCommunity {
    /// Keep community names compatible with the hashtag parser used by Compose.
    static func name(_ input: String) -> String? {
        var name = input.trimmingCharacters(in: .whitespacesAndNewlines)
        if name.hasPrefix("#") { name.removeFirst() }
        guard (1...64).contains(name.count), name.utf8.count <= 128,
              name.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "_" }) else { return nil }
        return name.lowercased()
    }

    static func tags(_ post: PostView) -> [String] {
        var seen = Set<String>()
        return (post.record?.facets ?? []).flatMap(\.features).compactMap { feature in
            guard feature.type?.hasSuffix("#tag") == true, let tag = feature.tag.flatMap(name), seen.insert(tag).inserted else { return nil }
            return tag
        }
    }
}

/// Scores have no time decay. New activity gets independent slots, and an old
/// conversation need not get a new reply to qualify for the revisit slot.
struct ForumCandidate: Equatable {
    let id: String
    let created: Date
    let activity: Date
    let likes: Int
    let replies: Int
    let watched: Bool
    let joined: Bool
    let vote: Int
    var downvotes = 0
    var score: Int { likes - downvotes }

    static func ordered(_ input: [Self], by order: ForumOrder, now: Date = .now) -> [String] {
        func active(_ a: Self, _ b: Self) -> Bool {
            a.activity != b.activity ? a.activity > b.activity : a.id < b.id
        }
        func top(_ a: Self, _ b: Self) -> Bool {
            if a.score != b.score { return a.score > b.score }
            if a.replies != b.replies { return a.replies > b.replies }
            return active(a, b)
        }
        func popular(_ a: Self, _ b: Self) -> Bool {
            a.replies != b.replies ? a.replies > b.replies : active(a, b)
        }
        func older(_ a: Self, _ b: Self) -> Bool {
            if a.created != b.created { return a.created < b.created }
            return top(a, b)
        }

        let keep = input.filter { $0.vote >= 0 }
        let lowered = input.filter { $0.vote < 0 }.sorted(by: active)
        let ranked: [Self]
        switch order {
        case .votes: ranked = keep.sorted(by: top)
        case .active: ranked = keep.sorted(by: active)
        case .replies: ranked = keep.sorted(by: popular)
        case .archive: ranked = keep.sorted(by: older)
        case .mix:
            let recent = keep.sorted(by: active)
            let best = keep.sorted(by: top)
            let rediscover = best.filter { $0.created != .distantPast && now.timeIntervalSince($0.created) >= 7 * 86400 }
            var lanes = [
                recent.filter(\.watched),
                best.filter { !$0.watched },
                recent.filter(\.joined),
                recent,
                rediscover,
                best
            ].map { $0[...] }
            var seen = Set<String>()
            var rows: [Self] = []
            while rows.count < keep.count {
                let start = rows.count
                for i in lanes.indices {
                    while let next = lanes[i].popFirst() {
                        if seen.insert(next.id).inserted { rows.append(next); break }
                    }
                }
                if start == rows.count { break }
            }
            ranked = rows
        }
        var unique = Set<String>()
        return (ranked + lowered).compactMap { unique.insert($0.id).inserted ? $0.id : nil }
    }
}

extension SavedThread {
    /// Discovery roots are immutable between fetches. A later page can revive
    /// one of them without replacing the rest of the list.
    static func discovered(_ post: PostView, activity: Date?) -> SavedThread {
        let date = parseISODate(post.record?.createdAt ?? post.indexedAt ?? "") ?? .distantPast
        return SavedThread(root: post, replyCount: post.replyCount ?? 0,
                           lastActivity: max(date, activity ?? .distantPast), latestReply: nil, created: date)
    }

    func updatingActivity(_ date: Date?) -> SavedThread {
        guard let date, date > lastActivity else { return self }
        return SavedThread(root: root, replyCount: replyCount, lastActivity: date,
                           latestReply: latestReply, created: created)
    }
}

struct ForumScope: Equatable {
    var tag: String?
    var search: String = ""
    var joined: [String] = []
    var favoritesOnly = false
    var communityTags: [String] = []
}

/// A discovery page only needs the original posts. Fetch the actual conversation
/// when it is opened or watched, avoiding a full thread request for every result.
@MainActor @Observable final class ForumDiscovery {
    private enum Source: Hashable, Sendable {
        case timeline, recommended, top(String, String?), latest(String, String?), archive(String, String?), saved
    }
    private struct Batch: Sendable {
        let source: Source
        let posts: [PostView]
        let next: String?
        var failed = false
    }

    private(set) var threads: [SavedThread] = []
    private(set) var activity: [String: Date] = [:]
    private(set) var scope: ForumScope?
    private(set) var busy = false
    private(set) var failed = false
    private(set) var hasMore = false
    private(set) var policy = ForumVisibility([])
    private var cursors: [Source: String] = [:]
    private var finished = Set<Source>()
    private var token = UUID()
    private var updated: Date?
    private var rotation = 0
    private var cutoff = ""
    private var mode: NsfwPreference?
    private var saved: [String] = []

    func invalidate() {
        token = UUID()
        busy = false
    }

    private func sources(_ scope: ForumScope) -> [Source] {
        if scope.favoritesOnly { return [.saved] }
        if !scope.communityTags.isEmpty {
            return scope.communityTags.map { Source.latest("#" + $0, $0) }
                + scope.communityTags.map { Source.top("#" + $0, $0) }
                + scope.communityTags.map { Source.archive("#" + $0, $0) }
        }
        if !scope.search.isEmpty || scope.tag != nil {
            let q = scope.search.isEmpty ? "#" + (scope.tag ?? "") : scope.search
            return [.top(q, scope.tag), .latest(q, scope.tag), .archive(q, scope.tag)]
        }
        var result: [Source] = [.recommended, .timeline]
        if !saved.isEmpty { result.append(.saved) }
        for tag in scope.joined {
            result.append(.top("#" + tag, tag))
            result.append(.latest("#" + tag, tag))
            result.append(.archive("#" + tag, tag))
        }
        return result
    }

    func load(_ target: ForumScope, session: SessionStore, watch: ForumWatch,
              settings: AppSettings, more: Bool = false, refresh: Bool = false) async {
        guard session.forum === watch, !Task.isCancelled else { return }
        let same = scope == target && mode == settings.nsfw
        if more && (!same || busy || !hasMore) { return }
        if !more && !refresh && same && !failed && (!target.favoritesOnly || saved == watch.interests.favorites),
           let updated, Date().timeIntervalSince(updated) < 300 { return }
        let request = UUID()
        token = request
        let preference = settings.nsfw
        busy = true
        failed = false
        defer { if token == request { busy = false } }
        func valid() -> Bool {
            token == request && !Task.isCancelled && session.forum === watch && preference == settings.nsfw
        }
        if !same {
            rotation = 0
            scope = target
            mode = preference
            updated = nil
            threads = []
            activity = [:]
            hasMore = false
        }
        do {
            let prefs = try await session.forumRead(for: watch) { try await BskyAPI.preferences($0) }
            guard valid() else { return }
            let visibility = ForumVisibility(prefs)
            policy = visibility
            if !more {
                saved = watch.interests.favorites
                cursors = [:]
                finished = []
                cutoff = Date.now.addingTimeInterval(-30 * 86400).ISO8601Format()
            }
            let available = sources(target).filter { !finished.contains($0) }
            // Keep each page to five sources and rotate joined tags across refreshes.
            let tags = available.filter {
                switch $0 { case .top, .latest, .archive: true; default: false }
            }
            var selected = available.filter {
                switch $0 { case .top, .latest, .archive: false; default: true }
            }
            let tagCount = min(tags.count, 5 - selected.count)
            for n in 0..<tagCount {
                selected.append(tags[(rotation + n) % tags.count])
            }
            let until = cutoff
            var batches: [Batch] = []
            let hiddenReposts = Set(settings.hideRepostsFromDids)
            await withTaskGroup(of: Batch.self) { group in
                for source in selected {
                    let cursor = cursors[source]
                    group.addTask { [session, watch, saved] in
                        do {
                            return try await session.forumRead(for: watch) { t in
                                switch source {
                                case .timeline, .recommended:
                                    let result: BskyAPI.FeedPage
                                    if source == .recommended, let uri = BuiltinFeeds.forYou.uri {
                                        result = try await BskyAPI.feed(t, uri: uri, limit: 30, cursor: cursor)
                                    } else {
                                        result = try await BskyAPI.timeline(t, limit: 30, cursor: cursor)
                                    }
                                    let posts = result.feed.compactMap { item -> PostView? in
                                        if let by = item.reason?.by, item.reason?.isRepost == true,
                                           hiddenReposts.contains(by.did) || by.viewer?.muted == true || by.viewer?.blocking != nil { return nil }
                                        return item.post
                                    }
                                    return Batch(source: source, posts: posts, next: result.cursor)
                                case let .top(q, tag), let .latest(q, tag), let .archive(q, tag):
                                    let sort = source == .latest(q, tag) ? "latest" : "top"
                                    let result = try await BskyAPI.searchPosts(t, q: q, tag: tag, sort: sort,
                                        until: source == .archive(q, tag) ? until : nil, cursor: cursor)
                                    return Batch(source: source, posts: result.posts, next: result.cursor)
                                case .saved:
                                    let offset = cursor.flatMap(Int.init) ?? 0
                                    let ids = Array(saved.dropFirst(offset).prefix(25))
                                    let posts = try await BskyAPI.posts(t, uris: ids)
                                    let end = offset + ids.count
                                    return Batch(source: source, posts: posts.filter { ids.contains($0.uri) },
                                                 next: end < saved.count ? String(end) : nil)
                                }
                            }
                        } catch { return Batch(source: source, posts: [], next: nil, failed: true) }
                    }
                }
                for await batch in group { batches.append(batch) }
            }
            guard valid() else { return }
            failed = batches.contains(where: \.failed)
            guard batches.contains(where: { !$0.failed }) else { failed = true; updated = nil; return }
            var dates = more ? activity : [:]
            var roots = Set<String>()
            // A previous page may already own a root revived by this page.
            // Its new activity date still participates in the ordering.
            var originals = more ? Set(threads.lazy.map(\.id)) : Set<String>()
            for batch in batches {
                for post in batch.posts {
                    guard post.record?.reply != nil else { originals.insert(post.uri); continue }
                    guard visibility.allows(post, settings: settings) else { continue }
                    let root = post.forumRoot
                    guard let at = ATUri(root), at.collection == "app.bsky.feed.post", at.uri == root,
                          !at.did.isEmpty, !at.rkey.isEmpty,
                          let date = parseISODate(post.record?.createdAt ?? post.indexedAt ?? "") else { continue }
                    dates[root] = max(date, dates[root] ?? .distantPast)
                    roots.insert(root)
                }
            }
            let missing = Array(roots.subtracting(originals).sorted {
                (dates[$0] ?? .distantPast) > (dates[$1] ?? .distantPast)
            }.prefix(25))
            var revived: [PostView] = []
            if !missing.isEmpty, !target.favoritesOnly {
                let fetched = try? await session.forumRead(for: watch) { try await BskyAPI.posts($0, uris: missing) }
                guard valid() else { return }
                revived = (fetched ?? []).filter { post in
                    guard missing.contains(post.uri) else { return false }
                    if !target.communityTags.isEmpty {
                        return !Set(post.record?.tags ?? []).isDisjoint(with: target.communityTags)
                    }
                    if let tag = target.tag { return ForumCommunity.tags(post).contains(tag) }
                    return true
                }
            }
            var next = more ? threads.map { $0.updatingActivity(dates[$0.id]) } : []
            let previousCount = next.count
            var seen = Set(next.lazy.map(\.id))
            for source in selected {
                guard let batch = batches.first(where: { $0.source == source }), !batch.failed else { continue }
                if let cursor = batch.next, !cursor.isEmpty, cursor != cursors[source] { cursors[source] = cursor }
                else { finished.insert(source) }
                for post in batch.posts {
                    guard post.record != nil, post.record?.reply == nil, !post.uri.isEmpty,
                          visibility.allows(post, settings: settings), seen.insert(post.uri).inserted else { continue }
                    next.append(.discovered(post, activity: dates[post.uri]))
                }
            }
            for post in revived where post.record != nil && post.record?.reply == nil && visibility.allows(post, settings: settings) {
                if seen.insert(post.uri).inserted { next.append(.discovered(post, activity: dates[post.uri])) }
            }
            InteractionStore.shared.reconcile(with: next.dropFirst(previousCount).lazy.map(\.root))
            activity = dates.filter { seen.contains($0.key) }
            threads = next
            rotation += tagCount
            hasMore = sources(target).contains { !finished.contains($0) }
            updated = .now
        } catch {
            if valid() { failed = true; updated = nil }
        }
    }
}


struct ForumCommunities: View {
    let watch: ForumWatch
    let suggestions: [String]
    let select: (String) -> Void
    let perform: (CommunityAction) -> Void
    @State private var input = ""
    @State private var network = ForumNetwork.groups
    @Environment(\.dismiss) private var dismiss

    private var joined: [String] { watch.interests.joined }
    private var choices: [String] {
        var seen = Set(joined)
        let tags = suggestions + ["art", "animation", "gamedev", "indiedev", "illustration", "photography", "music", "writing", "opensource"]
        return Array(tags.filter { seen.insert($0).inserted }.prefix(16))
    }

    var body: some View {
        NavigationStack {
            List {
                Picker("Community type", selection: $network) {
                    ForEach(ForumNetwork.allCases, id: \.self) { kind in Text(kind.rawValue).tag(kind) }
                }.pickerStyle(.segmented).listRowInsets(EdgeInsets()).listRowBackground(Color.clear)
                if network != .tags {
                    ForumDirectoryList(perform: perform, network: network, watch: watch).id(network)
                } else {
                    Section {
                        TextField("Find or start a hashtag", text: $input)
                            .autocorrectionDisabled().textInputAutocapitalization(.never)
                            .submitLabel(.search)
                            .onSubmit { if let tag = ForumCommunity.name(input) { open(tag) } }
                        if let tag = ForumCommunity.name(input) { row(tag) }
                        else if !input.isEmpty { Text("Use letters, numbers or underscores.").foregroundStyle(.secondary) }
                    } footer: {
                        Text("Follow public Bluesky hashtags on this device. Open a tag to browse discussions or write the first post.")
                    }
                    if !joined.isEmpty {
                        Section("Following") { ForEach(joined, id: \.self) { row($0) } }
                    }
                    Section("Explore") { ForEach(choices, id: \.self) { row($0) } }
                }
            }
            .navigationTitle("Communities").navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
    }

    private func open(_ tag: String) { select(tag); dismiss() }

    private func row(_ tag: String) -> some View {
        let member = joined.contains(tag)
        return HStack {
            Button { open(tag) } label: {
                Text(verbatim: "#" + tag).font(.body.weight(.medium)).lineLimit(1)
                    .frame(maxWidth: .infinity, minHeight: 40, alignment: .leading)
                    .contentShape(Rectangle())
            }.buttonStyle(.plain)
            Button(member ? "Following" : "Follow") { watch.toggleCommunity(tag) }
                .buttonStyle(.bordered).buttonBorderShape(.capsule)
                .tint(member ? Color.secondary : .accentColor)
                .accessibilityLabel((member ? "Unfollow #" : "Follow #") + tag)
        }
    }
}

struct ForumVotes: View {
    let post: PostView
    let watch: ForumWatch
    let ballot: ForumBallot
    let beforeVote: () -> Void
    let upvoteRequest: Int
    @Environment(SessionStore.self) private var session
    @AppStorage("forumExplainedPublicLike") private var explainedUp = false
    @AppStorage("forumExplainedCovesDownvote") private var explainedDown = false
    @State private var confirmUp = false
    @State private var confirmDown = false
    @State private var failed = false
    private var liked: Bool { InteractionStore.shared.likeUri(for: post) != nil }
    private var down: Bool { ballot.mine.contains(post.uri) }
    private var legacy: Bool { !down && !liked && watch.interests.votes[post.uri] == -1 }

    private var canVote: Bool {
        ballot.ready && !ballot.accountError && !ballot.pending.contains(post.uri) && !watch.storageError
    }

    private func upvote() {
        guard canVote, !liked else { return }
        if !explainedUp || down { confirmUp = true }
        else { vote(.up) }
    }

    var body: some View {
        let likes = InteractionStore.shared.likeCount(for: post)
        let downs = ballot.count(post.uri)
        HStack(spacing: 0) {
            Button {
                if liked { vote(down ? .down : .clear) }
                else { upvote() }
            } label: {
                icon("arrow.up", count: likes, selected: liked, tint: .orange)
            }
            .accessibilityLabel(liked ? "Remove upvote and Bluesky like" : "Upvote and like on Bluesky")
            .accessibilityValue("\(likes) upvotes")
            .accessibilityAddTraits(liked ? .isSelected : [])
            Button {
                if legacy {
                    beforeVote()
                    watch.setVote(0, for: post.uri)
                } else if down {
                    vote(liked ? .up : .clear)
                } else if liked || !explainedDown {
                    confirmDown = true
                } else {
                    vote(.down)
                }
            } label: {
                icon("arrow.down", count: downs, selected: down || legacy, tint: .blue)
                    .overlay(alignment: .topTrailing) {
                        if legacy { Image(systemName: "lock.fill").font(.caption2).foregroundStyle(.secondary) }
                    }
            }
            .accessibilityLabel(legacy ? "Undo old private downvote" : down ? "Remove public downvote" : "Downvote publicly")
            .accessibilityValue("\(downs) downvotes")
            .accessibilityAddTraits(down || legacy ? .isSelected : [])
        }
        .disabled(!canVote)
        .onChange(of: upvoteRequest) { upvote() }
        .alert("Upvote on Bluesky?", isPresented: $confirmUp) {
            Button("Like and upvote") { explainedUp = true; vote(.up) }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(down ? "This removes your downvote and adds a public Bluesky like." : "Forum upvotes are public Bluesky likes.")
        }
        .alert("Publish this downvote?", isPresented: $confirmDown) {
            Button(liked ? "Unlike and downvote" : "Downvote publicly") { explainedDown = true; vote(.down) }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Your account publishes a public Coves downvote. Anyone can see it. AppleSky counts it toward this thread’s score." + (liked ? " This also removes your Bluesky like." : ""))
        }
        .alert("Couldn’t confirm your vote", isPresented: $failed) {
            Button("OK") {}
        } message: { Text("Pull to refresh before voting again.") }
    }

    private func icon(_ symbol: String, count: Int, selected: Bool, tint: Color) -> some View {
        HStack(spacing: 4) {
            Image(systemName: symbol)
            ForumCount(count: count)
        }
        .foregroundStyle(selected ? tint : Color.secondary)
        .padding(.horizontal, 6).frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
    }

    private func vote(_ choice: ForumDownvote.Choice) {
        beforeVote()
        Task {
            do { try await ballot.vote(choice, post: post, watch: watch, session: session) }
            catch { failed = true }
        }
    }
}
