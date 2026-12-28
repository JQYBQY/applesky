import SwiftUI

@MainActor @Observable final class UndoCenter {
    static let shared = UndoCenter()
    struct Offer: Identifiable {
        let id = UUID()
        let message: String
        let undo: @MainActor () -> Void
    }
    private(set) var current: Offer?
    private var expiry: Task<Void, Never>?
    func offer(_ message: String, undo: @escaping @MainActor () -> Void) {
        clear()
        current = Offer(message: message, undo: undo)
        expiry = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(6)) } catch { return }
            self?.clear()
        }
    }
    func clear() { expiry?.cancel(); expiry = nil; current = nil }
    func undo(_ id: UUID) {
        guard let item = current, item.id == id else { return }
        clear()
        item.undo()
    }
}

struct UndoBanner: View {
    var body: some View {
        if let item = UndoCenter.shared.current {
            HStack {
                Text(item.message).lineLimit(2)
                Spacer(minLength: 8)
                Button("Undo") { UndoCenter.shared.undo(item.id) }.bold()
            }
            .font(.subheadline).padding(.horizontal, 16).frame(minHeight: 48)
            .glassEffect(.regular, in: .rect(cornerRadius: 21)).padding(.horizontal)
        }
    }
}

extension DiscoveryLibrary {
    func interest(matching term: String) -> Interest? {
        prefs.interests.first { $0.queries.contains { $0.caseInsensitiveCompare(term) == .orderedSame } }
    }

    func tune(_ raw: String, frequency: Int) {
        let term = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !term.isEmpty, let viewer else { return }
        let prior = interest(matching: term)
        var next = prior ?? Interest(name: term, queries: [term])
        next.frequency = min(3, max(0, frequency))
        let hidden = prefs.excluded.filter { $0.caseInsensitiveCompare(term) == .orderedSame }
        if frequency > 0 && !hidden.isEmpty { prefs.excluded.removeAll { hidden.contains($0) } }
        save(next)
        let updated = next
        UndoCenter.shared.offer(prefs.mixIn ? "Updated \(term)" : "Saved · Home recommendations are off") {
            guard self.viewer == viewer, let i = self.prefs.interests.firstIndex(of: updated) else { return }
            if let prior { self.prefs.interests[i] = prior } else { self.prefs.interests.remove(at: i) }
            let restore = hidden.filter { !self.prefs.excluded.contains($0) }
            if !restore.isEmpty { self.prefs.excluded += restore }
            self.revision += 1
        }
    }

    func exclude(_ term: String) {
        guard let viewer, !term.isEmpty, !prefs.excluded.contains(term) else { return }
        prefs.excluded.append(term)
        revision += 1
        UndoCenter.shared.offer("Hidden from Home") {
            guard self.viewer == viewer else { return }
            self.prefs.excluded.removeAll { $0 == term }
            self.revision += 1
        }
    }
}

struct TuneRequest: Identifiable {
    let id = UUID()
    let post: PostView
    var source: FeedSource?
}

struct TuningBadge: View {
    let post: PostView
    let source: FeedSource
    let size: CGFloat
    @Environment(Router.self) private var router
    @Environment(SessionStore.self) private var session
    var body: some View {
        Button {
            if session.isLoggedIn { router.tuning = TuneRequest(post: post, source: source) }
            else { router.showingLogin = true }
        } label: {
            FeedBadge(source: source, size: size).frame(minWidth: 26, minHeight: 28).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("From \(source.label). Tune Home")
    }
}

struct TunePost: View {
    let request: TuneRequest
    @Environment(\.dismiss) private var dismiss
    @Environment(Router.self) private var router
    @State private var library = DiscoveryLibrary.shared
    @State private var term = ""
    private var topic: String { term.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        NavigationStack {
            List {
                Section("Why am I seeing this?") {
                    if let source = request.source { Label(source.label, systemImage: "square.stack") }
                    Text("Posted by @\(request.post.author.handle)").foregroundStyle(.secondary)
                    let matches = library.prefs.interests.filter { idea in
                        idea.queries.contains { request.post.text.localizedCaseInsensitiveContains($0) }
                    }
                    if !matches.isEmpty {
                        Text("Matches " + matches.prefix(3).map(\.name).joined(separator: ", ")).font(.subheadline)
                    }
                }
                Section {
                    TextField("Topic or phrase", text: $term)
                    if let prior = library.interest(matching: topic) {
                        Picker("Frequency", selection: Binding(get: { prior.frequency }, set: { tune($0) })) {
                            Text("Off").tag(0)
                            Text("Occasionally").tag(1)
                            Text("Often").tag(2)
                            Text("Frequently").tag(3)
                        }
                    }
                    Button("More like this", systemImage: "hand.thumbsup") { tune(3) }
                    if let prior = library.interest(matching: topic), prior.frequency > 0 {
                        Button("Less like this", systemImage: "hand.thumbsdown") { tune(prior.frequency - 1) }
                    } else {
                        Button("Follow topic", systemImage: "plus") { tune(1) }
                    }
                    Button("Hide topic from Home", systemImage: "eye.slash") { library.exclude(topic); dismiss() }
                } footer: {
                    Text("Only your Home mix changes. Followed search terms are sent to Bluesky when checking for posts.")
                }
                Section {
                    Button("Hide @\(request.post.author.handle) from Home") {
                        library.exclude("from:" + request.post.author.handle); dismiss()
                    }
                    ForEach(library.prefs.interests.filter(\.project)) { project in
                        Button("Add discussion to \(project.name)") {
                            var next = project
                            next.threads.append(request.post.forumRoot)
                            library.save(next)
                            dismiss()
                        }.disabled(project.threads.contains(request.post.forumRoot))
                    }
                    Button("All interests and filters") { dismiss(); router.push(.library(.interests)) }
                }
            }
            .onAppear { term = Interest.seed(request.post) }
            .navigationTitle("Tune Home").navigationBarTitleDisplayMode(.inline)
            .toolbar { Button("Done") { dismiss() } }
        }
    }
    private func tune(_ frequency: Int) {
        guard !topic.isEmpty else { return }
        library.tune(topic, frequency: frequency)
        dismiss()
    }
}
