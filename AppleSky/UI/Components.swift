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
