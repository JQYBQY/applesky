import SwiftUI
import UIKit

/// Whether read posts are hidden, and how to change that. Only Home's feed has read posts to hide,
/// so other screens leave this control out.
struct ReadPostsControl {
    var hiding: Bool
    var setHiding: (Bool) -> Void
}

/// Hit-test the actual menu so releasing to either side cancels, including in RTL.
enum CardScrubLayout {
    static let modes: [CardViewMode] = [.full, .oneColumn, .artOnly]
    static let rowHeight: CGFloat = 42
    static let padding: CGFloat = 4

    static func mode(at point: CGPoint, in frame: CGRect) -> CardViewMode? {
        let rows = frame.insetBy(dx: padding, dy: padding)
        guard !rows.isEmpty, rows.contains(point) else { return nil }
        let index = Int((point.y - rows.minY) / rowHeight)
        return modes.indices.contains(index) ? modes[index] : nil
    }
}

/// Feed view settings, iOS 26 style: an eye button in the bottom-right corner that morphs open
/// into a Liquid Glass panel. Every choice for each setting is laid out at once with the current
/// one lit, so you go straight to the one you want instead of tapping through a cycle.
///
/// Hold the eye or a card option, then slide up to choose a card layout. On Home, holding the
/// eye and releasing in place still toggles read posts.
struct QuickSettingsPanel: View {
    @Environment(AppSettings.self) private var settings
    let isOpen: Bool
    let toggle: () -> Void
    var readPosts: ReadPostsControl? = nil

    @Namespace private var glass
    /// A moment's confirmation beside the eye after a press and hold.
    @State private var toast: String?
    @State private var toastTask: Task<Void, Never>?
    @GestureState private var cardScrub: CardScrub?

    @State private var menuFrame = CGRect.zero
    @State private var movedDuringHold = false
    // A native Button owns taps. A recognized hold consumes only its own release,
    // including a drag that ends outside the menu.
    @State private var holdConsumed = false

    private enum ScrubAnchor: Equatable { case eye, cards }
    private struct CardScrub {
        let anchor: ScrubAnchor
        let location: CGPoint?
    }

    var body: some View {
        // Glass pieces closer than the container's spacing melt together. The gaps below clear
        // it, so the panel and the eye stand apart but still grow out of one another.
        GlassEffectContainer(spacing: 4) {
            VStack(alignment: .trailing, spacing: 10) {
                if isOpen {
                    panel
                        .glassEffect(.regular, in: .rect(cornerRadius: 24))
                        .glassEffectID("panel", in: glass)
                        .transition(.opacity.combined(with: .scale(scale: 0.94, anchor: .bottomTrailing)))
                }
                HStack(spacing: 10) {
                    if let toast {
                        Text(toast)
                            .font(.footnote.weight(.semibold))
                            .padding(.horizontal, 14)
                            .frame(height: 36)
                            .glassEffect(.regular, in: .capsule)
                            .transition(.opacity)
                    }
                    scrubCards(from: .eye) { eyeButton }
                }
                .zIndex(cardScrub?.anchor == .eye ? 1 : 0)
            }
        }
        .padding(.trailing, 14)
        // Keep hit testing tight to the eye while closed — a lingering panel frame was
        // swallowing the first scroll after dismiss.
        .animation(.snappy(duration: 0.18), value: isOpen)
        .animation(.snappy(duration: 0.18), value: toast)
        .onChange(of: cardScrub?.anchor) { _, current in
            if current == nil {
                movedDuringHold = false
                menuFrame = .zero
                // The Button and the hold can receive touch-up in either order.
                Task { @MainActor in
                    await Task.yield()
                    if cardScrub == nil { holdConsumed = false }
                }
            }
        }
    }

    // MARK: Panel

    private var panel: some View {
        VStack(alignment: .leading, spacing: 10) {
            scrubCards(from: .cards) {
                choices("Layout", options: CardScrubLayout.modes, selected: settings.cardView,
                        label: { $0.label }, short: { $0.shortLabel }, icon: { $0.icon }) {
                    settings.cardView = $0
                }
            }
            .zIndex(cardScrub?.anchor == .cards ? 1 : 0)
            choices("Posts", options: MediaMode.viewOptions, selected: settings.mediaMode,
                    label: { $0.label }, short: { $0.shortLabel }, icon: { $0.icon }) {
                settings.mediaMode = $0
            }
            choices("Content", options: [NsfwPreference.sfw, .blurred, .nsfw], selected: settings.nsfw,
                    label: { $0.label }, short: { $0.label }, icon: { $0.icon }) {
                settings.nsfw = $0
            }
            if let readPosts {
                readPostsButton(readPosts)
            }
        }
        .padding(10)
        // Narrow enough to leave the feed readable behind it.
        .frame(width: 196)
    }

    /// One setting: its name, then every value it can take side by side.
    private func choices<Value: Hashable>(_ name: String, options: [Value], selected: Value,
                                          label: @escaping (Value) -> String,
                                          short: @escaping (Value) -> String,
                                          icon: @escaping (Value) -> String,
                                          choose: @escaping (Value) -> Void) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(name)
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
                .padding(.leading, 4)
                .accessibilityHidden(true)
            HStack(spacing: 4) {
                ForEach(options, id: \.self) { option in
                    choiceButton(scrubbable: Value.self == CardViewMode.self, name: name,
                                 title: label(option), short: short(option),
                                 icon: icon(option), on: option == selected) {
                        choose(option)
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func choiceButton(scrubbable: Bool, name: String, title: String, short: String, icon: String, on: Bool,
                              action: @escaping () -> Void) -> some View {
        let button = Button {
            if !scrubbable || !holdConsumed { action() }
        } label: {
            VStack(spacing: 2) {
                Image(systemName: icon)
                    .font(.system(size: 13, weight: .medium))
                Text(short)
                    .font(.system(size: 10, weight: .semibold))
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
            }
            .frame(maxWidth: .infinity)
            .frame(height: 42)
            .foregroundStyle(on ? AnyShapeStyle(.white) : AnyShapeStyle(.primary))
            .background(on ? AnyShapeStyle(Color.accentColor) : AnyShapeStyle(.quaternary.opacity(0.6)),
                        in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
        .animation(.snappy(duration: 0.15), value: on)
        .accessibilityLabel("\(name): \(title)")
        .accessibilityAddTraits(on ? .isSelected : [])

        if scrubbable {
            button.buttonStyle(.plain).simultaneousGesture(cardHold(from: .cards))
        } else {
            button.buttonStyle(.plain)
        }
    }

    private func readPostsButton(_ control: ReadPostsControl) -> some View {
        Button {
            control.setHiding(!control.hiding)
        } label: {
            Label(control.hiding ? "Show read posts" : "Hide read posts",
                  systemImage: control.hiding ? "eye" : "eye.slash")
                .font(.footnote.weight(.medium))
                .lineLimit(1)
                .minimumScaleFactor(0.8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 10)
                .frame(height: 38)
                .background(.quaternary.opacity(0.6), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(control.hiding ? "Show read posts" : "Hide read posts")
        .accessibilityHint("Pressing and holding the eye button does this too")
    }

    // MARK: Hold and slide

    private func cardHold(from anchor: ScrubAnchor) -> some Gesture {
        LongPressGesture(minimumDuration: 0.4, maximumDistance: 12)
            .sequenced(before: DragGesture(minimumDistance: 0, coordinateSpace: .global))
            .updating($cardScrub) { value, state, _ in
                guard case .second(true, let drag) = value else { return }
                state = CardScrub(anchor: anchor, location: drag?.location)
            }
            .onChanged { value in
                if case .first(true) = value { holdConsumed = false }
                guard case .second(true, let drag) = value else { return }
                holdConsumed = true
                guard let drag else { return }
                if abs(drag.translation.width) >= 12 || abs(drag.translation.height) >= 12 {
                    movedDuringHold = true
                }
            }
            .onEnded { value in
                guard case .second(true, let drag) = value else { return }
                if let mode = drag.flatMap({ CardScrubLayout.mode(at: $0.location, in: menuFrame) }) {
                    if settings.cardView != mode {
                        settings.cardView = mode
                        UISelectionFeedbackGenerator().selectionChanged()
                    }
                } else if anchor == .eye, !movedDuringHold,
                          abs(drag?.translation.width ?? 0) < 12,
                          abs(drag?.translation.height ?? 0) < 12 {
                    holdEye()
                }
            }
    }

    private func scrubCards<Trigger: View>(from anchor: ScrubAnchor,
                                          @ViewBuilder trigger: () -> Trigger) -> some View {
        trigger()
            .overlay(alignment: .topTrailing) {
                if let cardScrub, cardScrub.anchor == anchor {
                    cardScrubMenu(from: anchor, highlighted: cardScrub.location.flatMap {
                        CardScrubLayout.mode(at: $0, in: menuFrame)
                    })
                        .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { menuFrame = $0 }
                        .offset(y: -(CardScrubLayout.rowHeight * CGFloat(CardScrubLayout.modes.count)
                                     + 2 * CardScrubLayout.padding + 8))
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }
    }

    private func cardScrubMenu(from anchor: ScrubAnchor, highlighted: CardViewMode?) -> some View {
        VStack(spacing: 0) {
            ForEach(CardScrubLayout.modes, id: \.self) { mode in
                let focused = mode == highlighted
                Label(mode.label, systemImage: mode.icon)
                    .font(.footnote.weight(.semibold))
                    .lineLimit(1)
                    .padding(.horizontal, 12)
                    .frame(minWidth: anchor == .cards ? 176 : 136, alignment: .leading)
                    .frame(height: CardScrubLayout.rowHeight)
                    .foregroundStyle(focused ? AnyShapeStyle(.white) : AnyShapeStyle(.primary))
                    .background(focused ? AnyShapeStyle(Color.accentColor) : AnyShapeStyle(.clear),
                                in: RoundedRectangle(cornerRadius: 12))
            }
        }
        .padding(CardScrubLayout.padding)
        .fixedSize()
        .glassEffect(.regular, in: .rect(cornerRadius: 16))
    }

    // MARK: Eye

    /// Tapping still opens the full settings panel.
    private var eyeButton: some View {
        let hidingRead = readPosts?.hiding == true
        return Button {
            if !holdConsumed { toggle() }
        } label: {
            Image(systemName: isOpen ? "eye.fill" : (hidingRead ? "eye.slash" : "eye"))
                .font(.system(size: 19, weight: .medium))
                .contentTransition(.symbolEffect(.replace))
                .frame(width: 46, height: 46)
                .contentShape(Circle())
                .foregroundStyle(isOpen ? AnyShapeStyle(.white) : AnyShapeStyle(.primary))
                .glassEffect(isOpen ? .regular.tint(Color.accentColor).interactive()
                                    : .regular.interactive(),
                             in: .circle)
                .glassEffectID("eye", in: glass)
        }
        .buttonStyle(.plain)
        .simultaneousGesture(cardHold(from: .eye))
        .accessibilityLabel(isOpen ? "Hide view settings" : "View settings")
        .accessibilityValue(settings.cardView.label)
        .accessibilityAddTraits(.isButton)
        .accessibilityActions {
            ForEach(CardScrubLayout.modes, id: \.self) { mode in
                Button(mode.label) { settings.cardView = mode }
            }
            if let readPosts {
                Button(readPosts.hiding ? "Show read posts" : "Hide read posts") { holdEye() }
            }
        }
    }

    private func holdEye() {
        guard let readPosts else { return }
        let hide = !readPosts.hiding
        readPosts.setHiding(hide)
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        showToast(hide ? "Read posts hidden" : "Read posts shown")
    }

    private func showToast(_ message: String) {
        toastTask?.cancel()
        toast = message
        toastTask = Task {
            try? await Task.sleep(for: .seconds(1.6))
            guard !Task.isCancelled else { return }
            toast = nil
        }
    }
}

private extension CardViewMode {
    var shortLabel: String {
        switch self {
        case .full: "Grid"
        case .oneColumn: "Timeline"
        case .artOnly: "Photos"
        case .minimalist: "Compact"
        }
    }
}

private extension MediaMode {
    var shortLabel: String {
        switch self {
        case .all: "All"
        case .media: "Media"
        case .video: "Video"
        case .text: "Text"
        }
    }
}

extension View {
    /// Attach to the scroll content, below the menu. The scroll view still owns drags,
    /// but the tap that closes the panel cannot reach a player, link or card gesture.
    func dismissViewSettingsOnTap(_ presented: Binding<Bool>) -> some View {
        allowsHitTesting(!presented.wrappedValue)
            .accessibilityHidden(presented.wrappedValue)
            .overlay {
                if presented.wrappedValue {
                    Color.clear
                        .contentShape(Rectangle())
                        .onTapGesture {
                            withAnimation(.snappy(duration: 0.18)) { presented.wrappedValue = false }
                        }
                        .accessibilityHidden(true)
                        .transition(.identity)
                }
            }
    }
}
