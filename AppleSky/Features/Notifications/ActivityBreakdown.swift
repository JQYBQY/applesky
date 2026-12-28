import SwiftUI

enum ActivityFilter: String, CaseIterable {
    case everything = "All activity", replies = "Replies", mentions = "Mentions", follows = "Followers"
    case watched = "Watched threads", creators = "Creator updates", reactions = "Likes and reposts"

    func accepts(_ item: NotificationView, watched roots: Set<String>) -> Bool {
        switch self {
        case .everything: true
        case .replies: item.reason == "reply"
        case .mentions: item.reason == "mention"
        case .follows: item.reason == "follow"
        case .creators: item.reason == "subscribed-post"
        case .reactions: item.isPostReaction
        case .watched: roots.contains(item.record?.reply?.root.uri ?? item.reasonSubject ?? item.postURI ?? "")
        }
    }
}

struct ActivityBundle: Identifiable {
    let id: String
    var events: [NotificationView]
    var grouped: Bool
    var detail: String {
        let replies = events.count { $0.reason == "reply" }
        let likes = events.count { $0.reason.hasPrefix("like") }
        let shares = events.count - replies - likes
        return [(likes, "like"), (replies, "reply"), (shares, "repost")].compactMap { n, label in
            guard n > 0 else { return nil }
            let word = n == 1 ? label : (label == "reply" ? "replies" : label + "s")
            return "\(n) \(word)"
        }.joined(separator: " · ")
    }

    static func make(_ groups: [NotificationGroup], filter: ActivityFilter, roots: Set<String>) -> [Self] {
        var result: [Self] = []
        var indexes: [String: Int] = [:]
        for group in groups {
            let items = group.items.filter { filter.accepts($0, watched: roots) }
            guard let first = items.first else { continue }
            if first.isPostReaction || first.reason == "reply" {
                for event in items {
                    let parent = event.record?.reply?.parent.uri ?? event.reasonSubject
                    let key = (event.isPostReaction ? event.postURI : parent) ?? event.id
                    if let index = indexes[key] {
                        result[index].events.append(event)
                        result[index].grouped = true
                    } else {
                        indexes[key] = result.count
                        result.append(Self(id: key, events: [event], grouped: false))
                    }
                }
            } else {
                result.append(Self(id: first.id, events: items, grouped: false))
            }
        }
        return result
    }
}

struct ActivityBreakdown: View {
    let groups: [NotificationGroup]
    let subjects: [String: PostView]
    let filter: ActivityFilter
    @Environment(SessionStore.self) private var session
    @Environment(Router.self) private var router
    @State private var expanded = Set<String>()
    var body: some View {
        let bundles = ActivityBundle.make(groups, filter: filter, roots: filter == .watched ? session.forum?.roots ?? [] : [])
        if bundles.isEmpty { Text("No matching activity on loaded pages.").foregroundStyle(.secondary) }
        ForEach(bundles) { bundle in
            if bundle.grouped {
                Button {
                    if !expanded.insert(bundle.id).inserted { expanded.remove(bundle.id) }
                } label: {
                    HStack {
                        let people = Set(bundle.events.map(\.author.did)).count
                        AvatarView(url: bundle.events.first?.author.avatar, size: 36)
                        VStack(alignment: .leading, spacing: 4) {
                            Text(people == 1 ? "1 person interacted with your post" : "\(people) people interacted with your post")
                                .font(.subheadline.weight(.semibold))
                            if let post = subjects[bundle.id], !ContentLabels.isNsfw(post),
                               !InteractionStore.shared.isHidden(post.uri), !post.text.isEmpty {
                                Text(post.text).font(.subheadline).lineLimit(2)
                            }
                            Text(bundle.detail).font(.footnote).foregroundStyle(.secondary)
                        }
                        Spacer()
                        if bundle.events.contains(where: session.notificationReads.unread) {
                            Circle().fill(Color.accentColor).frame(width: 8, height: 8)
                        }
                        Image(systemName: expanded.contains(bundle.id) ? "chevron.up" : "chevron.down")
                    }
                }.buttonStyle(.plain)
            }
            if !bundle.grouped || expanded.contains(bundle.id) {
                NotificationRows(groups: NotificationGroup.group(bundle.events, bundlePosts: true),
                                 subjects: subjects) { router.push($0) }
            }
        }
    }
}
