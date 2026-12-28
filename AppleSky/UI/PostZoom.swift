import SwiftUI
import UIKit

/// Frames for post cards, kept alive independently of lazy cells so the Instagram-style
/// zoom can dismiss even after the masonry has recycled the original card.
@MainActor
@Observable
final class PostZoomAnchors {
    static let shared = PostZoomAnchors()

    private static let frameCap = 80

    /// Only a pinned source needs to redraw the stack.
    @ObservationIgnored private(set) var frames: [String: CGRect] = [:]
    @ObservationIgnored private var frameOrder: [String] = []
    @ObservationIgnored var cardSources: [String: UUID] = [:]
    @ObservationIgnored private(set) var returns: [String: PostReturnSource] = [:]
    @ObservationIgnored private var returnOrder: [String] = []

    func captureReturn(_ uri: String, card: UIView, gridLiked: Bool?) {
        returnOrder.removeAll { $0 == uri }
        returns[uri] = PostReturnSource(card: card, gridLiked: gridLiked)
        if returns[uri] != nil { returnOrder.append(uri) }
        if returnOrder.count > 2 { returns[returnOrder.removeFirst()] = nil }
    }

    private var pinnedFrameRevision = 0
    /// Posts currently on a navigation path (or still finishing their dismiss zoom).
    private(set) var pinned: Set<String> = []
    private var unpinTasks: [String: Task<Void, Never>] = [:]

    /// Invisible sources the zoom transition actually uses.
    var activeAnchors: [(uri: String, frame: CGRect)] {
        _ = pinnedFrameRevision
        return pinned.compactMap { uri in
            guard let frame = frames[uri], frame.width > 1, frame.height > 1 else { return nil }
            return (uri, frame)
        }
    }

    func report(_ uri: String, frame: CGRect) {
        guard frame.width > 1, frame.height > 1, frame.width.isFinite, frame.height.isFinite else { return }
        guard frames[uri] != frame else { return }
        if frames[uri] == nil { frameOrder.append(uri) }
        frames[uri] = frame
        if pinned.contains(uri) { pinnedFrameRevision &+= 1 }
        while frameOrder.count > Self.frameCap {
            let old = frameOrder.removeFirst()
            if !pinned.contains(old) { frames.removeValue(forKey: old) }
        }
    }

    /// Call before pushing a post opened from a card, so the source is already mounted.
    func pin(_ uri: String) {
        unpinTasks[uri]?.cancel()
        unpinTasks[uri] = nil
        pinned.insert(uri)
    }

    /// Keeps sources for every post on the path. After a pop, holds the source briefly so
    /// the dismiss zoom still has somewhere to land.
    func sync(path: [Destination]) {
        let onPath = Self.postURIs(in: path)
        for uri in onPath {
            pin(uri)
        }
        for uri in pinned.subtracting(onPath) {
            scheduleUnpin(uri)
        }
    }

    func hasFrame(for uri: String) -> Bool {
        guard let frame = frames[uri] else { return false }
        return frame.width > 1 && frame.height > 1
    }

    private func scheduleUnpin(_ uri: String) {
        unpinTasks[uri]?.cancel()
        unpinTasks[uri] = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(500))
            guard !Task.isCancelled else { return }
            pinned.remove(uri)
            unpinTasks[uri] = nil
            // Drop the frame once nothing needs it — otherwise pinned→unpinned entries
            // linger in `frames` after falling out of the LRU window.
            cardSources[uri] = nil
            returns[uri] = nil
            returnOrder.removeAll { $0 == uri }
            frames.removeValue(forKey: uri)
            frameOrder.removeAll { $0 == uri }
        }
    }

    private static func postURIs(in path: [Destination]) -> Set<String> {
        Set(path.compactMap { destination in
            if case .post(let uri) = destination { return uri }
            return nil
        })
    }
}

private struct ZoomNamespaceKey: EnvironmentKey {
    static let defaultValue: Namespace.ID? = nil
}

extension EnvironmentValues {
    var zoomNamespace: Namespace.ID? {
        get { self[ZoomNamespaceKey.self] }
        set { self[ZoomNamespaceKey.self] = newValue }
    }
}

/// Navigation stack whose root keeps zoom sources for open posts — not the lazy cells.
struct ZoomNavigationStack<Root: View>: View {
    @Binding var path: [Destination]
    let rootItem: SidebarItem
    var root: Root
    @Namespace private var zoom
    @State private var anchors = PostZoomAnchors.shared

    init(path: Binding<[Destination]>, rootItem: SidebarItem, @ViewBuilder root: () -> Root) {
        self.rootItem = rootItem
        self._path = path
        self.root = root()
    }

    var body: some View {
        NavigationStack(path: $path) {
            root
                // Sources sit on the root, which stays under every pushed post — so a
                // recycled masonry cell can't take the matched source with it.
                .overlay { anchorLayer }
                .environment(\.zoomNamespace, zoom)
                .navigationDestination(for: Destination.self) { destination in
                    DestinationView(destination: destination)
                        .environment(\.zoomNamespace, zoom)
                        .modifier(PostZoomIfPost(destination: destination, rootItem: rootItem, zoom: zoom, path: $path))
                }
        }
        .modifier(ProfileSlideLayer(path: path))
        .onAppear { anchors.sync(path: path) }
        .onChange(of: path) { _, new in anchors.sync(path: new) }
    }

    @ViewBuilder
    private var anchorLayer: some View {
        GeometryReader { geo in
            let origin = geo.frame(in: .global).origin
            ForEach(anchors.activeAnchors, id: \.uri) { item in
                let local = CGRect(
                    x: item.frame.minX - origin.x,
                    y: item.frame.minY - origin.y,
                    width: item.frame.width,
                    height: item.frame.height
                )
                Color.clear
                    .frame(width: local.width, height: local.height)
                    .matchedTransitionSource(id: item.uri, in: zoom) { source in
                        source.clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                    }
                    .position(x: local.midX, y: local.midY)
                    .accessibilityHidden(true)
                    .allowsHitTesting(false)
            }
        }
        .allowsHitTesting(false)
    }
}

extension View {
    @ViewBuilder func postZoomSource(_ source: PostZoomFrame, gridLiked: Bool? = nil) -> some View {
        let probe = PostZoomProbe(source: source, liked: gridLiked == true)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .allowsHitTesting(false)
        if gridLiked != nil {
            // Keep the stroke on the existing probe so it can be excluded from the snapshot.
            overlay { probe }
        } else {
            background { probe }
        }
    }
}

/// Sample the tapped card once, just before navigation pins its frame.
/// This also disambiguates a post shown more than once in the same feed.
@MainActor
final class PostZoomFrame {
    let cardID = UUID()
    weak var view: UIView?

    /// Only grid cards use a direct matched source and a like outline.
    func capture(_ uri: String, gridLiked: Bool? = nil) {
        PostZoomAnchors.shared.cardSources[uri] = gridLiked != nil ? cardID : nil
        guard let view, let window = view.window else { return }
        PostZoomAnchors.shared.captureReturn(uri, card: view, gridLiked: gridLiked)
        PostZoomAnchors.shared.report(uri, frame: view.convert(view.bounds, to: window))
    }
}

private struct PostZoomProbe: UIViewRepresentable {
    let source: PostZoomFrame
    let liked: Bool
    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        view.isUserInteractionEnabled = false
        source.view = view
        return view
    }
    func updateUIView(_ view: UIView, context: Context) {
        source.view = view
        if liked {
            GridLikeOutline.style(view.layer, traits: view.traitCollection)
        } else if view.layer.borderWidth != 0 {
            view.layer.borderWidth = 0
        }
    }
}

/// System zoom handles fallback entry and Back. Card drags use a disposable preview.
/// Never transform the navigation controller, which also contains the Home pager.
private struct PostZoomIfPost: ViewModifier {
    let destination: Destination
    let rootItem: SidebarItem
    let zoom: Namespace.ID
    @Binding var path: [Destination]

    private func returnGesture(_ uri: String) -> some View {
        PostReturnGesture(uri: uri) {
            guard path.last == destination else { return }
            path.removeLast()
        }
        .frame(width: 0, height: 0)
        .allowsHitTesting(false)
    }

    private var anchors: PostZoomAnchors { .shared }

    func body(content: Content) -> some View {
        if case .post(let uri) = destination, let id = anchors.cardSources[uri] {
            content.background { returnGesture(uri) }
                .navigationTransition(.zoom(sourceID: id, in: zoom))
        } else if case .post(let uri) = destination, anchors.hasFrame(for: uri) {
            content.background { returnGesture(uri) }
                .navigationTransition(.zoom(sourceID: uri, in: zoom))
        } else {
            content.background {
                if rootItem.hidesStackBar {
                    PopBarObserver().frame(width: 0, height: 0).allowsHitTesting(false)
                }
            }
        }
    }
}

extension SidebarItem {
    // Home (including its other panes) and Search supply their own controls.
    var hidesStackBar: Bool { self == .home || self == .search }
}

/// On an interactive pop to a hidden bar, UIKit can drop the outgoing bar's
/// leading margin before the page has moved, then add it back on cancellation.
/// Keep the last rendered bar in the outgoing page's coordinates for this one
/// transition. Both native pop gestures and the navigation stack stay in charge.
private struct PopBarObserver: UIViewControllerRepresentable {
    func makeUIViewController(context: Context) -> Observer { Observer() }
    func updateUIViewController(_ controller: Observer, context: Context) {}

    final class Observer: UIViewController {
        private weak var stack: UINavigationController?
        private weak var page: UIViewController?

        override func viewDidAppear(_ animated: Bool) {
            super.viewDidAppear(animated)
            page = view.pushedController
            stack = page?.navigationController
        }

        override func viewWillDisappear(_ animated: Bool) {
            super.viewWillDisappear(animated)
            guard let stack, let page, let transition = stack.transitionCoordinator,
                  transition.initiallyInteractive,
                  transition.viewController(forKey: .from) === page,
                  let target = transition.viewController(forKey: .to),
                  target === stack.viewControllers.first,
                  let outgoing = page.viewIfLoaded else { return }

            let bar = stack.navigationBar
            guard let window = outgoing.window, bar.window === window,
                  !bar.isHidden, bar.alpha > 0, bar.mask == nil, bar.layer.mask == nil else { return }
            let region = bar.convert(bar.bounds, to: stack.view)
            guard stack.view.bounds.contains(region), !region.isEmpty,
                  let image = stack.view.resizableSnapshotView(from: region, afterScreenUpdates: false,
                                                               withCapInsets: .zero) else { return }
            let frame = stack.view.convert(region, to: outgoing)
            let cover = PopBarCover(bar: bar, page: outgoing, snapshot: image, frame: frame)
            // A cancelled gesture returns to the same live controls. Clean up at
            // the end of the settling animation, not when the finger lifts.
            if !transition.animate(alongsideTransition: nil, completion: { _ in cover.finish() }) {
                cover.finish()
            }
        }
    }
}

@MainActor
final class PopBarCover {
    private weak var bar: UIView?
    private let mask = UIView(frame: .zero)
    private let snapshot: UIView

    init(bar: UIView, page: UIView, snapshot: UIView, frame: CGRect) {
        self.bar = bar
        self.snapshot = snapshot
        UIView.performWithoutAnimation {
            snapshot.frame = frame
            snapshot.isUserInteractionEnabled = false
            snapshot.accessibilityElementsHidden = true
            page.addSubview(snapshot)
            bar.mask = mask
        }
    }

    func finish() {
        UIView.performWithoutAnimation {
            if bar?.mask === mask { bar?.mask = nil }
            snapshot.removeFromSuperview()
        }
    }
}
