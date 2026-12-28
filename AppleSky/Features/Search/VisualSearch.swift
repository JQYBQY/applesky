import PhotosUI
import SwiftUI

struct VisualSearch: View {
    @Environment(SessionStore.self) private var session
    @Environment(AppSettings.self) private var settings
    @State private var photo: PhotosPickerItem?
    @State private var matches: [PostView] = []
    @State private var busy = false
    @State private var message: String?

    var body: some View {
        ScrollView {
            LazyVStack(spacing: 14) {
                let title = photo == nil ? "Choose an image" : "Choose another image"
                PhotosPicker(selection: $photo, matching: .images) {
                    Label(title, systemImage: "photo")
                }.buttonStyle(.borderedProminent)
                Text("Compares with up to 40 recent post previews on this device. Your photo stays private.")
                    .font(.footnote).foregroundStyle(.secondary).multilineTextAlignment(.center).padding(.horizontal)
                if busy { ProgressView() }
                if let message { Text(message).foregroundStyle(.secondary) }
                PortfolioGrid(matches: matches.filter { InteractionStore.shared.matches.eligible($0) })
                    .padding(.horizontal, 10)
            }
        }
        .navigationTitle("Search by image").navigationBarTitleDisplayMode(.inline)
        .task(id: photo) {
            guard let photo else { return }
            busy = true
            matches = []
            message = nil
            let viewer = session.activeDid
            do {
                let index = InteractionStore.shared.matches
                let policy = ForumVisibility(session.forum?.preferences ?? [])
                let sample: [(PostView, URL)] = index.recent.compactMap { post in
                    guard index.eligible(post), policy.allows(post, settings: settings),
                          let url = PostMedia.source(post.embed)?.previewURL else { return nil }
                    return (post, url)
                }.prefix(40).map { $0 }
                guard let data = try await photo.loadTransferable(type: Data.self) else { throw CocoaError(.fileReadUnknown) }
                try Task.checkCancellation()
                let local = URL(fileURLWithPath: "/reference-photo")
                let ranked = try await VisualRanker.rank(reference: local, candidates: sample.map(\.1)) { url in
                    if url == local { return ImageLoader.downsample(data: data, maxPixel: 320)?.cgImage }
                    return await ImageLoader.shared.image(for: url, targetWidth: 160)?.cgImage
                }
                guard !Task.isCancelled, session.activeDid == viewer else { return }
                matches = ranked.prefix(12).map { sample[$0.index].0 }
                if matches.isEmpty { message = "Browse more images and try again." }
            } catch {
                guard !Task.isCancelled else { return }
                message = "Couldn’t compare this image. Try another photo."
            }
            busy = false
        }
    }
}
