import SwiftUI
import Network

struct AvatarView: View {
    let url: String?
    var size: CGFloat = 36

    var body: some View {
        CachedImage(url: url.flatMap(URL.init(string:)), targetWidth: size)
            .frame(width: size, height: size)
            .clipShape(Circle())
            .overlay(Circle().strokeBorder(.separator.opacity(0.4), lineWidth: 0.5))
            .accessibilityHidden(true)
    }
}

/// An avatar with a little + in its corner for authors you don't follow yet — tap it to
/// follow them without leaving the feed. Your own avatar and authors you already follow
/// show no badge; the follow is optimistic, so the + vanishes the moment it's tapped.
struct FollowableAvatar: View {
    let author: ProfileViewBasic
    var size: CGFloat = 32

    @Environment(SessionStore.self) private var session
    @State private var interactions = InteractionStore.shared

    private var following: Bool { interactions.followUri(for: author) != nil }
    private var showsBadge: Bool {
        session.isLoggedIn && author.did != session.activeDid && !following
    }
    /// The badge keeps a workable hit area without eating the avatar's own tap.
    private static let badgeHitArea: CGFloat = 26

    var body: some View {
        AvatarView(url: author.avatar, size: size)
            .overlay(alignment: .bottomTrailing) {
                if showsBadge {
                    Button {
                        Task { await interactions.toggleFollow(profile: author, session: session) }
                    } label: {
                        let badge = max(15, size * 0.45)
                        Image(systemName: "plus")
                            .font(.system(size: badge * 0.58, weight: .bold))
                            .foregroundStyle(.white)
                            .frame(width: Self.badgeHitArea, height: Self.badgeHitArea)
                            .background {
                                Circle().fill(Color.accentColor)
                                    .frame(width: badge, height: badge)
                            }
                            .overlay {
                                Circle().strokeBorder(.background, lineWidth: 1.5)
                                    .frame(width: badge, height: badge)
                            }
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .transition(.scale.combined(with: .opacity))
                    .animation(.snappy(duration: 0.2), value: following)
                    .accessibilityLabel("Follow \(author.handle)")
                }
            }
    }
}

/// Compact number like artsky/Bluesky (1.2K, 3.4M).
func compactCount(_ n: Int?) -> String {
    guard let n, n > 0 else { return "" }
    switch n {
    case ..<1000: return "\(n)"
    case ..<1_000_000: return String(format: "%.1fK", Double(n) / 1000).replacingOccurrences(of: ".0K", with: "K")
    default: return String(format: "%.1fM", Double(n) / 1_000_000).replacingOccurrences(of: ".0M", with: "M")
    }
}

/// Network reachability banner (artsky OfflineIndicator parity).
@MainActor
@Observable
final class NetworkMonitor {
    static let shared = NetworkMonitor()
    private(set) var isOnline = true

    init() {
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] path in
            Task { @MainActor in self?.isOnline = path.status == .satisfied }
        }
        monitor.start(queue: DispatchQueue(label: "network-monitor"))
    }
}

struct OfflineBanner: View {
    @State private var monitor = NetworkMonitor.shared

    var body: some View {
        if !monitor.isOnline {
            Label("Offline", systemImage: "wifi.slash")
                .font(.footnote.weight(.medium))
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .glassEffect()
                .transition(.move(edge: .top).combined(with: .opacity))
        }
    }
}

/// An empty state you can still pull down on. `ContentUnavailableView` on its own does not
/// scroll, so a section with nothing in it would be the one place refresh stopped working.
struct RefreshablePlaceholder<Content: View>: View {
    let refresh: () async -> Void
    @ViewBuilder let content: Content

    var body: some View {
        ScrollView {
            content
                .frame(maxWidth: .infinity)
                .frame(minHeight: 420)
        }
        .scrollBounceBehavior(.always)
        .refreshable { await refresh() }
    }
}

struct ErrorRetryView: View {
    let message: String
    let retry: () async -> Void

    var body: some View {
        ContentUnavailableView {
            Label("Couldn't load", systemImage: "exclamationmark.triangle")
        } description: {
            Text(message)
        } actions: {
            Button("Retry") { Task { await retry() } }
                .buttonStyle(.glassProminent)
        }
    }
}

/// Prompt shown to guests where sign-in is required (artsky login modal parity).
struct SignInPrompt: View {
    let feature: String
    @Environment(Router.self) private var router

    var body: some View {
        ContentUnavailableView {
            Label("Sign in to Bluesky", systemImage: "person.crop.circle.badge.questionmark")
        } description: {
            Text("\(feature) needs a Bluesky account.")
        } actions: {
            Button("Sign in") { router.showingLogin = true }
                .buttonStyle(.glassProminent)
        }
    }
}

/// Bluesky's verification mark.
///
/// Two distinct states the network draws differently: a **verified account** (a check), and a
/// **trusted verifier** — an organisation that verifies others (a check inside a rosette). Only
/// `valid` shows; `invalid` and `none` render nothing, so a revoked verification disappears
/// rather than lingering.
struct VerifiedBadge: View {
    let verification: VerificationState?
    var size: CGFloat = 13

    var body: some View {
        if let verification, verification.shows {
            Image(systemName: verification.isTrustedVerifier ? "checkmark.seal.fill" : "checkmark.circle.fill")
                .font(.system(size: size))
                .foregroundStyle(Color.accentColor)
                .accessibilityLabel(verification.isTrustedVerifier ? "Trusted verifier" : "Verified account")
        }
    }
}

/// A display name with its verification mark, kept together so the badge never wraps onto
/// its own line away from the name it belongs to.
struct AuthorNameView: View {
    let author: ProfileViewBasic
    var font: Font = .subheadline
    var badgeSize: CGFloat = 13

    var body: some View {
        HStack(spacing: 3) {
            Text(author.name)
                .font(font)
                .lineLimit(1)
            VerifiedBadge(verification: author.verification, size: badgeSize)
            if author.status?.isLive == true { LiveBadge() }
        }
        .accessibilityElement(children: .combine)
    }
}

/// The "live" status an account can set on itself for a while (`app.bsky.actor.status`).
/// It expires, so a stale one is treated as not live rather than shown forever.
struct LiveBadge: View {
    var body: some View {
        Text("LIVE")
            .font(.system(size: 9, weight: .heavy))
            .foregroundStyle(.white)
            .padding(.horizontal, 4)
            .padding(.vertical, 1)
            .background(.red, in: RoundedRectangle(cornerRadius: 3))
            .accessibilityLabel("Live now")
    }
}
