import SwiftUI

/// Frames for post cards, kept alive independently of lazy cells so the Instagram-style
/// zoom can dismiss even after the masonry has recycled the original card.
@MainActor
@Observable
final class PostZoomAnchors {
    static let shared = PostZoomAnchors()

    private static let frameCap = 80

    /// Latest known frame in global (screen) coordinates.
    private(set) var frames: [String: CGRect] = [:]
    private var frameOrder: [String] = []
    /// Posts currently on a navigation path (or still finishing their dismiss zoom).
    private(set) var pinned: Set<String> = []
    private var unpinTasks: [String: Task<Void, Never>] = [:]

    /// Invisible sources the zoom transition actually uses.
    var activeAnchors: [(uri: String, frame: CGRect)] {
        pinned.compactMap { uri in
            guard let frame = frames[uri], frame.width > 1, frame.height > 1 else { return nil }
            return (uri, frame)
        }
    }

    func report(_ uri: String, frame: CGRect) {
        guard frame.width > 1, frame.height > 1, frame.width.isFinite, frame.height.isFinite else { return }
        if frames[uri] == nil { frameOrder.append(uri) }
        frames[uri] = frame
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
            frames.removeValue(forKey: uri)
            frameOrder.removeAll { $0 == uri }
        }
    }

    private static func postURIs(in path: [Destination]) -> Set<String> {
        Set(path.compactMap { destination in
            if case .post(let uri, _) = destination { return uri }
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
    var root: Root
    @Namespace private var zoom
    @State private var anchors = PostZoomAnchors.shared

    init(path: Binding<[Destination]>, @ViewBuilder root: () -> Root) {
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
                        .postZoomIfNeeded(destination)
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
    /// Reports this card's global frame for zoom. The matched source itself is on the stack root.
    func postZoomSource(_ uri: String) -> some View {
        modifier(PostZoomReporter(uri: uri))
    }

    /// Zoom only when we have a persistent source frame — deep links keep the normal push.
    func postZoomIfNeeded(_ destination: Destination) -> some View {
        modifier(PostZoomIfPost(destination: destination))
    }
}

private struct PostZoomReporter: ViewModifier {
    let uri: String
    private var anchors = PostZoomAnchors.shared

    func body(content: Content) -> some View {
        content.onGeometryChange(for: CGRect.self) { proxy in
            proxy.frame(in: .global)
        } action: { frame in
            anchors.report(uri, frame: frame)
        }
    }
}

private struct PostZoomIfPost: ViewModifier {
    let destination: Destination
    @Environment(\.zoomNamespace) private var zoom
    private var anchors = PostZoomAnchors.shared

    func body(content: Content) -> some View {
        if case .post(let uri, _) = destination, let zoom, anchors.hasFrame(for: uri) {
            content.navigationTransition(.zoom(sourceID: uri, in: zoom))
        } else {
            content
        }
    }
}
