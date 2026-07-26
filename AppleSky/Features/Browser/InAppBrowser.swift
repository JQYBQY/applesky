import SwiftUI
import WebKit

/// A link opened from a post, remembered together with the post that shared it.
struct BrowserRequest: Identifiable, Hashable {
    let url: URL
    let post: PostView?
    var id: String { url.absoluteString + (post?.uri ?? "") }
}

extension BrowserRequest {
    /// Fixture used by `--uitest-browser` so the docked-post layout can be exercised
    /// without depending on a live post that happens to contain a link.
    static var uiTestSample: BrowserRequest {
        let author = ProfileViewBasic(did: "did:plc:sample", handle: "artist.bsky.social",
                                      displayName: "Sample Artist", avatar: nil)
        let record = PostRecord(text: "Completely forgot to post the link to this 😅 Here you go y'all! example.com",
                                createdAt: isoNow())
        let post = PostView(uri: "at://did:plc:sample/app.bsky.feed.post/sample", cid: "sample",
                            author: author, record: record, replyCount: 3, repostCount: 12,
                            likeCount: 71, quoteCount: 0, indexedAt: isoNow())
        return BrowserRequest(url: URL(string: "https://example.com")!, post: post)
    }
}

/// Drives one WKWebView from SwiftUI (reload / back / progress).
@MainActor
@Observable
final class WebViewModel {
    var progress: Double = 0
    var isLoading = false
    var canGoBack = false
    var host: String = ""
    fileprivate weak var webView: WKWebView?

    func reload() { webView?.reload() }
    func goBack() { webView?.goBack() }
}

struct WebView: UIViewRepresentable {
    let url: URL
    let model: WebViewModel

    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.allowsInlineMediaPlayback = true
        // Ephemeral: nothing from browsing is written to the app's storage.
        config.websiteDataStore = .nonPersistent()
        let web = WKWebView(frame: .zero, configuration: config)
        web.allowsBackForwardNavigationGestures = true
        web.navigationDelegate = context.coordinator
        context.coordinator.observe(web)
        model.webView = web
        web.load(URLRequest(url: url))
        return web
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {}

    func makeCoordinator() -> Coordinator { Coordinator(model: model) }

    @MainActor
    final class Coordinator: NSObject, WKNavigationDelegate {
        let model: WebViewModel
        private var observations: [NSKeyValueObservation] = []

        init(model: WebViewModel) { self.model = model }

        func observe(_ web: WKWebView) {
            observations = [
                web.observe(\.estimatedProgress, options: [.new]) { [model] web, _ in
                    Task { @MainActor in model.progress = web.estimatedProgress }
                },
                web.observe(\.isLoading, options: [.new]) { [model] web, _ in
                    Task { @MainActor in model.isLoading = web.isLoading }
                },
                web.observe(\.canGoBack, options: [.new]) { [model] web, _ in
                    Task { @MainActor in model.canGoBack = web.canGoBack }
                },
                web.observe(\.url, options: [.new]) { [model] web, _ in
                    Task { @MainActor in model.host = web.url?.host() ?? model.host }
                },
            ]
        }

        /// Keep http(s) in-app; hand anything else (mailto:, app links) to the system.
        func webView(_ webView: WKWebView,
                     decidePolicyFor navigationAction: WKNavigationAction) async -> WKNavigationActionPolicy {
            guard let url = navigationAction.request.url else { return .allow }
            if let scheme = url.scheme?.lowercased(), scheme != "http", scheme != "https" {
                await UIApplication.shared.open(url)
                return .cancel
            }
            return .allow
        }
    }
}

/// Full-screen in-app browser with the sharing post docked at the bottom.
///
/// Modelled on X/Twitter: the web page fills the screen behind floating controls, and the
/// post that shared the link stays pinned in a bottom sheet. Drag that sheet up to read the
/// whole post and its comments without losing the page; tap ✕ to return to the app.
struct InAppBrowser: View {
    let request: BrowserRequest

    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @State private var model = WebViewModel()
    /// The sheet is always up; only its height changes.
    @State private var showingPost = true

    static let compactHeight: CGFloat = 210

    var body: some View {
        ZStack(alignment: .top) {
            WebView(url: request.url, model: model)
                .ignoresSafeArea(edges: .bottom)

            if model.isLoading {
                ProgressView(value: max(model.progress, 0.02))
                    .progressViewStyle(.linear)
                    .tint(Color.accentColor)
                    .frame(height: 2)
            }
        }
        .overlay(alignment: .bottom) { controls }
        .sheet(isPresented: $showingPost) {
            BrowserPostSheet(post: request.post, url: request.url)
                .presentationDetents(request.post == nil
                                     ? [.height(Self.compactHeight)]
                                     : [.height(Self.compactHeight), .large])
                // The page stays live and scrollable while the card is small.
                .presentationBackgroundInteraction(.enabled(upThrough: .height(Self.compactHeight)))
                .interactiveDismissDisabled()
                .presentationDragIndicator(.visible)
        }
    }

    // MARK: Floating controls (close · domain + menu · reload)

    private var controls: some View {
        HStack {
            Button {
                dismiss()
            } label: {
                Image(systemName: "xmark")
                    .font(.body.weight(.semibold))
                    .frame(width: 38, height: 38)
                    .background(.ultraThinMaterial, in: Circle())
            }
            .accessibilityLabel("Close browser")

            Spacer(minLength: 8)

            HStack(spacing: 8) {
                if model.canGoBack {
                    Button {
                        model.goBack()
                    } label: {
                        Image(systemName: "chevron.left").font(.footnote.weight(.semibold))
                    }
                    .accessibilityLabel("Back")
                }
                Text(model.host.isEmpty ? (request.url.host() ?? "") : model.host)
                    .font(.footnote)
                    .lineLimit(1)
                Menu {
                    ShareLink(item: request.url) { Label("Share", systemImage: "square.and.arrow.up") }
                    Button("Open in Safari", systemImage: "safari") { openURL(request.url) }
                    Button("Copy link", systemImage: "link") { UIPasteboard.general.url = request.url }
                } label: {
                    Image(systemName: "ellipsis").font(.footnote.weight(.semibold))
                }
                .accessibilityLabel("Page options")
            }
            .padding(.horizontal, 14)
            .frame(height: 38)
            .background(.ultraThinMaterial, in: Capsule())

            Spacer(minLength: 8)

            Button {
                model.reload()
            } label: {
                Image(systemName: "arrow.clockwise")
                    .font(.body.weight(.semibold))
                    .frame(width: 38, height: 38)
                    .background(.ultraThinMaterial, in: Circle())
            }
            .accessibilityLabel("Reload")
        }
        .padding(.horizontal, 14)
        // Sit just above the docked post card, as in X.
        .padding(.bottom, Self.compactHeight + 12)
    }
}

/// The docked post: a compact card when small, the full post + comments when dragged up.
private struct BrowserPostSheet: View {
    let post: PostView?
    let url: URL

    @Environment(SessionStore.self) private var session
    @Environment(Router.self) private var router
    @State private var interactions = InteractionStore.shared

    var body: some View {
        if let post {
            // At the large detent this becomes the full thread, so the comments are one
            // drag away without closing the page.
            NavigationStack {
                PostDetailScreen(uri: post.uri, compactHeader: post)
                    // No title bar: the compact card should read as the post itself.
                    .toolbar(.hidden, for: .navigationBar)
            }
        } else {
            VStack(spacing: 8) {
                Text(url.host() ?? "Link")
                    .font(.headline)
                Text(url.absoluteString)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(3)
            }
            .padding()
        }
    }
}
