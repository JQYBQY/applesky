import SwiftUI

/// Twitter-style left drawer.
///
/// Behaviour is modelled on the X/Twitter iOS app: the drawer is **static, behind the
/// app**, and the whole app slides to the right to reveal it — it never floats on top.
/// The sliding app keeps rounded corners and a soft shadow on its leading edge, and
/// tapping the exposed sliver closes it again.
///
/// Contents are the feed *view* settings as one-tap pills (no dropdowns). Feed switching
/// itself lives in the centre feed button in the navigation bar, not here.
struct FeedDrawer: View {
    @Environment(SessionStore.self) private var session
    @Environment(AppSettings.self) private var settings
    @Environment(Router.self) private var router

    let close: () -> Void

    @State private var profile: ProfileViewDetailed?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                header
                    .padding(.bottom, 22)

                QuickPicker(title: "Columns",
                            options: [1, 2, 3], current: settings.columns,
                            label: { "\($0)" }, icon: { _ in nil },
                            select: { settings.columns = $0 })

                QuickPicker(title: "Cards",
                            options: CardViewMode.allCases, current: settings.cardView,
                            label: \.short, icon: { $0.icon },
                            select: { settings.cardView = $0 })

                QuickPicker(title: "Posts",
                            options: MediaMode.allCases, current: settings.mediaMode,
                            label: \.short, icon: { $0.icon },
                            select: { settings.mediaMode = $0 })

                QuickPicker(title: "Content",
                            options: NsfwPreference.allCases, current: settings.nsfw,
                            label: \.short, icon: { $0.icon },
                            select: { settings.nsfw = $0 })

                Divider().padding(.vertical, 14)

                DrawerRow(title: "Profile", systemImage: "person") {
                    guard let did = session.activeDid else { close(); router.showingLogin = true; return }
                    close(); router.push(.profile(actor: did))
                }
                DrawerRow(title: "Boards", systemImage: "rectangle.stack") {
                    close(); router.tab = .boards
                }
                DrawerRow(title: "Notifications", systemImage: "bell") {
                    close(); router.push(.notifications)
                }
                if session.isLoggedIn {
                    DrawerRow(title: "Messages", systemImage: "envelope") {
                        close(); router.showingChat = true
                    }
                }

                Divider().padding(.vertical, 14)

                DrawerRow(title: "Show read posts again", systemImage: "eye", small: true) {
                    settings.clearSeen(); close()
                }
                if session.isLoggedIn {
                    DrawerRow(title: "Manage feeds & mix", systemImage: "slider.horizontal.3", small: true) {
                        close(); router.push(.feedManager)
                    }
                }
                DrawerRow(title: "Settings and privacy", systemImage: "gearshape", small: true) {
                    close(); router.push(.settings)
                }

                Text(AppVersion.full)
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                    .padding(.top, 16)
            }
            .padding(.horizontal, 22)
            .padding(.top, 12)
            .padding(.bottom, 40)
        }
        .scrollIndicators(.hidden)
        .task(id: session.generation) { await loadProfile() }
    }

    // MARK: Header

    private var header: some View {
        Button {
            if let did = session.activeDid {
                close(); router.push(.profile(actor: did))
            } else {
                close(); router.showingLogin = true
            }
        } label: {
            VStack(alignment: .leading, spacing: 10) {
                if let avatar = session.active?.avatar ?? profile?.avatar {
                    AvatarView(url: avatar, size: 44)
                } else {
                    Image(systemName: "person.crop.circle.fill")
                        .font(.system(size: 44))
                        .foregroundStyle(.secondary)
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text(profile?.name ?? session.active?.handle ?? "Not signed in")
                        .font(.headline)
                        .lineLimit(1)
                    if let handle = session.active?.handle {
                        Text("@\(handle)")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    } else {
                        Text("Sign in to Bluesky")
                            .font(.subheadline)
                            .foregroundStyle(Color.accentColor)
                    }
                }
                if let profile {
                    HStack(spacing: 14) {
                        countLabel(profile.followsCount, "Following")
                        countLabel(profile.followersCount, "Followers")
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func countLabel(_ n: Int?, _ label: String) -> some View {
        HStack(spacing: 4) {
            Text(compactCount(n ?? 0)).font(.subheadline.weight(.semibold))
            Text(label).font(.subheadline).foregroundStyle(.secondary)
        }
    }

    private func loadProfile() async {
        guard let did = session.activeDid else { profile = nil; return }
        profile = try? await session.withAuthRetry { t in try await BskyAPI.profile(t, actor: did) }
    }
}

/// Big Twitter-style navigation row.
private struct DrawerRow: View {
    let title: String
    let systemImage: String
    var small = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 16) {
                Image(systemName: systemImage)
                    .font(small ? .body : .title3)
                    .frame(width: 26, alignment: .leading)
                Text(title)
                    .font(small ? .subheadline : .title3.weight(.bold))
                Spacer(minLength: 0)
            }
            .padding(.vertical, small ? 9 : 11)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

/// A labelled row of one-tap pills — the whole point of the drawer: no dropdowns.
struct QuickPicker<T: Hashable>: View {
    let title: String
    let options: [T]
    let current: T
    let label: (T) -> String
    let icon: (T) -> String?
    let select: (T) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.secondary)
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 76), spacing: 8)], spacing: 8) {
                ForEach(options, id: \.self) { option in
                    let active = option == current
                    Button {
                        select(option)
                    } label: {
                        VStack(spacing: 3) {
                            if let icon = icon(option) {
                                Image(systemName: icon).font(.caption)
                            }
                            Text(label(option))
                                .font(.subheadline.weight(active ? .semibold : .regular))
                                .lineLimit(1)
                                .minimumScaleFactor(0.8)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 9)
                        .background(active ? AnyShapeStyle(Color.accentColor) : AnyShapeStyle(.fill.tertiary),
                                    in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                        .foregroundStyle(active ? AnyShapeStyle(.white) : AnyShapeStyle(.primary))
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("\(title): \(label(option))")
                    .accessibilityAddTraits(active ? [.isSelected] : [])
                }
            }
        }
        .padding(.bottom, 18)
    }
}

/// Hosts the app on top of a static drawer and slides the app aside to reveal it.
struct DrawerContainer<Content: View>: View {
    @Environment(Router.self) private var router
    @ViewBuilder let content: Content

    /// Live finger offset while dragging; nil when settled.
    @State private var drag: CGFloat? = nil

    /// Fraction of the screen the app slides across — measured from the X app.
    private let openFraction: CGFloat = 0.84
    private let edgeGrabWidth: CGFloat = 24
    private let cornerRadius: CGFloat = 22

    var body: some View {
        GeometryReader { geo in
            let insets = geo.safeAreaInsets
            // Full screen including the status bar: the app slides as one card, top to
            // bottom, exactly like X does.
            let fullHeight = geo.size.height + insets.top + insets.bottom
            let openWidth = geo.size.width * openFraction
            let settled: CGFloat = router.showingDrawer ? openWidth : 0
            let offset = min(openWidth, max(0, settled + (drag ?? 0)))
            let progress = openWidth > 0 ? offset / openWidth : 0

            ZStack(alignment: .leading) {
                // The drawer never moves — the app slides off it.
                FeedDrawer(close: { setOpen(false) })
                    .frame(width: openWidth)
                    .padding(.top, insets.top)
                    .frame(maxHeight: .infinity, alignment: .top)
                    .opacity(progress > 0.001 ? 1 : 0)
                    .accessibilityHidden(progress < 0.9)

                content
                    .frame(width: geo.size.width, height: fullHeight)
                    .overlay {
                        // Slight dim + tap-to-close over the app while it is pushed aside.
                        if progress > 0.001 {
                            Color.black.opacity(0.14 * progress)
                                .onTapGesture { setOpen(false) }
                                .accessibilityLabel("Close menu")
                                .accessibilityAddTraits(.isButton)
                        }
                    }
                    .clipShape(RoundedRectangle(cornerRadius: cornerRadius * min(1, progress * 6),
                                                style: .continuous))
                    .shadow(color: .black.opacity(0.22 * progress), radius: 14, x: -2)
                    .offset(x: offset)
                    // Only the exposed sliver stays interactive once open.
                    .allowsHitTesting(true)
            }
            .frame(width: geo.size.width, height: fullHeight)
            .ignoresSafeArea()
            // Edge grab: live only at the root of a stack so it never fights the
            // system back-swipe on pushed screens.
            .overlay(alignment: .leading) {
                Color.clear
                    .frame(width: edgeGrabWidth)
                    .frame(maxHeight: .infinity)
                    .contentShape(Rectangle())
                    .gesture(dragGesture(openWidth: openWidth))
                    .allowsHitTesting(!router.showingDrawer && router.currentPathIsEmpty)
                    .ignoresSafeArea()
            }
            // While open, dragging anywhere pulls the app back.
            .simultaneousGesture(router.showingDrawer ? dragGesture(openWidth: openWidth) : nil)
        }
    }

    private func dragGesture(openWidth: CGFloat) -> some Gesture {
        DragGesture(minimumDistance: 12)
            .onChanged { value in
                // Ignore predominantly vertical drags so scrolling still works.
                guard abs(value.translation.width) > abs(value.translation.height) else { return }
                drag = value.translation.width
            }
            .onEnded { value in
                defer { drag = nil }
                guard abs(value.translation.width) > abs(value.translation.height) else { return }
                let projected = value.translation.width + value.predictedEndTranslation.width * 0.25
                if router.showingDrawer {
                    setOpen(projected > -openWidth * 0.3)
                } else {
                    setOpen(projected > openWidth * 0.25)
                }
            }
    }

    private func setOpen(_ open: Bool) {
        withAnimation(.spring(response: 0.35, dampingFraction: 0.86)) {
            router.showingDrawer = open
        }
    }
}

/// The top-left button that opens the drawer.
struct DrawerToggleButton: View {
    @Environment(Router.self) private var router

    var body: some View {
        Button {
            withAnimation(.spring(response: 0.35, dampingFraction: 0.86)) {
                router.showingDrawer = true
            }
        } label: {
            Image(systemName: "line.3.horizontal")
        }
        .accessibilityLabel("Menu")
    }
}
