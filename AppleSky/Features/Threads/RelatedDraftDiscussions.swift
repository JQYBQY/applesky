import SwiftUI

/// Only match posts already encountered on this account. Never send unsent drafts to search.
enum DiscussionMatch {
    static func terms(_ text: String) -> Set<String> {
        let ignored: Set<String> = ["this", "that", "there", "have", "about", "from", "would", "what", "with", "does", "https", "your", "just"]
        return Set(text.prefix(800).lowercased().split { !$0.isLetter && !$0.isNumber }
            .filter { $0.count > 2 }.map(String.init)).subtracting(ignored)
    }
    @concurrent static func suggestions(_ text: String, posts: [PostView]) async -> [PostView] {
        let query = terms(text)
        guard !query.isEmpty else { return [] }
        var candidates: [(post: PostView, score: Int)] = []
        for post in posts where post.uri == post.forumRoot {
            if Task.isCancelled { return [] }
            let score = terms(post.text).intersection(query).count
            if score >= min(2, query.count) { candidates.append((post, score)) }
        }
        return candidates.sorted { $0.score > $1.score }.prefix(3).map(\.post)
    }
}

struct RelatedDraftDiscussions: View {
    let text: String
    @Environment(SessionStore.self) private var session
    @Environment(AppSettings.self) private var settings
    @State private var suggestions: [PostView] = []
    @State private var opened: PostView?
    var body: some View {
        VStack(alignment: .leading) {
            if !suggestions.isEmpty {
                DisclosureGroup("Related discussions (\(suggestions.count))") {
                    ForEach(suggestions, id: \.uri) { post in
                        Button { opened = post } label: {
                            Text(post.forumSubject).lineLimit(2).frame(maxWidth: .infinity, alignment: .leading)
                        }.padding(.vertical, 4)
                    }
                }.font(.subheadline)
            }
        }
        .task(id: text) {
            guard text.count >= 6 else { suggestions = []; return }
            do { try await Task.sleep(for: .milliseconds(420)) } catch { return }
            let policy = ForumVisibility(session.forum?.preferences ?? [])
            let candidates = InteractionStore.shared.matches.recent.prefix(350).filter {
                !ContentLabels.isNsfw($0) && policy.allows($0, settings: settings)
            }
            let rows = await DiscussionMatch.suggestions(text, posts: candidates)
            if !Task.isCancelled { suggestions = rows }
        }
        .sheet(item: $opened) { post in
            NavigationStack {
                ForumDiscussion(uri: post.uri).toolbar { Button("Back to draft") { opened = nil } }
            }
        }
    }
}
