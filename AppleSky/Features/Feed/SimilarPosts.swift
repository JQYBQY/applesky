import SwiftUI

/// Only collapse a complete, identical set of files or a single shared destination.
/// Keep replies and quotes in place and leave Reels' paging order alone.
struct HomeGroups {
    enum Key: Hashable {
        case files([MatchKey]), link(URL)
        init?(_ post: PostView) {
            guard post.record?.reply == nil, post.embed?.record == nil, !ContentLabels.isNsfw(post) else { return nil }
            if let media = PostMedia.source(post.embed) {
                let files = MatchKey.mediaKeys(post)
                guard !files.isEmpty, files.count == media.count else { return nil }
                self = .files(files)
            } else {
                let links = PostLinks.urls(in: post)
                guard links.count == 1 else { return nil }
                self = .link(PostLinks.canonical(links[0]))
            }
        }
    }
    let scope = UUID()
    private(set) var rows: [FeedViewPost] = []
    private(set) var groups: [String: [PostView]] = [:]
    private(set) var positions = FeedPositions([])
    private var primary: [Key: String] = [:]
    private var consumed = 0

    mutating func update(_ visible: [FeedViewPost]) {
        guard consumed < visible.count else { return }
        let offset = rows.count
        for item in visible.dropFirst(consumed) {
            if let key = Key(item.post) {
                if let id = primary[key] {
                    groups[id, default: []].append(item.post)
                    continue
                }
                primary[key] = item.id
            }
            rows.append(item)
        }
        consumed = visible.count
        positions.append(Array(rows.dropFirst(offset)), startingAt: offset)
    }
}

struct MoreCaptions: View {
    let posts: [PostView]
    @Environment(Router.self) private var router
    @State private var expanded = false
    var body: some View {
        DisclosureGroup(isExpanded: $expanded) {
            ForEach(posts.indices, id: \.self) { i in
                let post = posts[i]
                Button { router.open(post) } label: {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("@" + post.author.handle).fontWeight(.semibold)
                        Text(post.text.isEmpty ? "Open discussion" : post.text).lineLimit(4)
                    }.multilineTextAlignment(.leading).frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.vertical, 6)
                }.buttonStyle(.plain)
            }
        } label: {
            Text("\(posts.count) more " + (posts.count == 1 ? "post" : "posts")).fontWeight(.medium)
        }.font(.footnote).padding(10)
    }
}
