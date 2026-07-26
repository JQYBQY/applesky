import SwiftUI

/// Feed view settings, iOS 26 style: an eye button sitting just above the Home tab that
/// morphs open into small Liquid Glass option buttons.
///
/// Everything is rendered inside a `GlassEffectContainer` and tagged with `glassEffectID`,
/// so the options genuinely grow out of (and melt back into) the eye rather than fading in.
/// The feed stays visible and reflows the moment an option is tapped.
struct QuickSettingsPanel: View {
    @Environment(AppSettings.self) private var settings
    let isOpen: Bool
    let toggle: () -> Void

    @Namespace private var glass

    var body: some View {
        GlassEffectContainer(spacing: 16) {
            VStack(alignment: .leading, spacing: 8) {
                if isOpen {
                    row(title: "Columns", options: [1, 2, 3], current: settings.columns,
                        label: { "\($0)" }, select: { settings.columns = $0 })

                    row(title: "Cards", options: CardViewMode.allCases, current: settings.cardView,
                        label: \.short, select: { settings.cardView = $0 })

                    row(title: "Posts", options: MediaMode.allCases, current: settings.mediaMode,
                        label: \.short, select: { settings.mediaMode = $0 })

                    row(title: "Content", options: NsfwPreference.allCases, current: settings.nsfw,
                        label: \.short, select: { settings.nsfw = $0 })
                }

                eyeButton
            }
        }
        .padding(.leading, 14)
        .animation(.spring(response: 0.4, dampingFraction: 0.8), value: isOpen)
    }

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

    /// One setting: a small caption, then its options as compact glass buttons.
    private func row<T: Hashable>(title: String, options: [T], current: T,
                                  label: @escaping (T) -> String,
                                  select: @escaping (T) -> Void) -> some View {
        HStack(spacing: 6) {
            // The label needs its own glass, or it's unreadable over artwork.
            Text(title)
                .font(.caption2)
                .foregroundStyle(.secondary)
                .frame(width: 58, height: 26)
                .glassEffect(.regular, in: .capsule)
                .glassEffectID("\(title)-label", in: glass)
                .accessibilityHidden(true)

            ForEach(Array(options.enumerated()), id: \.element) { index, option in
                let active = option == current
                Button {
                    select(option)
                } label: {
                    Text(label(option))
                        .font(.caption.weight(active ? .semibold : .regular))
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                        .padding(.horizontal, 11)
                        .frame(height: 32)
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .foregroundStyle(active ? AnyShapeStyle(.white) : AnyShapeStyle(.primary))
                .glassEffect(active ? .regular.tint(Color.accentColor).interactive()
                                    : .regular.interactive(),
                             in: .capsule)
                .glassEffectID("\(title)-\(index)", in: glass)
                .accessibilityLabel("\(title): \(label(option))")
                .accessibilityAddTraits(active ? [.isSelected] : [])
            }
        }
    }
}
