import SwiftUI

/// The feed switcher, opened from the button at the top of the feed. It stays open while
/// you use it (the button stays put behind it), and every feed is one fixed-size row: name
/// centred, − and + on either side.
///
/// + switches a feed on at the same share as everything else already on — two feeds are
/// 50/50, three are a third each — and pressing it again is what pushes one feed above the
/// others. − walks it back and eventually switches it off. Tapping the name makes it the
/// only feed. Each row shows the share it's actually getting.
struct FeedMixPanel: View {
    let feeds: [FeedSource]
    let onChange: () -> Void
    let showOnePost: () -> Void
    let showThreads: () -> Void
    let close: () -> Void

    @Environment(AppSettings.self) private var settings
    @Environment(SessionStore.self) private var session
    @Environment(Router.self) private var router

    private static let rowHeight: CGFloat = 46
    private static let rowSpacing: CGFloat = 6
    /// Scrolls only once there are more feeds than fit — with a handful there's no scrolling.
    private static let maxVisibleRows = 6

    private var listHeight: CGFloat {
        let rows = min(CGFloat(feeds.count), CGFloat(Self.maxVisibleRows))
        return rows * Self.rowHeight + max(rows - 1, 0) * Self.rowSpacing
    }

    var body: some View {
        VStack(spacing: 6) {
            ScrollView {
                VStack(spacing: Self.rowSpacing) {
                    ForEach(feeds) { feed in
                        row(feed)
                    }
                }
            }
            .scrollBounceBehavior(.basedOnSize)
            .frame(height: listHeight)

            Divider().padding(.horizontal, 8)
            extras
        }
        .padding(10)
        .frame(width: 300)
        .glassEffect(in: .rect(cornerRadius: 24))
        .shadow(color: .black.opacity(0.18), radius: 20, y: 8)
    }

    private func row(_ feed: FeedSource) -> some View {
        let share = settings.share(of: feed)
        let percent = settings.percent(of: feed)
        let on = share > 0
        // The last feed on can't be switched off, but it can still be brought back down
        // toward the others.
        let canLower = on && (share > 1 || settings.activeFeeds.count > 1)
        return HStack(spacing: 0) {
            stepper(icon: "minus", enabled: canLower) {
                settings.setShare(share - 1, for: feed)
                onChange()
            }
            .accessibilityLabel("Less \(feed.label)")

            Button {
                settings.soloFeed(feed)
                onChange()
            } label: {
                VStack(spacing: 1) {
                    Text(feed.label)
                        .font(.subheadline.weight(on ? .semibold : .regular))
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                    Text(on ? "\(percent)%" : "off")
                        .font(.caption2)
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                        .contentTransition(.numericText())
                }
                .frame(maxWidth: .infinity)
                .frame(height: Self.rowHeight)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .foregroundStyle(on ? .primary : .secondary)
            .accessibilityLabel(feed.label)
            .accessibilityValue(on ? "\(percent) percent of the feed" : "off")
            .accessibilityHint("Double tap to show only this feed")

            stepper(icon: "plus", enabled: share < AppSettings.maxShare) {
                settings.setShare(share + 1, for: feed)
                onChange()
            }
            .accessibilityLabel("More \(feed.label)")
        }
        .background(
            // How much of the home feed this one takes up, at a glance.
            GeometryReader { geo in
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(Color.accentColor.opacity(on ? 0.16 : 0))
                    .frame(width: geo.size.width * CGFloat(percent) / 100)
            }
        )
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(.quaternary.opacity(0.5)))
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .animation(.snappy(duration: 0.2), value: percent)
    }

    private func stepper(icon: String, enabled: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.footnote.weight(.bold))
                .frame(width: 40, height: Self.rowHeight)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(enabled ? AnyShapeStyle(Color.accentColor) : AnyShapeStyle(.tertiary))
        .disabled(!enabled)
    }

    @ViewBuilder
    private var extras: some View {
        VStack(spacing: 2) {
            extraRow("One post at a time", "rectangle.portrait") {
                close()
                showOnePost()
            }
            extraRow("Saved threads", "bubble.left.and.text.bubble.right") {
                close()
                showThreads()
            }
            if settings.hideSeen {
                extraRow("Show read posts again", "eye") {
                    settings.clearSeen()
                    onChange()
                }
            } else {
                extraRow("Hide read posts", "eye.slash") {
                    settings.hideSeen = true
                    onChange()
                }
            }
            if session.isLoggedIn {
                extraRow("Manage feeds", "slider.horizontal.3") {
                    close()
                    router.push(.feedManager)
                }
            }
        }
    }

    private func extraRow(_ title: String, _ icon: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: icon)
                .font(.footnote)
                .frame(maxWidth: .infinity, alignment: .leading)
                .frame(height: 32)
                .padding(.horizontal, 10)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}
