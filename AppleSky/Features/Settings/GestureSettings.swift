import SwiftUI

enum PostGestureAction: String, CaseIterable {
    case profile = "Open profile", like = "Like", bookmark = "Save bookmark", options = "Save options", tune = "Tune Home"
    @MainActor func run(_ post: PostView, router: Router, session: SessionStore) {
        guard session.isLoggedIn else { router.showingLogin = true; return }
        let generation = session.generation
        switch self {
        case .profile: router.push(.profile(actor: post.author.did))
        case .tune: router.tuning = TuneRequest(post: post)
        case .options: router.saveOptions = post
        case .like, .bookmark:
            Task {
                guard session.generation == generation else { return }
                let store = InteractionStore.shared
                if self == .like { await store.toggleLike(post: post, session: session, addOnly: true) }
                else if !store.bookmarked(post) { await store.toggleBookmark(post, session: session) }
                else { router.saveOptions = post }
            }
        }
    }
}

enum ReelHoldAction: String, CaseIterable {
    case center = "Hide controls in center", anywhere = "Hide controls anywhere", speed = "Speed up anywhere", sides = "Side speed only"
}

struct GestureSettings: View {
    @AppStorage("postDoubleTap") private var doubleTap = PostGestureAction.like
    @AppStorage("postSwipeLeft") private var swipe = PostGestureAction.profile
    @AppStorage("reelHold") private var hold = ReelHoldAction.center
    @AppStorage("relatedVideo") private var related = false
    @Environment(AppSettings.self) private var settings
    var body: some View {
        Form {
            Section {
                Picker("Double tap a post", selection: $doubleTap) {
                    ForEach(PostGestureAction.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }
                Picker("Swipe left", selection: $swipe) {
                    ForEach(PostGestureAction.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }
            } footer: {
                Text("Swipe left on an open post or after the last image in Reels. Forum votes and video edge skips keep their own gestures.")
            }
            Section("Reels") {
                Picker("Hold video", selection: $hold) {
                    ForEach(ReelHoldAction.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }
                if hold != .anywhere {
                    Text("Hold a side for 2× speed. Drag down to select a speed and release to lock it.").font(.footnote).foregroundStyle(.secondary)
                }
                Toggle("Auto-scroll videos", isOn: Binding(get: { settings.videoAutoscroll }, set: { settings.videoAutoscroll = $0 }))
                Toggle("Prefer related videos", isOn: $related).disabled(!settings.videoAutoscroll)
                Text("When auto-scrolling, look ahead for videos from the same creator or with shared tags. Otherwise play the next post.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
        }.navigationTitle("Gestures & playback").navigationBarTitleDisplayMode(.inline)
    }
}
