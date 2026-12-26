import SwiftUI
import UIKit

/// Mounted only while open. The panel itself is the only view over the page,
/// so a drag outside it starts on the real list, pager or web view.
struct ScrollingMenu<Actions: View, Label: View>: View {
    var width: CGFloat = 256
    @ViewBuilder let content: () -> Actions
    @ViewBuilder let label: () -> Label
    @State private var expanded = false

    var body: some View {
        Button { expanded.toggle() } label: { label() }
            .buttonStyle(.plain)
            .background {
                if expanded {
                    MenuAnchor(width: width, close: { expanded = false }, actions: content())
                        .allowsHitTesting(false)
                        .onReceive(NotificationCenter.default.publisher(for: UIApplication.willResignActiveNotification)) { _ in expanded = false }
                        .onDisappear { expanded = false }
                }
            }
    }
}

extension EnvironmentValues {
    @Entry var inScrollingMenu = false
}

/// The same actions are also used in long-press context menus.
struct ActionSubmenu<Actions: View, Label: View>: View {
    @ViewBuilder let content: () -> Actions
    @ViewBuilder let label: () -> Label
    @Environment(\.inScrollingMenu) private var inline
    @State private var expanded = false

    var body: some View {
        if inline {
            Button { expanded.toggle() } label: {
                HStack {
                    label()
                    Spacer(minLength: 4)
                    Image(systemName: expanded ? "chevron.up" : "chevron.down")
                        .font(.caption).foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            if expanded {
                VStack(spacing: 0) { content() }
                    .padding(.leading, 12)
                    .overlay(alignment: .leading) { Divider() }
            }
        } else {
            Menu(content: content, label: label)
        }
    }
}

extension ActionSubmenu where Label == SwiftUI.Label<Text, Image> {
    init(_ title: String, systemImage: String, @ViewBuilder content: @escaping () -> Actions) {
        self.init(content: content) { SwiftUI.Label(title, systemImage: systemImage) }
    }
}

extension ActionSubmenu where Label == Text {
    init(_ title: String, @ViewBuilder content: @escaping () -> Actions) {
        self.init(content: content) { Text(title) }
    }
}

private struct MenuActionStyle: PrimitiveButtonStyle {
    let close: () -> Void

    func makeBody(configuration: Configuration) -> some View {
        Button(role: configuration.role) {
            configuration.trigger()
            close()
        } label: {
            configuration.label
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                .contentShape(Rectangle())
                .foregroundStyle(configuration.role == .destructive ? Color.red : Color.primary)
        }
        .buttonStyle(.plain)
    }
}

struct MenuPlacement {
    let frame: CGRect
    let above: Bool

    init(anchor: CGRect, safe: CGRect, width: CGFloat) {
        let space = safe.insetBy(dx: 10, dy: 8)
        let width = min(width, max(0, space.width))
        let left = min(max(space.minX, anchor.maxX - width), space.maxX - width)
        above = anchor.midY > space.midY
        let top = above ? space.minY : anchor.maxY + 6
        let bottom = above ? anchor.minY - 6 : space.maxY
        frame = CGRect(x: left, y: top, width: width, height: max(0, bottom - top))
    }
}

private struct MenuAnchor<Actions: View>: UIViewRepresentable {
    let width: CGFloat
    let close: () -> Void
    let actions: Actions

    func makeUIView(context: Context) -> MenuSource { MenuSource() }

    func updateUIView(_ view: MenuSource, context: Context) {
        let panel = VStack(alignment: .leading, spacing: 0) { actions }
            .font(.body)
            .foregroundStyle(.primary)
            .labelStyle(.titleAndIcon)
            .buttonStyle(MenuActionStyle(close: close))
            .padding(.horizontal, 16)
            .padding(.vertical, 7)
            .fixedSize(horizontal: false, vertical: true)
            .environment(\.inScrollingMenu, true)
            .environment(\.self, context.environment)
            .accessibilityAction(.escape, close)
        view.configure(content: AnyView(panel), width: width, close: close)
    }

    static func dismantleUIView(_ view: MenuSource, coordinator: ()) { view.removePanel() }
}

final class MenuSource: UIView {
    private var host: UIHostingController<AnyView>?
    private var panel: UIScrollView?
    private var observer = OutsideMenuGesture()
    private var width: CGFloat = 0
    private var content: AnyView?
    private var widthForPanel: CGFloat = 0
    private var origin: CGRect?
    private var close: (() -> Void)?

    func configure(content: AnyView, width: CGFloat, close: @escaping () -> Void) {
        self.close = close
        self.width = width
        self.content = content
        if let host { host.rootView = AnyView(content.frame(width: widthForPanel)) }
        setNeedsLayout()
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window == nil { removePanel() }
        else { setNeedsLayout() }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard let window, let content, let close, !bounds.isEmpty else { return }
        let anchor = convert(bounds, to: window)
        if let origin {
            if abs(anchor.midY - origin.midY) > 3 || abs(anchor.midX - origin.midX) > 3 {
                DispatchQueue.main.async { close() }
            }
            return
        }
        guard let owner = presentationOwner(in: window), let ownerView = owner.viewIfLoaded else { return }
        var safe = window.safeAreaLayoutGuide.layoutFrame
            .intersection(ownerView.convert(ownerView.bounds, to: window))
        guard !safe.isEmpty else { return }
        let keyboard = window.keyboardLayoutGuide.layoutFrame
        if keyboard.height > window.safeAreaInsets.bottom, keyboard.minY >= anchor.maxY {
            safe.size.height = min(safe.height, keyboard.minY - safe.minY)
        }
        let placement = MenuPlacement(anchor: anchor, safe: safe, width: width)
        let frame = placement.frame
        guard !frame.isEmpty else { return }
        let host = UIHostingController(rootView: AnyView(content.frame(width: frame.width)))
        host.sizingOptions = [.intrinsicContentSize]
        host.safeAreaRegions = []
        host.loadViewIfNeeded()
        guard let rows = host.viewIfLoaded else { return }
        origin = anchor
        widthForPanel = frame.width
        self.host = host
        let panel = UIScrollView()
        panel.backgroundColor = .secondarySystemBackground
        panel.layer.cornerRadius = 20
        panel.layer.cornerCurve = .continuous
        panel.layer.borderWidth = 0.5
        panel.layer.borderColor = UIColor.separator.cgColor
        panel.alwaysBounceVertical = false
        panel.contentInsetAdjustmentBehavior = .never
        panel.translatesAutoresizingMaskIntoConstraints = false
        self.panel = panel
        // UIKit requires a child controller's view to remain in its parent's
        // view hierarchy. The window is only the reference for placement.
        owner.addChild(host)
        ownerView.addSubview(panel)
        rows.backgroundColor = .clear
        rows.setContentCompressionResistancePriority(.required, for: .vertical)
        rows.translatesAutoresizingMaskIntoConstraints = false
        panel.addSubview(rows)
        let fit = panel.heightAnchor.constraint(equalTo: rows.heightAnchor)
        fit.priority = UILayoutPriority(500)
        let guide = panel.contentLayoutGuide
        NSLayoutConstraint.activate([
            panel.leftAnchor.constraint(equalTo: window.leftAnchor, constant: frame.minX),
            panel.widthAnchor.constraint(equalToConstant: frame.width),
            placement.above ? panel.bottomAnchor.constraint(equalTo: window.topAnchor, constant: frame.maxY)
                            : panel.topAnchor.constraint(equalTo: window.topAnchor, constant: frame.minY),
            panel.heightAnchor.constraint(lessThanOrEqualToConstant: frame.height), fit,
            rows.topAnchor.constraint(equalTo: guide.topAnchor), rows.bottomAnchor.constraint(equalTo: guide.bottomAnchor),
            rows.leftAnchor.constraint(equalTo: guide.leftAnchor), rows.rightAnchor.constraint(equalTo: guide.rightAnchor),
            rows.widthAnchor.constraint(equalTo: panel.frameLayoutGuide.widthAnchor)
        ])
        host.didMove(toParent: owner)
        observer.attach(to: window, panel: panel, source: self, close: close)
    }

    private func presentationOwner(in window: UIWindow) -> UIViewController? {
        var responder = next
        while let current = responder, !(current is UIViewController) { responder = current.next }
        guard var owner = responder as? UIViewController,
              let root = owner.viewIfLoaded, root.window === window, isDescendant(of: root) else { return nil }
        // Rise above the scroll view and its clipping, while keeping the menu
        // inside the current presentation (including sheets).
        while let parent = owner.parent, let root = parent.viewIfLoaded,
              root.window === window, isDescendant(of: root) {
            owner = parent
        }
        return owner
    }

    func removePanel() {
        observer.detach()
        host?.willMove(toParent: nil)
        host?.viewIfLoaded?.removeFromSuperview()
        host?.removeFromParent()
        host = nil
        panel?.removeFromSuperview()
        panel = nil
        origin = nil
    }
}

/// Listen only while the menu is visible. Never cancel a page's pan or
/// require its recognizer to wait for ours. The menu can scroll internally.
@MainActor final class OutsideMenuGesture: NSObject, UIGestureRecognizerDelegate {
    private weak var panel: UIView?
    private weak var source: UIView?
    weak var page: UIView?
    private var close: (() -> Void)?
    private lazy var tap = UITapGestureRecognizer(target: self, action: #selector(tapped))
    private lazy var pan = UIPanGestureRecognizer(target: self, action: #selector(dragged))

    func attach(to window: UIWindow, panel: UIView, source: UIView?, close: @escaping () -> Void) {
        self.panel = panel
        self.source = source
        self.close = close
        tap.delegate = self
        pan.delegate = self
        pan.cancelsTouchesInView = false
        pan.allowedScrollTypesMask = .all
        window.addGestureRecognizer(tap)
        window.addGestureRecognizer(pan)
    }

    func detach() {
        tap.view?.removeGestureRecognizer(tap)
        pan.view?.removeGestureRecognizer(pan)
        close = nil
    }

    @objc private func tapped() { close?() }
    @objc private func dragged() { if pan.state == .began { close?() } }

    func gestureRecognizer(_ gesture: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        if let panel, panel.bounds.contains(touch.location(in: panel)) { return false }
        if gesture === tap, let source, source.bounds.contains(touch.location(in: source)) { return false }
        // WebKit can win recognition before the window tap fires. Observe the
        // original touch without competing with links or the page's scroll view.
        if gesture === tap, let page, touch.view?.isDescendant(of: page) == true {
            DispatchQueue.main.async { [weak self] in self?.close?() }
            return false
        }
        return true
    }

    func gestureRecognizer(_ gesture: UIGestureRecognizer,
                           shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
        gesture === pan || other is UIPanGestureRecognizer
    }
}

/// The browser already positions its panel above the moving dock.
struct MenuDismissObserver: UIViewRepresentable {
    let page: UIView?
    let close: () -> Void

    func makeUIView(context: Context) -> Probe { Probe() }
    func updateUIView(_ view: Probe, context: Context) {
        view.observer.page = page
        view.close = close
    }
    static func dismantleUIView(_ view: Probe, coordinator: ()) { view.observer.detach() }

    final class Probe: UIView {
        var close: (() -> Void)?
        let observer = OutsideMenuGesture()
        override func didMoveToWindow() {
            super.didMoveToWindow()
            observer.detach()
            if let window {
                observer.attach(to: window, panel: self, source: nil) { [weak self] in self?.close?() }
            }
        }
    }
}

struct URLShareSheet: Identifiable, UIViewControllerRepresentable {
    let url: URL
    nonisolated var id: URL { url }

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: [url], applicationActivities: nil)
    }

    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}
