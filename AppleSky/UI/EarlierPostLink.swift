import SwiftUI

struct EarlierPostLink: View {
    let post: PostView
    var compact = false
    @Environment(Router.self) private var router

    var body: some View {
        if post.record?.embed?.media != nil {
            MediaCreditPill(post: post, compact: compact)
        } else {
            textMatches
        }
    }

    private var textMatches: some View {
        let index = InteractionStore.shared.matches
        let matches = index.earlier(than: post, firstOnly: compact)
        return ForEach(matches, id: \.earlier.uri) { match in
            Button {
                router.open(match.earlier)
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: "square.on.square")
                    VStack(alignment: .leading, spacing: 3) {
                        Text("\(match.key.title) posted earlier").font(.caption.weight(.semibold))
                        Text("@\(match.earlier.author.handle)").font(.caption).lineLimit(1)
                        if !compact {
                            Text(match.attribution(in: post)).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    Spacer(minLength: 0)
                    Image(systemName: "chevron.right").font(.caption2.bold())
                }
                .padding(10)
                .background(.tint.opacity(0.09), in: RoundedRectangle(cornerRadius: 12))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityHint("Opens the earliest matching post found in this session")
            .accessibilityIdentifier("earlier-post")
        }
    }
}

struct FindRelatedButton: View {
    @Environment(SessionStore.self) private var session
    let post: PostView
    @Environment(Router.self) private var router

    var body: some View {
        if InteractionStore.shared.matches.canFindRelated(post) {
            let media = PostMedia.source(post.embed)
            Button {
                router.showRelated(post, account: session.activeDid)
            } label: {
                Label(media == nil ? "Find matching text" :
                        (media?.isVideo == true ? "Find similar videos" : "Find similar images"),
                      systemImage: media == nil ? "doc.text.magnifyingglass" : "photo.on.rectangle.angled")
            }
        }
    }
}
