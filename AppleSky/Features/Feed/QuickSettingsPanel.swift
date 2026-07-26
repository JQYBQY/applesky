import SwiftUI

/// Feed view settings, iOS 26 style: an eye button sitting just above the Home tab that
/// morphs open into one Liquid Glass toggle per setting.
///
/// Each toggle *is* its setting — the button shows the value it's currently on and tapping
/// advances it, so there's no separate label plus a row of options. Everything is rendered
/// inside a `GlassEffectContainer` and tagged with `glassEffectID`, so the toggles grow out
/// of (and melt back into) the eye. The feed stays visible and reflows on every tap.
struct QuickSettingsPanel: View {
    @Environment(AppSettings.self) private var settings
    let isOpen: Bool
    let toggle: () -> Void

    @Namespace private var glass

    var body: some View {
        GlassEffectContainer(spacing: 16) {
            VStack(alignment: .leading, spacing: 8) {
                if isOpen {
                    // Cards: Full ↔ Minimal
                    settingToggle(id: "cards",
                                  name: "Cards",
                                  value: settings.cardView.short,
                                  next: nextCardView.short,
                                  icon: settings.cardView.icon) {
                        settings.cardView = nextCardView
                    }

                    // Posts: All ↔ Media
                    settingToggle(id: "posts",
                                  name: "Posts",
                                  value: settings.mediaMode.short,
                                  next: nextMediaMode.short,
                                  icon: settings.mediaMode.icon) {
                        settings.mediaMode = nextMediaMode
                    }

                    // Content: SFW → Blurred → NSFW → SFW
                    settingToggle(id: "content",
                                  name: "Content",
                                  value: settings.nsfw.short,
                                  next: nextNsfw.short,
                                  icon: settings.nsfw.icon) {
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
        settings.cardView == .full ? .minimalist : .full
    }

    private var nextMediaMode: MediaMode {
        settings.mediaMode == .all ? .media : .all
    }

    private var nextNsfw: NsfwPreference {
        switch settings.nsfw {
        case .sfw: .blurred
        case .blurred: .nsfw
        case .nsfw: .sfw
        }
    }

    // MARK: Pieces

    /// The always-visible trigger, parked above the Home tab.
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
    private func settingToggle(id: String, name: String, value: String, next: String,
                               icon: String, advance: @escaping () -> Void) -> some View {
        Button(action: advance) {
            HStack(spacing: 7) {
                Image(systemName: icon)
                    .font(.caption)
                    .frame(width: 16)
                Text(value)
                    .font(.subheadline.weight(.medium))
                    .lineLimit(1)
                    .contentTransition(.opacity)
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
