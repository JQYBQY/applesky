import SwiftUI

/// Keep precise blend controls one tap away from the feed list.
struct FeedMixPanel: View {
    let feeds: [FeedSource]
    let onChange: () -> Void
    let close: () -> Void
    /// A feed was added to the account: the pane reloads its list of feeds.
    var onFeedAdded: () -> Void = {}
    /// Opened from Flow: the feeds it switches on are Flow's own, not Home's.
    var onePostMode = false
    var openPane: ((HomePane) -> Void)? = nil

    private var channel: FeedChannel { onePostMode ? .onePost : .home }

    @Environment(AppSettings.self) private var settings
    @Environment(SessionStore.self) private var session
    @Environment(Router.self) private var router
    @State private var editing = false
    @State private var showingAddFeed = false

    private static let rowHeight: CGFloat = 46
    private static let rowSpacing: CGFloat = 6
    /// More feeds than fit can be reached by scrolling within the panel.
    private static let maxVisibleRows = 5

    private var listHeight: CGFloat {
        let rows = min(CGFloat(feeds.count), CGFloat(Self.maxVisibleRows))
        return rows * Self.rowHeight + max(rows - 1, 0) * Self.rowSpacing
    }

    var body: some View {
        let shares = FeedShares(settings.activeFeeds(for: channel))
        VStack(spacing: 6) {
            HStack {
                Text("Your feeds").font(.headline)
                Spacer()
                Button(editing ? "Done" : "Edit mix") { editing.toggle() }
            }.padding(.horizontal, 8).frame(minHeight: 36)
            ViewThatFits(in: .vertical) {
                VStack(spacing: 6) {
                    ScrollView { feedRows(shares) }.frame(height: listHeight)
                    Divider().padding(.horizontal, 8)
                    extras
                }.fixedSize(horizontal: false, vertical: true)
                ScrollView {
                    feedRows(shares)
                    Divider().padding(.horizontal, 8)
                    extras
                }
            }
        }
        .padding(10)
        .frame(width: 300)
        .glassEffect(in: .rect(cornerRadius: 24))
        .shadow(color: .black.opacity(0.18), radius: 20, y: 8)
        .sheet(isPresented: $showingAddFeed) {
            AddFeedSheet { feed in
                if settings.share(of: feed, in: channel) == 0 {
                    settings.toggleFeed(feed, in: channel)
                }
                onFeedAdded()
                onChange()
            }
        }
    }

    private func feedRows(_ shares: FeedShares) -> some View {
        VStack(spacing: Self.rowSpacing) {
            ForEach(feeds) { feed in
                if editing { row(feed, shares: shares) }
                else {
                    Button {
                        settings.toggleFeed(feed, in: channel)
                        onChange()
                    } label: {
                        HStack {
                            FeedBadge(source: feed, size: 22)
                            Text(feed.label).lineLimit(1).foregroundStyle(.primary)
                            Spacer()
                            if shares.share(feed) > 0 { Image(systemName: "checkmark").foregroundStyle(.tint) }
                        }.padding(.horizontal, 10).frame(height: Self.rowHeight).contentShape(Rectangle())
                    }.buttonStyle(.plain)
                    .accessibilityValue(shares.share(feed) > 0 ? "On" : "Off")
                }
            }
        }
    }

    private func row(_ feed: FeedSource, shares: FeedShares) -> some View {
        let share = shares.share(feed)
        let percent = shares.percent(feed)
        let on = share > 0
        // The last feed on can't be switched off, but it can still be brought back down
        // toward the others.
        let canLower = on && (share > 1 || shares.hasMultiple)
        return HStack(spacing: 0) {
            stepper(icon: "minus", enabled: canLower) {
                settings.setShare(share - 1, for: feed, in: channel)
                onChange()
            }
            .accessibilityLabel("Less \(feed.label)")

            Button {
                settings.toggleFeed(feed, in: channel)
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
            .accessibilityHint(on ? "Double tap to turn this feed off" : "Double tap to turn this feed on")

            stepper(icon: "plus", enabled: share < AppSettings.maxShare) {
                settings.setShare(share + 1, for: feed, in: channel)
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
            if let openPane {
                HStack(spacing: 0) {
                    extraRow("Pins", "rectangle.stack") { close(); openPane(.boards) }
                    extraRow("Forum", "bubble.left.and.bubble.right") { close(); openPane(.threads) }
                    extraRow("Reels", "play.rectangle") { close(); openPane(.immersive) }
                }
            }
            Divider()
            if session.isLoggedIn && !onePostMode {
                extraRow("Catch Up", "clock.badge.checkmark") { close(); router.push(.library(.catchUp)) }
                extraRow("Follow anything", "sparkles") { close(); router.followIdea() }
                extraRow("Tune Home", "slider.horizontal.3") { close(); router.push(.library(.interests)) }
                Divider()
            }
            extraRow("Feed presets", "slider.horizontal.2.square") { close(); router.push(.library(.presets)) }
            extraRow("Add a feed", "plus.circle") {
                showingAddFeed = true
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
                .padding(.horizontal, 5)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}
