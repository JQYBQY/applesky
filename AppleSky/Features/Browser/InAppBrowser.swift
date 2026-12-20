import SwiftUI
import WebKit

/// A link opened from a post, remembered together with the post that shared it.
struct BrowserRequest: Identifiable, Hashable {
    let url: URL
    let post: PostView?
    var id: String { url.absoluteString + (post?.uri ?? "") }

    /// The capsule and all three page actions must agree, including after
    /// redirects, in-page navigation and Back. Ignore WebKit placeholder URLs.
    func pageURL(_ current: URL?) -> URL {
        guard let current, let scheme = current.scheme?.lowercased(),
              scheme == "https" || scheme == "http",
              let host = current.host(), !host.isEmpty else { return url }
        return current
    }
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
    var currentURL: URL?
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

    // An inset only adds scrollable space. Fixed footers and 100vh sites
    // need the actual WebKit viewport to stop above the controls.
    var dockHeight = BrowserDock.restingHeight(controls: 44, actions: BrowserDock.minimumActionHeight + 4,
                                               preview: 0, minimized: true)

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
                    Task { @MainActor in model.currentURL = web.url }
                },
                // The page's own scroll view is what decides whether the docked post
                // minimizes — reading the page and keeping the post a thumb-pull away.
                web.scrollView.observe(\.contentOffset, options: [.new]) { [model] _, change in
                    // Avoid a main-actor task for every frame of a long scroll.
                    guard let y = change.newValue?.y, y <= 8 || y > 48 else { return }
                    MainActor.assumeIsolated {
                        guard let scroll = model.webView?.scrollView,
                              scroll.isTracking || scroll.isDragging || scroll.isDecelerating else { return }
                        model.scrolled(toOffset: y)
                    }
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
            // New-window links have no destination WKWebView. Keep the same
            // browser and its Back history instead of dropping the tap.
            if navigationAction.targetFrame == nil, navigationAction.navigationType == .linkActivated {
                webView.load(navigationAction.request)
                return .cancel
            }
            return .allow
        }
    }
}

/// The page and the resting dock occupy separate parts of the safe area.
struct InAppBrowser: View {
    let request: BrowserRequest

    @State private var model = WebViewModel()
    @State private var minimized: Bool
    @State private var manuallyMinimized = false

    init(request: BrowserRequest) {
        self.request = request
        _minimized = State(initialValue: BrowserDock.startsMinimized(request.post))
    }

    var body: some View {
        ZStack(alignment: .top) {
            WebView(url: request.url, model: model)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .clipped()
                .padding(.bottom, model.dockHeight)
                .transaction { $0.animation = nil }

            if model.isLoading {
                ProgressView(value: max(model.progress, 0.02))
                    .progressViewStyle(.linear)
                    .tint(Color.accentColor)
                    .frame(height: 2)
            }
        }
        .background(Color.canvas.ignoresSafeArea())
        .overlay {
            BrowserDrawer(request: request, minimized: Binding(
                get: { minimized },
                set: { minimized = $0; manuallyMinimized = $0 }
            ), model: model)
        }
        .onAppear {
            let reply = BrowserDock.startsMinimized(request.post)
            model.onPageScroll = { [minimized = $minimized, manual = $manuallyMinimized] down in
                if down || (!reply && !manual.wrappedValue) {
                    withAnimation(.snappy(duration: 0.24)) { minimized.wrappedValue = down }
                }
            }
        }
        .onDisappear { model.onPageScroll = nil }
    }
}

/// The dock grows from the bottom. The page never moves during a pull and
/// WebKit sees only the resting height, never the per-frame drag distance.
private struct BrowserDrawer: View {
    let request: BrowserRequest
    @Binding var minimized: Bool
    let model: WebViewModel

    @Environment(\.dismiss) private var dismiss
    @Environment(Router.self) private var parent
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @State private var actions = Router()
    @State private var scroll = BrowserThreadScroll()
    @State private var showingThread = false
    @State private var mounted = false
    @State private var pull: CGFloat?
    @State private var showingOptions = false
    @State private var offlineMessage: String?
    @State private var sharePage: BrowserShare?
    @State private var headerHeight: CGFloat = 0
    @State private var actionHeight: CGFloat = BrowserDock.minimumActionHeight + 4
    @State private var controlsHeight: CGFloat = 44
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var restingHeight: CGFloat {
        BrowserDock.restingHeight(controls: controlsHeight, actions: actionHeight,
                                  preview: headerHeight, minimized: minimized)
    }

    var body: some View {
        GeometryReader { geo in
            let travel = BrowserDock.Travel(actions: actionHeight, preview: actionHeight + headerHeight,
                                            full: max(actionHeight, geo.size.height - BrowserDock.handleHeight))
            let height = travel.height(pull: request.post == nil ? 0 : (pull ?? 0),
                                       expanded: showingThread, minimized: minimized)
            if showingOptions {
                Color.clear.contentShape(Rectangle())
                    .onTapGesture { showingOptions = false }
                    .accessibilityHidden(true)
            }
            BrowserBottomBar {
                controls
                    .allowsHitTesting(!showingThread && pull == nil)
                    .accessibilityHidden(showingThread)
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { controlsHeight = $0 }
            } content: {
                VStack(spacing: 0) {
                    grabber
                    viewport(height: height, full: travel.full)
                }
                .contentShape(Rectangle())
                .gesture(BrowserDrawerPan(scroll: scroll, expanded: showingThread, handle: pan))
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("browser-dock")
            }
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
            .clipped()
            .background(alignment: .bottom) {
                Rectangle().fill(.background).frame(height: 1).ignoresSafeArea(edges: .bottom)
            }
            .overlay(alignment: .bottom) {
                if showingOptions && !showingThread {
                    pageOptions(request.pageURL(model.currentURL))
                        .padding(.horizontal, 12)
                        .padding(.bottom, restingHeight + 8)
                        .transition(.identity)
                }
            }
        }
        .alert("Offline reading", isPresented: Binding(get: { offlineMessage != nil }, set: { if !$0 { offlineMessage = nil } })) {
            Button("OK") {}
        } message: { Text(offlineMessage ?? "") }
        .sheet(item: $sharePage) { $0 }
        .onChange(of: actions.homePath.last) { _, destination in
            guard let destination else { return }
            dismiss()
            parent.push(destination)
        }
        .onChange(of: minimized) { showingOptions = false }
        .onChange(of: model.currentURL) { showingOptions = false }
        .onChange(of: restingHeight, initial: true) { _, height in model.dockHeight = height }
    }

    /// Move the top edge and reveal the fixed-size thread beneath it. Resizing
    /// the thread on each frame would put its composer over the moving post.
    private func viewport(height: CGFloat, full: CGFloat) -> some View {
        let reading = showingThread && pull == nil
        return Color.clear
            .frame(height: height)
            .overlay(alignment: .top) {
                if let post = request.post {
                    postPreview(post)
                        .fixedSize(horizontal: false, vertical: true)
                        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { headerHeight = $0 }
                        .accessibilityHidden(minimized || mounted)
                        .allowsHitTesting(!minimized && !mounted && pull == nil)
                    if mounted {
                        NavigationStack {
                            PresentedThread(post: post, browserScroll: scroll, drawerMoving: !reading)
                                .toolbar(.hidden, for: .navigationBar)
                        }
                        .frame(height: full)
                        .background(.background)
                        .accessibilityHidden(!showingThread)
                        .allowsHitTesting(showingThread)
                        .transition(.identity)
                    }
                }
            }
            .overlay(alignment: .bottom) {
                actionRow
                    .fixedSize(horizontal: false, vertical: true)
                    .background(.background)
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { actionHeight = $0 }
                    .modifier(PostPresentations())
                    .environment(actions)
                    .offset(y: reading ? actionHeight : 0)
                    .allowsHitTesting(!showingThread && pull == nil)
                    .accessibilityHidden(showingThread)
            }
            .clipped()
    }

    private var grabber: some View {
        let label: String = showingThread ? "Collapse comments" :
            (request.post == nil ? "Show link" : "Show post and comments")
        return Button {
            if showingThread { collapse() } else { expand() }
        } label: {
            Capsule()
                .fill(.secondary.opacity(0.32))
                .frame(width: 40, height: 4)
                .frame(maxWidth: .infinity, minHeight: BrowserDock.handleHeight)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("browser-grabber")
        .accessibilityLabel(Text(label))
    }

    private var actionRow: some View {
        VStack(spacing: 0) {
            if let post = request.post {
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
                WatchButton(post: post)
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
        settle(request.post == nil ? .preview : .thread)
    }

    private func collapse() {
        settle(minimized ? .minimize : .preview)
    }

    private func pan(_ event: BrowserDrawerPan.Event) {
        switch event {
        case .moved(let distance):
            showingOptions = false
            pull = distance
            if request.post != nil && distance < -(minimized ? headerHeight : 0) { mounted = true }
        case .released(let distance, let velocity):
            settle(BrowserDock.landing(pull: distance, velocity: velocity, expanded: showingThread,
                                       minimized: minimized, hasPost: request.post != nil))
        case .back:
            if showingThread { collapse() } else { dismiss() }
        }
    }

    private func settle(_ landing: BrowserDock.Landing) {
        showingOptions = false
        if landing == .thread { mounted = true }
        // Change the destination and clear the drag in the same transaction.
        // A gesture-state reset must never send the drawer back to its origin first.
        withAnimation(reduceMotion ? nil : .snappy(duration: 0.26, extraBounce: 0), completionCriteria: .removed) {
            pull = nil
            switch landing {
            case .stay: break
            case .thread: showingThread = true
            case .preview, .minimize:
                minimized = landing == .minimize
                showingThread = false
            }
        } completion: {
            guard !showingThread, pull == nil else { return }
            mounted = false
            scroll.offset = 0
        }
    }

    // MARK: Floating controls (close · domain + menu · reload)

    private var controls: some View {
        let page = request.pageURL(model.currentURL)
        return HStack(spacing: 4) {
            Button {
                dismiss()
            } label: {
                Image(systemName: "xmark")
                    .font(.body.weight(.semibold))
                    .frame(width: 38, height: 38)
                    .background(.ultraThinMaterial, in: Circle())
            }
            .accessibilityLabel("Close browser")

            if model.canGoBack {
                Button {
                    showingOptions = false
                    model.goBack()
                } label: {
                    Image(systemName: "chevron.left").font(.body.weight(.semibold))
                        .frame(width: 38, height: 38)
                        .background(.ultraThinMaterial, in: Circle())
                }
                .accessibilityLabel("Back")
            }

            Spacer(minLength: 0)

            Button {
                showingOptions.toggle()
            } label: {
                HStack(spacing: 10) {
                    Text(verbatim: page.host() ?? "Page")
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Image(systemName: "ellipsis")
                        .rotationEffect(.degrees(90))
                        .font(.footnote.weight(.semibold))
                }
                .padding(.horizontal, 16)
                .frame(minHeight: 44)
                .background(.ultraThinMaterial, in: Capsule())
                .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Page options")
            .accessibilityHint(showingOptions ? "Close page options" : "Show page options")
            .accessibilityValue(page.host() ?? "")

            Spacer(minLength: 0)

            if model.canGoBack {
                Color.clear.frame(width: 38, height: 38).allowsHitTesting(false)
            }
            Button {
                showingOptions = false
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

    // An overlay leaves the domain button in place and tappable, even when
    // WebKit has redirected or the source post is folded down to one row.
    private func pageOptions(_ page: URL) -> some View {
        let rows = VStack(spacing: 0) {
            pageAction("Share", icon: "SharePlane") { sharePage = BrowserShare(url: page) }
            pageAction("Open in browser", icon: "globe") { UIApplication.shared.open(page) }
            pageAction("Save text offline", icon: "arrow.down.circle") {
                guard let web = model.webView else { return }
                let owner = Notebook.shared.owner
                let title = web.title ?? page.host ?? "Article"
                Task {
                    do {
                        let text = try await web.evaluateJavaScript("document.body.innerText") as? String ?? ""
                        guard web.url == page, owner == Notebook.shared.owner else { return }
                        try await LibraryDownloads.article(url: page, title: title, text: text, owner: owner)
                        offlineMessage = "Saved page text in Private library → Downloads."
                    } catch { offlineMessage = "Couldn’t save the page text. Try again after the page finishes loading." }
                }
            }
            pageAction("Copy link", icon: "doc.on.doc") { UIPasteboard.general.url = page }
        }
        .padding(.vertical, 8)
        .fixedSize(horizontal: false, vertical: true)
        return ViewThatFits(in: .vertical) {
            rows
            ScrollView { rows }
        }
        .frame(maxWidth: 260)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 26, style: .continuous))
        .clipShape(RoundedRectangle(cornerRadius: 26, style: .continuous))
        .shadow(color: .black.opacity(0.16), radius: 14, y: 4)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("browser-page-options")
        .accessibilityAction(.escape) { showingOptions = false }
    }

    private func pageAction(_ title: String, icon: String, action: @escaping () -> Void) -> some View {
        Button {
            showingOptions = false
            action()
        } label: {
            Label { Text(title) } icon: { Image.actionIcon(icon) }
                .padding(.horizontal, 22)
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

private struct BrowserShare: Identifiable, UIViewControllerRepresentable {
    let url: URL
    nonisolated var id: URL { url }

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: [url], applicationActivities: nil)
    }

    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}
