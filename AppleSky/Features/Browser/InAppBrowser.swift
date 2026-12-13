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

    /// Let the last line scroll clear of the floating controls without resizing
    /// the page when the source post folds away. WebKit adds the device safe area.
    func reserveBottom(_ height: CGFloat) {
        guard let scroll = webView?.scrollView, scroll.contentInset.bottom != height else { return }
        scroll.contentInset.bottom = height
        scroll.verticalScrollIndicatorInsets.bottom = height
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

/// A fixed web view keeps its scroll position as the preview shrinks into the action row.
struct InAppBrowser: View {
    let request: BrowserRequest

    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @State private var model = WebViewModel()
    @State private var minimized: Bool
    @State private var showingThread = false
    @State private var actions = Router()
    @GestureState(resetTransaction: Transaction(animation: .snappy(duration: 0.22))) private var pullOffset: CGFloat = 0

    init(request: BrowserRequest) {
        self.request = request
        _minimized = State(initialValue: BrowserDock.startsMinimized(request.post))
    }

    var body: some View {
        ZStack(alignment: .top) {
            WebView(url: request.url, model: model)
                .ignoresSafeArea(.container, edges: .bottom)
            if model.isLoading {
                ProgressView(value: max(model.progress, 0.02))
                    .progressViewStyle(.linear)
                    .tint(Color.accentColor)
                    .frame(height: 2)
            }
        }
        .overlay(alignment: .bottom) {
            BrowserBottomBar {
                controls
            } content: {
                dock
                    .simultaneousGesture(dockDrag)
                    .modifier(PostPresentations())
                    .environment(actions)
            }
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { model.reserveBottom($0) }
            .offset(y: pullOffset)
        }
        .animation(.snappy(duration: 0.24), value: minimized)
        .sheet(isPresented: $showingThread) {
            if let post = request.post {
                NavigationStack {
                    PresentedThread(post: post, browserDocked: true)
                        .toolbar(.hidden, for: .navigationBar)
                }
                .safeAreaPadding(.top, 20)
                .presentationDetents([.large])
                .presentationDragIndicator(.visible)
                .presentationBackground(Color.canvas)
                .simultaneousGesture(DragGesture(minimumDistance: 20).onEnded { value in
                    let t = value.translation
                    if t.width > 60 && t.width > abs(t.height) { showingThread = false }
                })
            }
        }
        .onAppear {
            let reply = BrowserDock.startsMinimized(request.post)
            model.onPageScroll = { [minimized = $minimized] down in
                if down || !reply { minimized.wrappedValue = down }
            }
        }
        .onDisappear { model.onPageScroll = nil }
    }

    private var dock: some View {
        VStack(spacing: 0) {
            Button(action: expand) {
                Capsule()
                    .fill(.secondary.opacity(0.32))
                    .frame(width: 40, height: 4)
                    .frame(maxWidth: .infinity, minHeight: 20)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("browser-grabber")
            .accessibilityLabel(request.post == nil ? "Show link" : "Show post and comments")

            if let post = request.post {
                if !minimized {
                    postPreview(post)
                }
                PostActionCluster(post: post, onReply: expand, browserDock: true)
                    .padding(.horizontal, 8)
                    .padding(.bottom, 4)
            } else {
                Button(action: { minimized.toggle() }) {
                    Label(minimized ? (request.url.host() ?? "Show link") : request.url.absoluteString,
                          systemImage: "link")
                        .font(.subheadline)
                        .lineLimit(minimized ? 1 : 3)
                        .padding(.horizontal, 16)
                        .frame(maxWidth: .infinity, minHeight: BrowserDock.minimumActionHeight)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .padding(.bottom, 4)
            }
        }
        .contentShape(Rectangle())
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("browser-dock")
    }

    private func postPreview(_ post: PostView) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                AvatarView(url: post.author.avatar, size: 32)
                VStack(alignment: .leading, spacing: 1) {
                    AuthorNameView(author: post.author, font: .subheadline.weight(.semibold))
                    Text("@\(post.author.handle)").font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer()
                Image(systemName: "chevron.up").font(.footnote.weight(.semibold)).foregroundStyle(.secondary)
            }
            if !post.text.isEmpty && verticalSizeClass != .compact {
                Text(post.text).font(.subheadline).lineLimit(2)
            }
        }
        .padding(.horizontal, 16)
        .padding(.bottom, 4)
        .contentShape(Rectangle())
        .onTapGesture(perform: expand)
        .accessibilityAction(named: "Open comments", expand)
    }

    private func expand() {
        if request.post != nil { showingThread = true }
        else { minimized = false }
    }

    private var dockDrag: some Gesture {
        DragGesture(minimumDistance: 12)
            .updating($pullOffset) { value, offset, _ in
                let t = value.translation
                if abs(t.height) > abs(t.width) { offset = min(32, max(-16, t.height * 0.3)) }
            }
            .onEnded { value in
                switch BrowserDock.pull(translation: value.translation, minimized: minimized,
                                        hasPost: request.post != nil) {
                case .preview: minimized = false
                case .thread: expand()
                case .minimize: minimized = true
                case .close: dismiss()
                case .none: break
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
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("browser-controls")
    }
}
