import SwiftUI

/// Find a feed and add it: search Bluesky's directory, take one of the popular ones, or paste a
/// link. Adding saves it to your account's feeds — so it's there in every client, not just here —
/// and switches it on in whichever section you opened this from.
struct AddFeedSheet: View {
    let onAdded: (FeedSource) -> Void

    @Environment(SessionStore.self) private var session
    @Environment(\.dismiss) private var dismiss

    @State private var query = ""
    @State private var results: [GeneratorView] = []
    @State private var popular: [GeneratorView] = []
    @State private var lookup: Task<Void, Never>?
    @State private var link = ""
    @State private var adding: String?
    @State private var loading = false
    @State private var error: String?

    private var trimmedQuery: String { query.trimmingCharacters(in: .whitespaces) }
    private var shown: [GeneratorView] { trimmedQuery.isEmpty ? popular : results }

    var body: some View {
        NavigationStack {
            List {
                if let error {
                    Label(error, systemImage: "exclamationmark.triangle")
                        .font(.footnote)
                        .foregroundStyle(.red)
                }

                Section {
                    if loading && shown.isEmpty {
                        ProgressView()
                            .frame(maxWidth: .infinity)
                    }
                    ForEach(shown) { feed in
                        row(feed)
                    }
                    if !loading, shown.isEmpty, !trimmedQuery.isEmpty {
                        Text("No feeds found").font(.footnote).foregroundStyle(.secondary)
                    }
                } header: {
                    Text(trimmedQuery.isEmpty ? "Popular feeds" : "Results")
                }

                Section {
                    TextField("bsky.app feed link or at:// URI", text: $link)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                        .submitLabel(.go)
                        .onSubmit { Task { await addLink() } }
                    Button("Add from link") { Task { await addLink() } }
                        .disabled(link.trimmingCharacters(in: .whitespaces).isEmpty)
                } header: {
                    Text("Paste a link")
                } footer: {
                    Text(session.isLoggedIn
                         ? "Feeds you add are saved to your Bluesky account."
                         : "Sign in to keep feeds you add on your account.")
                }
            }
            .searchable(text: $query, prompt: "Search feeds")
            .navigationTitle("Add a feed")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
            }
            .task { await loadPopular() }
            .onChange(of: query) { _, typed in search(typed) }
            .onDisappear { lookup?.cancel() }
        }
    }

    private func row(_ feed: GeneratorView) -> some View {
        Button {
            Task { await add(feed) }
        } label: {
            HStack(spacing: 10) {
                CachedImage(url: feed.avatar.flatMap(URL.init(string:)), targetWidth: 80)
                    .frame(width: 40, height: 40)
                    .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
                VStack(alignment: .leading, spacing: 2) {
                    Text(FeedSource.cleanLabel(feed.displayName))
                        .font(.subheadline.weight(.medium))
                        .lineLimit(1)
                    if let creator = feed.creator {
                        Text("by @\(creator.handle)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    if let description = feed.description, !description.isEmpty {
                        Text(description)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                    }
                }
                Spacer(minLength: 0)
                if adding == feed.uri {
                    ProgressView()
                } else {
                    Image(systemName: "plus.circle.fill")
                        .font(.title3)
                        .foregroundStyle(Color.accentColor)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Add \(FeedSource.cleanLabel(feed.displayName))")
        .accessibilityIdentifier("add-feed-row")
    }

    // MARK: Finding feeds

    private func loadPopular() async {
        guard popular.isEmpty else { return }
        loading = true
        defer { loading = false }
        popular = (try? await session.withAuthRetry { t in try await BskyAPI.popularFeeds(t) }) ?? []
    }

    private func search(_ typed: String) {
        lookup?.cancel()
        let q = typed.trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty else { results = []; return }
        lookup = Task {
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled else { return }
            loading = true
            defer { loading = false }
            let found = (try? await session.withAuthRetry { t in
                try await BskyAPI.popularFeeds(t, query: q)
            }) ?? []
            guard !Task.isCancelled else { return }
            results = found
        }
    }

    // MARK: Adding

    private func add(_ feed: GeneratorView) async {
        adding = feed.uri
        defer { adding = nil }
        let source = FeedSource.fromGenerator(feed)
        if session.isLoggedIn {
            do {
                try await session.withAuthRetry { [uri = feed.uri] t in try await BskyAPI.saveFeed(t, uri: uri) }
            } catch {
                self.error = friendlyError(error)
                return
            }
        }
        onAdded(source)
        dismiss()
    }

    /// Accepts at:// URIs and https://bsky.app/profile/<actor>/feed/<slug> links.
    private func addLink() async {
        error = nil
        let input = link.trimmingCharacters(in: .whitespaces)
        guard !input.isEmpty else { return }
        do {
            var uri = input
            if !input.hasPrefix("at://") {
                guard let url = URL(string: input), url.host()?.contains("bsky.app") == true else {
                    error = "Enter an at:// URI or a bsky.app feed link"
                    return
                }
                let parts = url.path().split(separator: "/").map(String.init)
                guard parts.count >= 4, parts[0] == "profile", parts[2] == "feed" else {
                    error = "That doesn't look like a feed link"
                    return
                }
                let did = parts[1].hasPrefix("did:") ? parts[1]
                    : try await BskyAPI.resolveHandle(session.transport, handle: parts[1])
                uri = "at://\(did)/app.bsky.feed.generator/\(parts[3])"
            }
            let generator = try await session.withAuthRetry { [uri] t in
                try await BskyAPI.feedGenerator(t, uri: uri)
            }
            link = ""
            await add(generator)
        } catch {
            self.error = friendlyError(error)
        }
    }
}
