import SwiftUI

struct MediaCreditPill: View {
    let post: PostView
    var slot: Int?
    var compact = false
    var overMedia = false
    var explains = false
    var open: ((PostView) -> Void)?
    @Environment(SessionStore.self) private var session
    @Environment(Router.self) private var router
    @Environment(AppSettings.self) private var settings
    @AppStorage("showMediaCredits") private var enabled = true
    @State private var result: MediaOrigin?
    @State private var completed: Request?
    @State private var failed = false
    @State private var retry = 0

    private struct Request: Hashable {
        let uri: String
        let cid: String
        let slot: Int?
        let generation: Int
        let retry: Int
    }

    var body: some View {
        let request = Request(uri: post.uri, cid: post.cid, slot: slot, generation: session.generation, retry: retry)
        let matches = InteractionStore.shared.matches
        if enabled, !settings.textOnly, post.record?.embed?.media != nil, matches.eligible(post) {
            VStack(alignment: .leading, spacing: 4) {
                if completed == request {
                    if let result, matches.eligible(result.post) {
                        pill(result)
                    } else if explains {
                        if failed {
                            Button("Couldn’t check earlier uploads. Retry") { retry += 1 }
                        } else {
                            Text("No earlier match found in the posts checked.").foregroundStyle(.secondary)
                        }
                    }
                } else if explains {
                    ProgressView("Checking earlier uploads…")
                }
            }
            .task(id: request, priority: .utility) {
                do {
                    try await Task.sleep(for: .milliseconds(compact ? 900 : 350))
                    let origin = try await MediaOriginLookup.shared.lookup(post, slot: slot, extensive: !compact, session: session)
                    try Task.checkCancellation()
                    result = origin
                    failed = false
                } catch {
                    guard !Task.isCancelled else { return }
                    result = nil
                    failed = true
                }
                completed = request
            }
        }
    }

    private func pill(_ origin: MediaOrigin) -> some View {
        let author = origin.post.author
        let count = post.record?.embed?.media?.images?.count ?? post.record?.embed?.media?.items?.count ?? 1
        return Button {
            guard InteractionStore.shared.matches.eligible(origin.post) else { return }
            if let open { open(origin.post) } else { router.open(origin.post) }
        } label: {
            HStack(spacing: 5) {
                if slot == nil && count > 1 {
                    Text("\(origin.slot + 1)/\(count)").monospacedDigit()
                }
                Text(origin.evidence.rawValue).opacity(0.82)
                AvatarView(url: author.avatar, size: 18)
                Text(author.name).fontWeight(.semibold)
            }
            .lineLimit(1)
            .font(.caption)
            .foregroundStyle(overMedia ? Color.white : Color.primary)
            .padding(.horizontal, 9).padding(.vertical, 6)
            .background(overMedia ? Color.black.opacity(0.68) : Color.secondary.opacity(0.13), in: Capsule())
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(origin.evidence.rawValue), \(author.name), @\(author.handle)")
        .accessibilityHint("Open the earlier post")
        .accessibilityIdentifier("media-credit")
    }
}
