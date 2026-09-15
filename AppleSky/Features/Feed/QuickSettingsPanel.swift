import SwiftUI

/// Feed view settings, iOS 26 style: an eye button in the bottom-left corner that morphs
/// open into one Liquid Glass toggle per setting.
///
/// Each toggle *is* its setting — the button shows the value it's currently on and tapping
/// advances it, so there's no separate label plus a row of options. Each button reserves the
/// width of its longest value, so it never changes size as you tap through. Everything is
/// rendered inside a `GlassEffectContainer` and tagged with `glassEffectID`, so the toggles
/// grow out of (and melt back into) the eye. The feed reflows behind on every tap.
struct QuickSettingsPanel: View {
    @Environment(AppSettings.self) private var settings
    let isOpen: Bool
    let toggle: () -> Void

    @Namespace private var glass

    /// Only the values each toggle can reach, in cycle order.
    private static let cardOptions: [CardViewMode] = [.full, .artOnly]
    private static let postOptions: [MediaMode] = [.all, .media, .video]
    private static let contentOptions: [NsfwPreference] = [.sfw, .blurred, .nsfw]

    var body: some View {
        // Glass pieces closer than the container's spacing melt into one another. With the
        // stack's gap under that distance the toggles read as one smeared, overlapping blob, so
        // the gap now clears it: each toggle stands on its own, and they still grow out of the
        // eye through their shared IDs.
        GlassEffectContainer(spacing: 4) {
            VStack(alignment: .leading, spacing: 12) {
                if isOpen {
                    // Cards: Full Cards ↔ Art Only
                    settingToggle(id: "cards", name: "Cards",
                                  value: settings.cardView.label,
                                  next: nextCardView.label,
                                  icon: settings.cardView.icon,
                                  allValues: Self.cardOptions.map(\.label)) {
                        settings.cardView = nextCardView
                    }

                    // Posts: All Posts → Media Posts → Video Posts → All Posts
                    settingToggle(id: "posts", name: "Posts",
                                  value: settings.mediaMode.label,
                                  next: nextMediaMode.label,
                                  icon: settings.mediaMode.icon,
                                  allValues: Self.postOptions.map(\.label)) {
                        settings.mediaMode = nextMediaMode
                    }

                    // Content: SFW → Blurred → NSFW → SFW
                    settingToggle(id: "content", name: "Content",
                                  value: settings.nsfw.label,
                                  next: nextNsfw.label,
                                  icon: settings.nsfw.icon,
                                  allValues: Self.contentOptions.map(\.label)) {
                        settings.nsfw = nextNsfw
                    }
                }

                eyeButton
            }
        }
        .padding(.leading, 14)
        .animation(.spring(response: 0.4, dampingFraction: 0.8), value: isOpen)
    }

    // MARK: Next value in each cycle

    private var nextCardView: CardViewMode {
        settings.cardView == .full ? .artOnly : .full
    }

    private var nextMediaMode: MediaMode {
        switch settings.mediaMode {
        case .all: .media
        case .media: .video
        // .text isn't in the cycle; anything off-cycle lands back on .all.
        case .video, .text: .all
        }
    }

    private var nextNsfw: NsfwPreference {
        switch settings.nsfw {
        case .sfw: .blurred
        case .blurred: .nsfw
        case .nsfw: .sfw
        }
    }

    // MARK: Pieces

    /// The always-visible trigger, parked in the bottom-left corner.
    private var eyeButton: some View {
        Button(action: toggle) {
            Image(systemName: isOpen ? "eye.fill" : "eye")
                .font(.system(size: 19, weight: .medium))
                .frame(width: 46, height: 46)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(isOpen ? AnyShapeStyle(.white) : AnyShapeStyle(.primary))
        .glassEffect(isOpen ? .regular.tint(Color.accentColor).interactive()
                            : .regular.interactive(),
                     in: .circle)
        .glassEffectID("eye", in: glass)
        .accessibilityLabel(isOpen ? "Hide view settings" : "View settings")
    }

    /// One setting as a single button: the value it's on now, tap to advance.
    /// `allValues` reserves the width of the longest label so the pill never resizes.
    private func settingToggle(id: String, name: String, value: String, next: String,
                               icon: String, allValues: [String],
                               advance: @escaping () -> Void) -> some View {
        Button(action: advance) {
            HStack(spacing: 7) {
                Image(systemName: icon)
                    .font(.caption)
                    .frame(width: 16)
                ZStack {
                    // Invisible widest value holds the width steady between states.
                    ForEach(allValues, id: \.self) { candidate in
                        Text(candidate)
                            .font(.subheadline.weight(.medium))
                            .lineLimit(1)
                            .hidden()
                    }
                    Text(value)
                        .font(.subheadline.weight(.medium))
                        .lineLimit(1)
                        .contentTransition(.opacity)
                }
            }
            .padding(.horizontal, 14)
            .frame(height: 40)
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .glassEffect(.regular.interactive(), in: .capsule)
        .glassEffectID(id, in: glass)
        .animation(.snappy, value: value)
        .accessibilityLabel("\(name): \(value)")
        .accessibilityHint("Double tap to switch to \(next)")
    }
}
