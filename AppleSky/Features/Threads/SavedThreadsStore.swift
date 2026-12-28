import Foundation
import Observation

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

/// Keep the author and preview tied to the same visible reply, even for nested
/// conversations or when two replies share a timestamp. This is never persisted.
final class SavedThread: Identifiable, Equatable, Sendable {
    // Filtering and sorting pass references to immutable snapshots instead of
    // copying two hydrated posts into each temporary array and dictionary.
    static func == (lhs: SavedThread, rhs: SavedThread) -> Bool {
        lhs === rhs || (lhs.created == rhs.created && lhs.replyCount == rhs.replyCount && lhs.lastActivity == rhs.lastActivity
            && lhs.root == rhs.root && lhs.latestReply == rhs.latestReply)
    }

    let root: PostView
    let tags: [String]
    let created: Date
    let replyCount: Int
    let lastActivity: Date
    let latestReply: PostView?

    var id: String { root.uri }

    convenience init(root: PostView, summary: ForumSummary<ThreadView>) {
        self.init(root: root, replyCount: summary.replyCount,
                  lastActivity: summary.activity.date ?? parseISODate(root.record?.createdAt ?? root.indexedAt ?? "") ?? .distantPast,
                  latestReply: summary.latest?.post)
    }

    init(root: PostView, replyCount: Int, lastActivity: Date, latestReply: PostView?, created: Date? = nil) {
        self.root = root
        self.tags = ForumCommunity.tags(root)
        self.created = created ?? parseISODate(root.record?.createdAt ?? root.indexedAt ?? "") ?? .distantPast
        self.replyCount = replyCount
        self.lastActivity = lastActivity
        self.latestReply = latestReply
    }

    func matches(_ needle: String) -> Bool {
        guard !needle.isEmpty else { return true }
        func matchesPost(_ post: PostView) -> Bool {
            post.text.localizedCaseInsensitiveContains(needle) ||
                post.author.name.localizedCaseInsensitiveContains(needle) ||
                ("@" + post.author.handle).localizedCaseInsensitiveContains(needle)
        }
        return matchesPost(root) || latestReply.map(matchesPost) == true
    }
}

// MARK: Forum model
enum ForumLegacy {
    /// Match exactly the former saved-threads window, not every item on every board.
    static func candidates(_ boards: [[String]]) -> [String] {
        var seen = Set<String>(), result: [String] = []
        for board in boards {
            for uri in board where !uri.isEmpty && seen.insert(uri).inserted {
                result.append(uri)
                if result.count == 40 { return result }
            }
        }
        return result
    }
}

// Latest visible reply time plus all reply URIs tied at that time. Never store post bodies.
struct ForumActivity: Codable, Equatable {
    private(set) var date: Date?
    private(set) var ids: Set<String> = []
    init() {}
    init(reply: String, at time: Date) {
        guard !reply.isEmpty, time.timeIntervalSinceReferenceDate.isFinite else { return }
        date = time; ids = [reply]
    }
    mutating func merge(_ other: Self) {
        guard let incoming = other.date else { return }
        if let date {
            if incoming < date { return }
            if incoming == date { ids.formUnion(other.ids); return }
        }
        self = other
    }
}

// Local sidecar. One live store per signed-in account. Scope to the stable account DID, not a mutable handle.
// The one-time import only reads boards. The watch state never edits board membership.
@MainActor @Observable final class ForumWatch {
    struct Ticket: Equatable {
        let root: String
        fileprivate let session: UUID
        fileprivate let epoch: UUID?
    }
    struct Snapshot: Equatable {
        let ticket: Ticket
        let activity: ForumActivity
    }
    // Only the membership and read markers go to disk. Keep small previews for
    // watched roots in this session and allow large reply trees to be evicted.
    struct Preview {
        let thread: SavedThread?
        let snapshot: Snapshot
        let fetched: Date
        let mode: String
    }
    final class Conversation {
        let tree: ThreadView
        let hidden: Set<String>
        init(_ tree: ThreadView, hidden: Set<String>) {
            self.tree = tree
            self.hidden = hidden
        }
    }
    @ObservationIgnored private var previews: [String: Preview] = [:]
    @ObservationIgnored private let conversations = NSCache<NSString, Conversation>()
    @ObservationIgnored private(set) var preferences: [JSONValue]?

    // The app and share extension share this store. Keep the wire value here
    // so a new login cannot inherit the last account's comment order.
    @ObservationIgnored private var order: (String, ContinuousClock.Instant)?
    @ObservationIgnored private(set) var orderRevision = 0
    func recentOrder(now: ContinuousClock.Instant = .now) -> String? {
        guard active, let order, now < order.1 else { return nil }
        return order.0
    }
    func rememberOrder(_ value: String?, now: ContinuousClock.Instant = .now) {
        guard active else { return }
        orderRevision &+= 1
        order = value.map { ($0, now + .seconds(120)) }
    }

    // Public discovery and watched refresh run concurrently. Share only the
    // in-flight request, never a stale moderation policy across refreshes.
    @ObservationIgnored private var preferenceRead: (UUID, Task<[JSONValue], Error>)?
    func readPreferences(_ fetch: @escaping @MainActor () async throws -> [JSONValue]) async throws -> [JSONValue] {
        try Task.checkCancellation()
        guard active else { throw CancellationError() }
        let (id, task) = preferenceRead ?? (UUID(), Task { try await fetch() })
        preferenceRead = (id, task)
        defer { if preferenceRead?.0 == id { preferenceRead = nil } }
        let values = try await task.value
        guard active, !Task.isCancelled else { throw CancellationError() }
        if preferenceRead?.0 == id { updatePreferences(values) }
        return values
    }

    // A tap can draw the already moderated root while replies are in flight.
    // Never treat this seed as a read receipt or as a fetched conversation.
    @ObservationIgnored private var selection: (post: PostView, mode: String, until: ContinuousClock.Instant)?
    func select(_ post: PostView, mode: String, now: ContinuousClock.Instant = .now) {
        guard active, post.record?.reply == nil, preferences != nil else { return }
        selection = (post, mode, now + .seconds(30))
    }
    func selected(_ uri: String, mode: String, now: ContinuousClock.Instant = .now) -> PostView? {
        guard active, let selection, selection.post.uri == uri, selection.mode == mode,
              now < selection.until else { return nil }
        return selection.post
    }

    func updatePreferences(_ values: [JSONValue]) {
        guard active, preferences != values else { return }
        preferences = values
        selection = nil
        previews.removeAll()
        conversations.removeAllObjects()
    }

    func cached(_ ticket: Ticket, mode: String, now: Date = .now) -> Preview? {
        guard let entry = previews[ticket.root], entry.mode == mode,
              entry.snapshot == snapshot(ticket),
              (0..<300).contains(now.timeIntervalSince(entry.fetched)) else { return nil }
        return entry
    }

    func conversation(_ ticket: Ticket, mode: String) -> Conversation? {
        guard cached(ticket, mode: mode)?.thread != nil else { return nil }
        return conversations.object(forKey: ticket.root as NSString)
    }

    func remember(_ thread: SavedThread?, for ticket: Ticket, mode: String,
                  tree: ThreadView, hidden: Set<String>, now: Date = .now) {
        guard let snapshot = snapshot(ticket), preferences != nil else { return }
        previews[ticket.root] = Preview(thread: thread, snapshot: snapshot, fetched: now, mode: mode)
        if let thread, thread.replyCount < 500 {
            conversations.setObject(Conversation(tree, hidden: hidden), forKey: ticket.root as NSString,
                                    cost: thread.replyCount + 1)
        } else {
            conversations.removeObject(forKey: ticket.root as NSString)
        }
    }

    private func discard(_ root: String) {
        if selection?.post.uri == root { selection = nil }
        previews.removeValue(forKey: root)
        conversations.removeObject(forKey: root as NSString)
    }

    private struct Entry: Codable {
        var latest: ForumActivity
        var unread: Bool
        var pinned = false
        var needsBaseline: Bool? = nil
        var preference: WatchPreference?
        var weeklyStart: Date?
        var waitingForDigest: Bool?

    }
    // Per-account preferences contain only tag names and post URIs. Posts are
    // hydrated again under the current viewer's moderation rules.
    struct Interests: Codable, Equatable {
        var joined: [String] = []
        var votes: [String: Int] = [:]
        var favorites: [String] = []
    }
    private(set) var interests = Interests()

    func toggleCommunity(_ tag: String) {
        guard active, !storageError, !tag.isEmpty else { return }
        var next = interests
        if next.joined.contains(tag) { next.joined.removeAll { $0 == tag } }
        else { next.joined.insert(tag, at: 0) }
        commit(entries, interests: next)
    }

    func setVote(_ value: Int, for root: String) {
        guard active, !storageError, !root.isEmpty, (-1...1).contains(value) else { return }
        var next = interests
        next.votes[root] = value == 0 ? nil : value
        next.favorites.removeAll { $0 == root }
        if value == 1 { next.favorites.insert(root, at: 0) }
        commit(entries, interests: next)
    }

    private struct SnapshotFile: Codable {
        let entries: [String: Entry]
        let imported: Bool
        let excluded: Set<String>
        var interests: Interests?
    }
    private var imported = false
    private var excluded = Set<String>()
    var needsSavedImport: Bool { active && !storageError && !imported }
    private let defaults: UserDefaults
    private let key: String
    private let session = UUID()
    private var active = true
    private var epochs: [String: UUID] = [:]
    private var entries: [String: Entry]
    private(set) var storageError = false
    private(set) var revision = 0
    enum WatchPreference: String, Codable, CaseIterable {
        case all = "Every reply", important = "Important updates", solutions = "Solutions only"
        case author = "Original author", weekly = "Weekly digest"
    }

    func preference(for root: String) -> WatchPreference { entries[root]?.preference ?? .all }
    func setPreference(_ value: WatchPreference, for root: String, now: Date = .now) {
        guard active, !storageError, var entry = entries[root] else { return }
        var next = entries
        entry.preference = value
        entry.weeklyStart = value == .weekly ? now : nil
        entry.waitingForDigest = nil
        next[root] = entry
        commit(next)
        revision &+= 1
        discard(root)
    }

    func qualifyingReply(_ replies: [ThreadView], root: PostView, viewer: String?, includes: (WatchPreference, PostView) -> Bool) -> Bool? {
        let mode = preference(for: root.uri)
        guard mode != .all && mode != .weekly, let previous = entries[root.uri]?.latest else { return nil }
        for reply in replies {
            guard let post = reply.post, let date = parseISODate(post.record?.createdAt ?? post.indexedAt ?? "") else { continue }
            if let last = previous.date, date < last { continue }
            if !previous.ids.contains(post.uri), post.author.did != viewer, includes(mode, post) { return true }
        }
        return false
    }

    func isPinned(_ root: String) -> Bool { entries[root]?.pinned == true }
    func setPinned(_ value: Bool, for root: String) {
        guard active, contains(root) else { return }
        var next = entries
        next[root]?.pinned = value
        commit(next)
    }

    init(account: String, defaults: UserDefaults = .standard) {
        let storageKey = "AppleSky.forum.v1." + account
        self.key = storageKey; self.defaults = defaults
        conversations.countLimit = 12
        conversations.totalCostLimit = 600
        if let data = defaults.data(forKey: storageKey) {
            if let file = try? JSONDecoder().decode(SnapshotFile.self, from: data) {
                self.interests = file.interests ?? Interests()
                self.entries = file.entries
                self.imported = file.imported
                self.excluded = file.excluded
            } else if let decoded = try? JSONDecoder().decode([String: Entry].self, from: data) {
                self.entries = decoded
            } else {
                self.entries = [:]
                self.storageError = true
            }
        } else { self.entries = [:] }
    }
    func invalidate() {
        active = false
        interests = Interests()
        entries.removeAll()
        epochs.removeAll()
        preferenceRead?.1.cancel()
        preferenceRead = nil
        order = nil
        selection = nil
        preferences = nil
        previews.removeAll()
        conversations.removeAllObjects()
    }
    var roots: Set<String> { Set(entries.keys) }
    var isEmpty: Bool { entries.isEmpty }
    func contains(_ root: String) -> Bool { entries[root] != nil }
    func isUnread(_ root: String) -> Bool { entries[root]?.unread == true }
    func ticket(_ root: String) -> Ticket { Ticket(root: root, session: session, epoch: epochs[root]) }
    func current(_ t: Ticket) -> Bool { active && !t.root.isEmpty && t == ticket(t.root) }
    func snapshot(_ t: Ticket) -> Snapshot? {
        guard current(t), let entry = entries[t.root] else { return nil }
        return Snapshot(ticket: t, activity: entry.latest)
    }
    // One encoded update: a completed import cannot be written without its entries.
    private func commit(_ next: [String: Entry], complete: Bool = false, skipping: Set<String>? = nil,
                        interests update: Interests? = nil) {
        let file = SnapshotFile(entries: next, imported: imported || complete,
                                excluded: complete ? [] : (skipping ?? excluded), interests: update ?? interests)
        guard active, !storageError, let data = try? JSONEncoder().encode(file) else {
            storageError = true
            return
        }
        defaults.set(data, forKey: key)
        guard defaults.data(forKey: key) == data else { storageError = true; return }
        if let update { interests = update }
        entries = next
        imported = file.imported
        excluded = file.excluded
    }
    func importSavedThreads(_ roots: [String], expectedRevision: Int) {
        guard needsSavedImport, revision == expectedRevision, !Task.isCancelled else { return }
        var next = entries
        for root in roots where !root.isEmpty && !excluded.contains(root) && next[root] == nil {
            next[root] = Entry(latest: .init(), unread: false, needsBaseline: true)
        }
        commit(next, complete: true)
        if imported { revision &+= 1 }
    }
    func setWatched(_ enabled: Bool, for t: Ticket, baseline: ForumActivity = .init()) {
        guard current(t), contains(t.root) != enabled else { return }
        var next = entries
        if enabled { next[t.root] = Entry(latest: baseline, unread: false) }
        else { next.removeValue(forKey: t.root) }
        var skip = excluded
        if !imported && !enabled { skip.insert(t.root) }
        commit(next, skipping: skip)
        revision &+= 1
        discard(t.root)
        epochs[t.root] = UUID() // invalidate prior reads, fetches and pending comment callbacks
    }
    // Capture ticket for the canonical thread root BEFORE sending. Only pass a committed reply.
    func finishComment(_ t: Ticket, confirmed: ForumActivity?) {
        guard current(t), let confirmed, confirmed.date != nil, !confirmed.ids.contains(t.root) else { return }
        discard(t.root)
        if contains(t.root) { receive(confirmed, for: t, ownIDs: confirmed.ids); revision &+= 1 }
        else { setWatched(true, for: t, baseline: confirmed) }
    }
    func receive(_ activity: ForumActivity, for t: Ticket, ownIDs: Set<String> = []) {
        receive([Update(ticket: t, activity: activity, ownIDs: ownIDs)])
    }

    struct Update {
        let ticket: Ticket
        let activity: ForumActivity
        let ownIDs: Set<String>
        var qualifying: Bool? = nil
    }

    /// Persist one refresh batch in a single write, using current entries so
    /// concurrent pin changes and newer read markers survive.
    func receive(_ updates: [Update], now: Date = .now) {
        var next = entries
        var changed = false
        for update in updates where current(update.ticket) {
            let root = update.ticket.root
            guard var entry = next[root] else { continue }
            if entry.needsBaseline == true {
                entry.latest = update.activity
                entry.needsBaseline = nil
            } else {
                let before = entry.latest
                entry.latest.merge(update.activity)
                let own = update.activity.ids.isSubset(of: update.ownIDs)
                let fresh = entry.latest != before && !entry.latest.ids.isSubset(of: before.ids)
                let eligible = fresh && (update.qualifying ?? !own)
                if entry.preference == .weekly {
                    if eligible { entry.waitingForDigest = true }
                    if entry.waitingForDigest == true, now.timeIntervalSince(entry.weeklyStart ?? .distantPast) >= 7 * 86400 {
                        entry.unread = true
                        entry.waitingForDigest = nil
                        entry.weeklyStart = now
                    } else if entry.latest == before { continue }
                } else {
                    guard entry.latest != before else { continue }
                    entry.unread = entry.unread || eligible
                }
            }
            next[root] = entry
            changed = true
        }
        if changed { commit(next) }
    }
    // Pass snapshots from the displayed revision, not newly fetched revisions.
    func markSeen(_ displayed: [Snapshot]) {
        var next = entries
        var changed = false
        for s in displayed where current(s.ticket) {
            let id = s.ticket.root
            guard var entry = next[id], entry.unread || entry.waitingForDigest == true,
                  entry.latest == s.activity else { continue }
            entry.waitingForDigest = nil
            entry.unread = false; next[id] = entry; changed = true
        }
        if changed { commit(next) }
    }
}


// Supply the app's moderation-filtered reply forest below the canonical root, across all loaded pages.
// An iterative walk avoids recursive stack growth. Only reply timestamps determine Forum order.
struct ForumSummary<Node> {
    let root: String
    let newestFirst: [Node]
    var latest: Node? { newestFirst.first }
    var replyCount: Int { newestFirst.count }
    private(set) var activity = ForumActivity()
    init(root: String, replies: [Node], id: (Node) -> String,
         date: (Node) -> Date, children: (Node) -> [Node]) {
        self.root = root
        var stack = replies
        var visited: Set<String> = [root]
        var index: [(key: String, date: Date, node: Node)] = []
        while let node = stack.popLast() {
            let key = id(node)
            guard !key.isEmpty, visited.insert(key).inserted else { continue }
            stack.append(contentsOf: children(node))
            let time = date(node)
            guard time.timeIntervalSinceReferenceDate.isFinite else { continue }
            index.append((key, time, node))
        }
        index.sort { $0.date == $1.date ? $0.key < $1.key : $0.date > $1.date }
        newestFirst = index.map { $0.node }
        if let first = index.first {
            for row in index.prefix(while: { $0.date == first.date }) {
                activity.merge(ForumActivity(reply: row.key, at: row.date))
            }
        }
    }
}

struct ForumRank {
    let id: String
    let reply: Double?
    let created: Double
    let count: Int

    static func latest(_ a: Self, _ b: Self) -> Bool {
        switch (a.reply, b.reply) {
        case let (l?, r?) where l != r: return l > r
        case (_?, nil): return true
        case (nil, _?): return false
        case (nil, nil) where a.created != b.created: return a.created > b.created
        default: return a.id < b.id
        }
    }

    static func most(_ a: Self, _ b: Self) -> Bool {
        a.count == b.count ? latest(a, b) : a.count > b.count
    }
}

// MARK: Forum integration
extension PostView {
    var forumRoot: String { record?.reply?.root.uri ?? uri }
}

extension SessionStore {
    func forumPreferences(for owner: ForumWatch) async throws -> [JSONValue] {
        try await owner.readPreferences { [self] in
            try await forumRead(for: owner) { try await BskyAPI.preferences($0) }
        }
    }

    func forumRead<T: Sendable>(for owner: ForumWatch, operation: @Sendable (XRPCTransport) async throws -> T) async throws -> T {
        guard forum === owner, isLoggedIn, !Task.isCancelled else { throw CancellationError() }
        return try await withAuthRetry(operation)
    }

    func watchAfterReply(_ ticket: ForumWatch.Ticket?, account: String, reply: String, sentAt: Date) {
        guard let ticket, activeDid == account, isLoggedIn else { return }
        forum?.finishComment(ticket, confirmed: ForumActivity(reply: reply, at: sentAt))
    }
}
