import SwiftUI
import UserNotifications

struct SmartBoard: Identifiable, Codable, Sendable {
    enum Filter: String, Codable, CaseIterable { case any = "Any post", links = "Links", media = "Media", projects = "Repositories" }
    var id = UUID()
    var name = ""
    var terms = ""
    var filter = Filter.any
    var items: [Visit] = []
    var phrases: [String] { Interest.unique(terms.components(separatedBy: ",")) }
    func matches(_ post: PostView) -> Bool {
        let haystack = post.text + " @" + post.author.handle + " " + PostLinks.urls(in: post).map(\.absoluteString).joined(separator: " ")
        guard phrases.contains(where: { haystack.localizedCaseInsensitiveContains($0) }) else { return false }
        switch filter {
        case .any: return true
        case .links: return !PostLinks.urls(in: post).isEmpty
        case .media: return PostMedia.source(post.embed) != nil
        case .projects: return !ProjectLinks.inPost(post).isEmpty
        }
    }

    mutating func collect(_ posts: [PostView]) -> Bool {
        var seen = Set(items.map(\.target))
        let fresh = posts.filter { seen.insert($0.uri).inserted && matches($0) }
        guard !fresh.isEmpty else { return false }
        items = Array((fresh.map(Visit.entry) + items).prefix(500))
        return true
    }
}

struct Note: Codable, Identifiable {
    var id: String
    var label: String
    var text: String
    var date = Date()
}

struct PostReminder: Codable, Identifiable {
    var id = UUID()
    var item: Visit
    var root: String
    var due: Date?
    var key: String { "AppleSky.reminder." + id.uuidString }
}

struct NotebookData: Codable {
    var boards: [SmartBoard] = []
    var notes: [Note] = []
    var reminders: [PostReminder] = []
}

@MainActor @Observable final class Notebook {
    static let shared = Notebook()
    private var file: URL?
    private(set) var owner: String?
    var message: String?
    private static let writer = DispatchQueue(label: "AppleSky.notebook", qos: .utility)
    var data = NotebookData() {
        didSet {
            guard let file else { return }
            Self.writer.async { [data, weak self] in
                do { try PrivateFiles.write(data, at: file) }
                catch {
                    Task { @MainActor in
                        guard self?.file == file else { return }
                        self?.message = "Couldn’t save changes. " + error.localizedDescription
                    }
                }
            }
        }
    }

    func activate(_ did: String?) {
        file = nil
        owner = did
        message = nil
        let url = PrivateFiles.directory(did).appending(path: "notebook.json")
        data = Self.writer.sync { PrivateFiles.read(NotebookData.self, at: url) ?? NotebookData() }
        file = url
    }

    func collect(_ posts: [PostView], for viewer: String?) {
        guard !data.boards.isEmpty, viewer == owner else { return }
        let eligible = posts.filter { !InteractionStore.shared.isHidden($0.uri) && $0.author.viewer?.blockedBy != true }
        var changed = false
        var boards = data.boards
        for i in boards.indices where boards[i].collect(eligible) { changed = true }
        if changed { data.boards = boards }
    }

    func note(_ item: Note) {
        var list = data.notes.filter { $0.id != item.id }
        if !item.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { list.insert(item, at: 0) }
        data.notes = list
    }

    func schedule(_ reminder: PostReminder) async {
        guard let did = owner else { return }
        data.reminders.append(reminder)
        guard let due = reminder.due else { message = "Check Reminders or Catch Up for new replies."; return }
        let center = UNUserNotificationCenter.current()
        do {
            let allowed = try await center.requestAuthorization(options: [.alert, .sound])
            guard owner == did, data.reminders.contains(where: { $0.id == reminder.id }) else { return }
            guard allowed else { message = "Saved in Reminders. Enable notifications in iPhone Settings for alerts."; return }
            let content = UNMutableNotificationContent()
            content.title = "AppleSky"
            content.body = "A post you saved is ready to revisit."
            content.userInfo = ["account": did, "reminder": reminder.id.uuidString]
            content.sound = .default
            let trigger = UNTimeIntervalNotificationTrigger(timeInterval: max(1, due.timeIntervalSinceNow), repeats: false)
            try await center.add(.init(identifier: reminder.key, content: content, trigger: trigger))
            if owner == did { message = "Reminder scheduled." }
        } catch {
            if owner == did { message = "Saved in Reminders. iOS couldn’t schedule an alert." }
        }
    }

    func receivedReply(root: String, date: Date?, viewer: String?) {
        guard let date, viewer == owner else { return }
        for i in data.reminders.indices where data.reminders[i].root == root && data.reminders[i].due == nil && date > data.reminders[i].item.date {
            data.reminders[i].due = date
        }
    }

    func remove(_ offsets: IndexSet) {
        let ids = offsets.map { data.reminders[$0].key }
        let center = UNUserNotificationCenter.current()
        center.removePendingNotificationRequests(withIdentifiers: ids)
        center.removeDeliveredNotifications(withIdentifiers: ids)
        let removed = offsets.map { data.reminders[$0] }
        data.reminders.remove(atOffsets: offsets)
        guard let viewer = owner else { return }
        UndoCenter.shared.offer("Reminder removed") {
            Task {
                for entry in removed {
                    guard self.owner == viewer else { return }
                    if self.data.reminders.contains(where: { $0.id == entry.id }) { continue }
                    if let due = entry.due, due > .now { await self.schedule(entry) }
                    else { self.data.reminders.append(entry) }
                }
            }
        }
    }
}

struct NoteEditor: View {
    @Environment(\.dismiss) private var dismiss
    @State private var note: Note

    init(id: String, label: String) {
        _note = State(initialValue: Notebook.shared.data.notes.first { $0.id == id } ?? Note(id: id, label: label, text: ""))
    }
    var body: some View {
        Form {
            Section {
                TextEditor(text: $note.text).frame(minHeight: 190)
            } header: { Text(note.label) } footer: { Text("Private to this account on this device. Save an empty note to remove it.") }
        }
        .navigationTitle("Private note")
        .toolbar { Button("Save") { note.date = Date(); Notebook.shared.note(note); dismiss() } }
    }
}

struct NotesList: View {
    @Environment(Router.self) private var router
    @State private var notebook = Notebook.shared
    @State private var query = ""
    var body: some View {
        List {
            ForEach(notebook.data.notes.filter { query.isEmpty || ($0.text + $0.label).localizedCaseInsensitiveContains(query) }) { note in
                Button { router.push(.library(.note(note.id, note.label))) } label: {
                    VStack(alignment: .leading) {
                        Text(note.label).font(.subheadline.bold())
                        Text(note.text).foregroundStyle(.primary).lineLimit(4)
                    }
                }.swipeActions(edge: .leading) {
                    Button("Open") {
                        if let uri = ATUri(note.id), uri.collection != "app.bsky.feed.post" {
                            router.push(.board(did: uri.did, rkey: uri.rkey))
                        } else { router.push(.post(uri: note.id)) }
                    }
                }
            }
        }.navigationTitle("Private notes").searchable(text: $query)
        .overlay { if notebook.data.notes.isEmpty { ContentUnavailableView("Add a note from a post or board menu", systemImage: "note.text") } }
    }
}

struct RemindersList: View {
    @Environment(SessionStore.self) private var session
    @Environment(AppSettings.self) private var settings
    @State private var notebook = Notebook.shared
    @State private var status = ""
    var body: some View {
        List {
            if !status.isEmpty { Text(status).font(.footnote) }
            ForEach(notebook.data.reminders) { reminder in
                VStack(alignment: .leading) {
                    if let due = reminder.due {
                        Text(due <= Date() ? "Ready to revisit" : due.formatted(date: .numeric, time: .shortened)).foregroundStyle(.tint)
                    } else { Text("Waiting for a reply").foregroundStyle(.secondary) }
                    VisitRow(item: reminder.item)
                }
            }.onDelete { notebook.remove($0) }
        }.navigationTitle("Reminders")
        .overlay { if notebook.data.reminders.isEmpty { ContentUnavailableView("No reminders", systemImage: "clock") } }
        .task { await check() }.refreshable { await check() }
    }
    private func check() async {
        let did = session.activeDid
        status = ""
        for root in Set(notebook.data.reminders.filter { $0.due == nil }.map(\.root)) {
            guard !Task.isCancelled, session.activeDid == did else { return }
            do { _ = try await DiscoverySearch.conversation(root, session: session, settings: settings) }
            catch { status = "Some threads couldn’t be checked. Pull to retry." }
        }
    }
}
