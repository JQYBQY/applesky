import SwiftUI

/// Distances are from the bottom of the navigation bar. The name has a
/// stable starting position. The last action row depends on the whole bio.
struct ProfileHeaderLayout: Equatable {
    static let avatarLift: CGFloat = 38
    static let spacing: CGFloat = 10
    static let refreshThreshold: CGFloat = 88

    static func releasedForRefresh(from previous: ScrollPhase, to phase: ScrollPhase,
                                   offset: CGFloat) -> Bool {
        previous == .interacting && (phase == .decelerating || phase == .idle)
            && offset <= -refreshThreshold
    }

    let banner: CGFloat
    init(width: CGFloat) {
        banner = min(120, max(58, (width * 0.17).rounded()))
    }

    /// The bottom edge follows the avatar until it reaches the navigation bar.
    func bannerHeight(top: CGFloat, distance: CGFloat, pull: CGFloat) -> CGFloat {
        top + max(0, banner - distance) + pull
    }

    func blur(at distance: CGFloat, pull: CGFloat = 0) -> CGFloat {
        if pull > 0 { return min(1, pull / 56) }
        return min(1, max(0, (distance - banner) / Self.avatarLift))
    }

    func title(at distance: CGFloat) -> CGFloat {
        let start = banner + Self.avatarLift + Self.spacing
        return min(1, max(0, (distance - start) / 32))
    }

    static func showFollow(at distance: CGFloat, height: CGFloat) -> Bool {
        height > 0 && distance >= height - spacing
    }
}

/// A late bio or a rotation can move the handoff point at a fixed offset.
struct ProfileHeaderSample: Equatable {
    let layout: ProfileHeaderLayout
    let height: CGFloat
    let offset: CGFloat

    init(width: CGFloat, height: CGFloat, offset: CGFloat) {
        layout = ProfileHeaderLayout(width: width)
        self.height = height
        self.offset = min(height, offset)
    }
}

/// Only the banner, title and actions observe these values. Scrolling through
/// the grid after the tabs pin produces no further changes.
@MainActor @Observable
final class ProfileHeaderMotion {
    private(set) var distance: CGFloat = 0
    private(set) var pull: CGFloat = 0
    private(set) var title: CGFloat = 0
    private(set) var showFollow = false

    func update(offset: CGFloat, layout: ProfileHeaderLayout, height: CGFloat) {
        // Both directions come from the same sample, including the bounce through zero.
        let stretch = max(0, -offset)
        if pull != stretch { pull = stretch }
        let next = min(layout.banner + ProfileHeaderLayout.avatarLift, max(0, offset))
        if distance != next { distance = next }
        let progress = layout.title(at: offset)
        if title != progress { title = progress }
        let follows = ProfileHeaderLayout.showFollow(at: offset, height: height)
        if showFollow != follows { showFollow = follows }
    }
}

/// Keep the refresh indicator out of the scroll view. A native refresh control
/// can change the top inset by its own height for a frame during a long pull.
struct ProfileBanner: View {
    let url: URL?
    let layout: ProfileHeaderLayout
    let top: CGFloat
    let motion: ProfileHeaderMotion
    var refreshing = false

    var body: some View {
        let pull = motion.pull
        let distance = motion.distance
        let amount = layout.blur(at: distance, pull: pull)
        let height = layout.bannerHeight(top: top, distance: distance, pull: pull)
        GeometryReader { geometry in
            ZStack {
                LinearGradient(colors: [Color(red: 0.18, green: 0.29, blue: 0.43),
                                        Color(red: 0.09, green: 0.13, blue: 0.21)],
                               startPoint: .topLeading, endPoint: .bottomTrailing)
                if let url {
                    CachedImage(url: url, targetWidth: max(500, geometry.size.width),
                                showsPlaceholder: false)
                        .frame(width: geometry.size.width, height: geometry.size.height)
                        .clipped()
                }
                LinearGradient(colors: [.black.opacity(0.46), .black.opacity(0.12), .clear],
                               startPoint: .top, endPoint: .bottom)
            }
            .frame(width: geometry.size.width, height: geometry.size.height)
        }
        .frame(height: top + layout.banner + pull)
        .blur(radius: 22 * amount)
        .frame(height: height, alignment: .bottom)
        .clipped()
        .background(Color(white: 0.11))
        .overlay(Color.black.opacity(0.42 * amount))
        .overlay(alignment: .top) {
            if height > top + 26 {
                Group {
                    if refreshing {
                        ProgressView().tint(.white)
                    } else if pull > 0 {
                        Circle()
                            .trim(from: 0, to: min(1, pull / ProfileHeaderLayout.refreshThreshold))
                            .stroke(.white, style: StrokeStyle(lineWidth: 2.5, lineCap: .round))
                            .rotationEffect(.degrees(-90))
                            .frame(width: 20, height: 20)
                    }
                }
                .frame(height: 24)
                .padding(.top, top + layout.banner / 2 - 12)
                .shadow(radius: 2)
            }
        }
        .sensoryFeedback(.impact(weight: .light), trigger: pull >= ProfileHeaderLayout.refreshThreshold) {
            _, ready in ready && !refreshing
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

struct ProfileBarTitle: View {
    let profile: ProfileViewDetailed
    let motion: ProfileHeaderMotion
    let width: CGFloat
    @Environment(\.accessibilityReduceMotion) private var reduced

    var body: some View {
        let progress = motion.title
        HStack(spacing: 7) {
            AvatarView(url: profile.avatar, size: width < 96 ? 24 : 30)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 1) {
                Text(verbatim: profile.name)
                    .font(.subheadline.bold())
                    .foregroundStyle(.white)
                if let count = profile.postsCount {
                    Text("\(count == 0 ? "0" : compactCount(count)) \(count == 1 ? "post" : "posts")")
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(.white.opacity(0.85))
                }
            }
        }
        .lineLimit(1)
        .dynamicTypeSize(...DynamicTypeSize.xLarge)
        .shadow(color: .black.opacity(0.4), radius: 2)
        .frame(width: width, height: 44, alignment: .leading)
        .offset(y: reduced ? 0 : 40 * (1 - progress))
        .opacity(reduced ? progress : min(1, progress * 4))
        .clipped()
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
        .accessibilityHidden(progress < 0.5)
        .allowsHitTesting(false)
    }
}

enum ProfileFollowAction: String {
    case follow = "Follow"
    case followBack = "Follow back"

    init(_ profile: ProfileViewBasic) {
        self = profile.viewer?.followedBy?.isEmpty == false ? .followBack : .follow
    }

    var pillWidth: CGFloat { self == .followBack ? 112 : 88 }
}

struct ProfileBarActions<Options: View>: View {
    let motion: ProfileHeaderMotion
    let action: ProfileFollowAction?
    let follow: () -> Void
    @ViewBuilder let options: () -> Options
    @Environment(\.accessibilityReduceMotion) private var reduced

    var body: some View {
        let show = action != nil && motion.showFollow
        HStack(spacing: 4) {
            ScrollingMenu(content: options) {
                Image(systemName: "ellipsis")
                    .font(.system(size: 16, weight: .bold))
                    .frame(width: 35, height: 35)
                    .background(.black.opacity(0.48), in: Circle())
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel("More profile actions")
            .accessibilityIdentifier("profile-toolbar-menu")
            if show, let action {
                Button(action: follow) {
                    Text(action.rawValue).font(.subheadline.bold()).lineLimit(1).minimumScaleFactor(0.8)
                        .padding(.horizontal, 8)
                        .frame(width: action.pillWidth, height: 36)
                        .background(.black.opacity(0.52), in: Capsule())
                        .overlay(Capsule().strokeBorder(.white.opacity(0.24), lineWidth: 0.75))
                        .frame(height: 44).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("profile-toolbar-follow")
                .transition(reduced ? .opacity :
                    .offset(y: 14).combined(with: .scale(scale: 0.85)).combined(with: .opacity))
            }
        }
        .frame(width: action.map { $0.pillWidth + 48 } ?? 44, alignment: .trailing)
        .foregroundStyle(.white)
        .dynamicTypeSize(...DynamicTypeSize.xLarge)
        .animation(reduced ? nil : .snappy(duration: 0.22), value: show)
    }
}
