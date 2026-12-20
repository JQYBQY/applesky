import SwiftUI

/// Per-post info as a bottom drawer: Flow autoscroll, same-link discussion on Bluesky,
/// and reverse-image tools in the in-app browser.
struct PostInfoScreen: View {
    let uri: String

    @Environment(SessionStore.self) private var session
    @Environment(AppSettings.self) private var settings
    @Environment(Router.self) private var router
    @Environment(\.dismiss) private var dismiss

    @State private var post: PostView?
    @State private var error: String?
    @State private var saveToast: String?
    @State private var capturingFrame = false
    @State private var browserRequest: BrowserRequest?

    var body: some View {
        NavigationStack {
            List {
                autoscrollSection
                if let post {
                    Section("Earlier posts & inspiration") {
                        EarlierPostLink(post: post)
                        NavigationLink("Try matching posts from ESA") { MatchExamples() }
                    }
                    linkSection(post)
                    mediaSection(post)
                } else if error == nil {
                    ProgressView()
                        .frame(maxWidth: .infinity)
                        .listRowSeparator(.hidden)
                }
            }
            .listStyle(.insetGrouped)
            .navigationTitle("Post info")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
            .overlay(alignment: .bottom) {
                if let saveToast {
                    Text(saveToast)
                        .font(.footnote.weight(.semibold))
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .background(.ultraThinMaterial, in: Capsule())
                        .padding(.bottom, 24)
                }
            }
            .overlay {
                if let error, post == nil {
                    ErrorRetryView(message: error) { await load() }
                }
            }
            .task { await load() }
        }
        .fullScreenCover(item: $browserRequest) { InAppBrowser(request: $0) }
    }

    private var autoscrollSection: some View {
        Section {
            Toggle("Autoplay other fullscreen videos", systemImage: "play.circle", isOn: Binding(
                get: { settings.videoAutoplay },
                set: { settings.videoAutoplay = $0 }
            ))
            Toggle("Auto-scroll videos", systemImage: "arrow.down.circle", isOn: Binding(
                get: { settings.videoAutoscroll },
                set: { settings.videoAutoscroll = $0 }
            ))
            Toggle(isOn: Binding(
                get: { settings.flowAutoscroll },
                set: { settings.flowAutoscroll = $0 }
            )) {
                Label("Autoscroll photos and text", systemImage: settings.flowAutoscroll
                      ? "arrow.down.circle.fill"
                      : "arrow.down.circle")
            }
        } header: {
            Text("Reels")
        } footer: {
            Text("Reels always start automatically. Turn on auto-scroll to move to the next video when it ends. Photos and text have their own timer.")
        }
    }

    @ViewBuilder
    private func linkSection(_ post: PostView) -> some View {
        let links = PostLinks.urls(in: post)
        Section {
            if links.isEmpty {
                Text("This post doesn’t include a web link.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(links, id: \.absoluteString) { link in
                    Button {
                        router.push(.linkPosts(url: PostLinks.canonical(link).absoluteString))
                    } label: {
                        VStack(alignment: .leading, spacing: 4) {
                            Label("Browse posts with this link", systemImage: "bubble.left.and.bubble.right")
                                .font(.body.weight(.medium))
                            Text(link.absoluteString)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(2)
                        }
                    }
                    Button {
                        browserRequest = BrowserRequest(url: link, post: post)
                    } label: {
                        Label("Open link", systemImage: "safari")
                    }
                }
            }
        } header: {
            Text("Same link on Bluesky")
        } footer: {
            if !links.isEmpty {
                Text("Opens a Reddit-style list of every post that shared the URL, with replies under each one.")
            }
        }
    }

    @ViewBuilder
    private func mediaSection(_ post: PostView) -> some View {
        let images = PostLinks.reverseImageCandidates(in: post)
        let isVideo = PostMedia.source(post.embed)?.isVideo == true
        Section {
            if images.isEmpty {
                Text("No image or video on this post.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(Array(images.enumerated()), id: \.offset) { index, imageURL in
                    Menu {
                        ForEach(PostLinks.reverseSearchDestinations(for: imageURL), id: \.title) { dest in
                            Button(dest.title) {
                                browserRequest = BrowserRequest(url: dest.url, post: post)
                            }
                        }
                    } label: {
                        Label(images.count == 1
                              ? (isVideo ? "Search video thumbnail on the web" : "Search image on the web")
                              : "Search image \(index + 1) on the web",
                              systemImage: "magnifyingglass")
                    }
                }
                if isVideo {
                    Button {
                        Task { await saveCurrentFrame(for: post) }
                    } label: {
                        if capturingFrame {
                            ProgressView()
                        } else {
                            Label("Save frame with @\(post.author.handle)", systemImage: "camera.viewfinder")
                        }
                    }
                    .disabled(capturingFrame)
                }
            }
        } header: {
            Text("Find media elsewhere")
        } footer: {
            Text(isVideo
                 ? "Reverse search uses the post’s thumbnail URL. Save a frame first if you need the exact moment on screen, then share that photo into Lens or similar."
                 : "Opens Google Lens, TinEye, or Yandex in the in-app browser with this post’s image URL.")
        }
    }

    private func load() async {
        if let seeded = PostSeed.shared.post(for: uri) {
            post = seeded
        }
        do {
            let views = try await session.withAuthRetry { [uri] t in
                try await BskyAPI.posts(t, uris: [uri])
            }
            if let found = views.first {
                post = found
                PostSeed.shared.store(found, warmMedia: false)
            } else if post == nil {
                error = "Post not found"
            }
            error = nil
        } catch {
            if post == nil { self.error = friendlyError(error) }
        }
    }

    private func saveCurrentFrame(for post: PostView) async {
        capturingFrame = true
        defer { capturingFrame = false }
        do {
            try await ActiveVideo.shared.saveCreditedFrame(for: post, pausing: false)
            showToast("Saved to Photos with @\(post.author.handle)")
        } catch MediaSave.SaveError.noImage {
            showToast("Play the video, then try again.")
        } catch MediaSave.SaveError.photos {
            showToast("Allow photo access in Settings to save frames.")
        } catch {
            showToast("Couldn't save that frame.")
        }
    }

    private func showToast(_ message: String) {
        withAnimation(.snappy) { saveToast = message }
        Task {
            try? await Task.sleep(for: .seconds(1.8))
            withAnimation(.snappy) { if saveToast == message { saveToast = nil } }
        }
    }
}
