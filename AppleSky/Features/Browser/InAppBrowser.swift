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

/// Drives one WKWebView from SwiftUI (reload / back / progress / page-scroll direction).
@MainActor
@Observable
final class WebViewModel {
    var progress: Double = 0
    var isLoading = false
    var canGoBack = false
    var host: String = ""
    /// Page scroll direction for the dock: true once the page is scrolled meaningfully
    /// down (minimize the dock), false when it returns to the top (bring it back).
    @ObservationIgnored var onPageScroll: ((_ minimize: Bool) -> Void)?
    fileprivate weak var webView: WKWebView?

    private var minimizedByScroll = false

    /// Hysteresis rather than raw deltas: minimize past ~a header's worth of scrolling,
    /// restore only back at the very top, nothing in between flickers.
    func scrolled(toOffset y: CGFloat) {
        if minimizedByScroll {
            guard y <= 8 else { return }
            minimizedByScroll = false
            onPageScroll?(false)
        } else if y > 48 {
            minimizedByScroll = true
            onPageScroll?(true)
        }
    }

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
        web.scrollView.alwaysBounceVertical = true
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
                // The page's own scroll view is what decides whether the docked post
                // minimizes — reading the page and keeping the post a thumb-pull away.
                web.scrollView.observe(\.contentOffset, options: [.new]) { [model] _, change in
                    guard let y = change.newValue?.y else { return }
                    Task { @MainActor in model.scrolled(toOffset: y) }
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
/// Modelled on X/Twitter, but the dock is a *real* sheet on three native detents — a peek
/// strip, the post card, and the full comments — so the drawer physics (the pull, the
/// scrubbing between stops, the rubber-band dismiss past the smallest) are Apple's own.
/// What the app adds on top: scrolling the page parks the sheet at the peek, the toolbar
/// hugs whatever stop it's at, a right-swipe steps back down the ladder, and swiping the
/// sheet away leaves the browser entirely.
struct InAppBrowser: View {
    let request: BrowserRequest

    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @State private var model = WebViewModel()
    @State private var showingDock = true
    /// Which stop the sheet sits at. Driven by the user's drag *and* by the page: scroll
    /// down and it parks at the peek, back to the top and the card returns.
    @State private var detent: PresentationDetent = .height(Self.compactHeight)

    static let compactHeight: CGFloat = 210
    /// Just enough of the dock to show whose post it is and that comments are a pull away.
    static let peekHeight: CGFloat = 66

    private var isPeek: Bool { detent == .height(Self.peekHeight) }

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
        // The toolbar hugs whatever stop the dock sits at, and steps aside for the full
        // post — the thread has its own controls there.
        .overlay(alignment: .bottom) {
            if detent != .large {
                controls
                    .padding(.bottom, (isPeek ? Self.peekHeight : Self.compactHeight) + 12)
                    .transition(.opacity)
            }
        }
        .animation(.snappy(duration: 0.28), value: detent)
        .sheet(isPresented: $showingDock, onDismiss: { dismiss() }) {
            dock
                .presentationDetents([.height(Self.peekHeight), .height(Self.compactHeight), .large],
                                     selection: $detent)
                // The page stays live and scrollable behind the docked post; at large the
                // sheet covers it anyway.
                .presentationBackgroundInteraction(.enabled(upThrough: .height(Self.compactHeight)))
                // Pulling the content down at its top drags the sheet — which is why the
                // thread skips its pull-to-refresh in the dock (`browserDocked`). Scrolling
                // still works inside the comments once you're past the top.
                .presentationContentInteraction(.resizes)
                .presentationDragIndicator(.visible)
                .presentationBackground(Color.canvas)
        }
        .onAppear { model.onPageScroll = handlePageScroll }
    }

    // MARK: Docked post

    /// The sheet's content. Card and comments are one and the same view — the thread —
    /// so nothing swaps when the sheet grows past the card stop; only the peek strip is
    /// its own (small) piece.
    @ViewBuilder
    private var dock: some View {
        if let post = request.post {
            if isPeek {
                peekStrip(post)
            } else {
                NavigationStack {
                    PostDetailScreen(uri: post.uri, compactHeader: post, browserDocked: true)
                        // No title bar: the docked sheet should read as the post itself.
                        .toolbar(.hidden, for: .navigationBar)
                }
                .simultaneousGesture(rightSwipeBack)
            }
        } else {
            if isPeek {
                peekStrip(nil)
            } else {
                linkSummary
            }
        }
    }

    /// The peek stop: whose post this is, that comments are one pull away. Tapping goes
    /// straight to the comments.
    private func peekStrip(_ post: PostView?) -> some View {
        HStack(spacing: 8) {
            if let post {
                AvatarView(url: post.author.avatar, size: 22)
                Text(post.author.name)
                    .font(.footnote.weight(.semibold))
                    .lineLimit(1)
                Label("\(post.replyCount ?? 0)", systemImage: "bubble.right")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            } else {
                Image(systemName: "link")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                Text(request.url.host() ?? "Link")
                    .font(.footnote)
                    .lineLimit(1)
            }
            Spacer(minLength: 8)
            Text(request.post == nil ? "Show link" : "Comments")
                .font(.footnote.weight(.medium))
                .foregroundStyle(.tint)
            Image(systemName: "chevron.up")
                .font(.caption.weight(.bold))
                .foregroundStyle(.tint)
        }
        .padding(.horizontal, 14)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
        .contentShape(Rectangle())
        .onTapGesture {
            if request.post != nil {
                withAnimation(.snappy(duration: 0.3)) { detent = .large }
            } else {
                withAnimation(.snappy(duration: 0.3)) { detent = .height(Self.compactHeight) }
            }
        }
    }

    private var linkSummary: some View {
        VStack(spacing: 8) {
            Text(request.url.host() ?? "Link")
                .font(.headline)
            Text(request.url.absoluteString)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(3)
        }
        .padding()
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: Page scroll ↔ dock stop

    private func handlePageScroll(minimize: Bool) {
        withAnimation(.snappy(duration: 0.3)) {
            if minimize {
                // Reading the comments beats the page — the large stop never minimizes.
                if detent != .large { detent = .height(Self.peekHeight) }
            } else if isPeek {
                detent = .height(Self.compactHeight)
            }
        }
    }

    /// Right-swipe goes back down the ladder: from the comments, back to the page; from
    /// the card or peek, out of the browser. Simultaneous, so scrolling never waits on it.
    private var rightSwipeBack: some Gesture {
        DragGesture(minimumDistance: 20)
            .onEnded { v in
                guard v.translation.width > 60, abs(v.translation.width) > abs(v.translation.height) else { return }
                if detent == .large {
                    withAnimation(.snappy(duration: 0.3)) { detent = .height(Self.compactHeight) }
                } else {
                    dismiss()
                }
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
    }
}
