import SwiftUI
import Network

extension Color {
    /// Neutral page fill shared with the launch screen.
    static let canvas = Color("Canvas")
}

/// Use the same rounded paper plane for sharing in menus and action rows.
extension Image {
    static func actionIcon(_ name: String) -> Image {
        name == "SharePlane" ? Image("SharePlane").renderingMode(.template) : Image(systemName: name)
    }
}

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

/// NSFW blur notice that stays readable on light art — white type on a dark capsule.
struct BlurRevealLabel: View {
    var compact = false
    /// Flow / full-screen: slightly larger type and a “Tap to reveal” line.
    var prominent = false

    var body: some View {
        VStack(spacing: prominent ? 4 : 2) {
            Image(systemName: "eye.slash")
                .font(prominent ? .title2 : (compact ? .body : .title3))
            Text("Sensitive")
                .font(prominent ? .footnote.weight(.semibold) : (compact ? .caption2.weight(.semibold) : .caption.weight(.semibold)))
            if prominent {
                Text("Tap to reveal")
                    .font(.caption2)
                    .foregroundStyle(.white.opacity(0.75))
            }
        }
        .foregroundStyle(.white)
        .padding(.horizontal, prominent ? 16 : (compact ? 10 : 12))
        .padding(.vertical, prominent ? 12 : (compact ? 8 : 10))
        .background(Color.black.opacity(0.62), in: Capsule())
        .accessibilityElement(children: .combine)
        .accessibilityLabel(prominent ? "Sensitive content, tap to reveal" : "Sensitive content")
    }
}

extension View {
    /// A single reveal target over the entire album. Underlying taps and
    /// VoiceOver actions become available only after the cover is dismissed.
    func sensitiveCover(_ blurred: Bool, reveal: @escaping () -> Void) -> some View {
        allowsHitTesting(!blurred)
            .accessibilityHidden(blurred)
            .overlay {
                if blurred {
                    Button(action: reveal) {
                        BlurRevealLabel()
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityHint("Reveals this media")
                }
            }
    }
}

/// An avatar with a little + in its corner for authors you don't follow yet — tap it to
/// follow them without leaving the feed. Your own avatar and authors you already follow
/// show no badge; the follow is optimistic, so the + vanishes the moment it's tapped.
struct FollowableAvatar: View {
    let author: ProfileViewBasic
    var size: CGFloat = 32
    var avatarIdentifier = "timeline-avatar"
    /// Keep the profile and quick-follow actions on separate sibling buttons.
    var openProfile: (() -> Void)? = nil

    @Environment(SessionStore.self) private var session
    @State private var interactions = InteractionStore.shared

    private var following: Bool { interactions.followUri(for: author) != nil }
    private var showsBadge: Bool {
        session.isLoggedIn && interactions.canQuickFollow(author, viewer: session.activeDid)
    }
    /// The badge keeps a workable hit area without eating the avatar's own tap — held in
    /// proportion, so a 22pt avatar in a feed card isn't swallowed by its own plus.
    private var badgeHitArea: CGFloat { max(20, min(28, size * 0.7)) }
    private var badgeSize: CGFloat {
        openProfile == nil ? max(13, size * 0.4) : min(21, size * 0.5)
    }
    /// The hit area is wider than the plus itself, and centring it in there parked the plus most
    /// of the way into the picture. This pushes it back down into the corner, just proud of the
    /// edge, so the face stays visible.
    private var badgeOffset: CGFloat {
        let corner = openProfile != nil && size <= 32 ? 0.28 : 0.12
        return (badgeHitArea - badgeSize) / 2 + badgeSize * corner
    }

    @ViewBuilder private var picture: some View {
        if let openProfile {
            Button(action: openProfile) {
                AvatarView(url: author.avatar, size: size).contentShape(Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(author.name)
            .accessibilityIdentifier(avatarIdentifier)
        } else {
            AvatarView(url: author.avatar, size: size)
        }
    }

    var body: some View {
        picture
            .overlay(alignment: .bottomTrailing) {
                if showsBadge, let viewer = session.activeDid {
                    Button {
                        Task { @MainActor in
                            await interactions.follow(profile: author, viewer: viewer, session: session)
                        }
                    } label: {
                        Image(systemName: "plus")
                            .font(.system(size: badgeSize * 0.58, weight: .bold))
                            .foregroundStyle(openProfile == nil ? Color.white : Color(uiColor: .systemBackground))
                            .frame(width: badgeHitArea, height: badgeHitArea)
                            .background {
                                Circle().fill(openProfile == nil ? Color.accentColor : Color.primary)
                                    .frame(width: badgeSize, height: badgeSize)
                            }
                            .overlay {
                                Circle().strokeBorder(.background, lineWidth: 1.5)
                                    .frame(width: badgeSize, height: badgeSize)
                            }
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .offset(x: badgeOffset, y: badgeOffset)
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
    guard n >= 1_000 else { return String(n) }
    let thousands = n < 1_000_000
    let unit = thousands ? 1_000 : 1_000_000
    let suffix = thousands ? "K" : "M"
    let step = unit / 10
    // Avoid formatting and scanning a string for every counter in a feed.
    // Preserve printf's floating-point rounding at ties and extreme magnitudes.
    if n % step == step / 2 || n > 1_000_000_000_000_000 {
        return String(format: "%.1f", Double(n) / Double(unit)).replacingOccurrences(of: ".0", with: "") + suffix
    }
    let tenths = (n + step / 2) / step
    let whole = tenths / 10, digit = tenths % 10
    return digit == 0 ? "\(whole)\(suffix)" : "\(whole).\(digit)\(suffix)"
}

/// Network reachability banner (artsky OfflineIndicator parity).
@MainActor
@Observable
final class NetworkMonitor {
    static let shared = NetworkMonitor()
    private(set) var isOnline = true
    private var videoPath = false
    private var imagePath = false
    private(set) var powerAllowsPreloading = true
    var canPreloadVideo: Bool { videoPath && powerAllowsPreloading }
    var canPreloadImages: Bool { imagePath && powerAllowsPreloading }

    func refreshPower(_ info: ProcessInfo = .processInfo) {
        let allowed = !info.isLowPowerModeEnabled && info.thermalState.rawValue < ProcessInfo.ThermalState.serious.rawValue
        guard allowed != powerAllowsPreloading else { return }
        powerAllowsPreloading = allowed
        if !allowed { VideoWarmup.shared.releaseInactivePlayers() }
    }

    private let monitor = NWPathMonitor()

    init() {
        refreshPower()
        monitor.pathUpdateHandler = { [weak self] path in
            let online = path.status == .satisfied
            let images = online && !path.isConstrained
            let preload = images && path.usesInterfaceType(.wifi) && !path.isExpensive
            Task { @MainActor in
                self?.isOnline = online
                self?.videoPath = preload
                self?.imagePath = images
            }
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

extension View {
    /// Keep a short page centred while letting it rubber-band at either edge.
    func scrollablePlaceholder() -> some View {
        GeometryReader { viewport in
            ScrollView {
                self.frame(maxWidth: .infinity, minHeight: viewport.size.height)
            }
            .scrollBounceBehavior(.always, axes: .vertical)
        }
    }
}

/// An empty state that also supports pull to refresh.
struct RefreshablePlaceholder<Content: View>: View {
    let refresh: () async -> Void
    @ViewBuilder let content: Content

    var body: some View {
        content.scrollablePlaceholder()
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
        .scrollablePlaceholder()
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
        .scrollablePlaceholder()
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

/// Posts a text reply to `post` (as a child of it, keeping the thread's root). Used by
/// the thread composer and the one-column inline reply field.
enum PostReply {
    @MainActor
    static func send(_ raw: String, to post: PostView, session: SessionStore, forum: Bool = false) async throws {
        guard let did = session.activeDid else { return }
        let text = raw.trimmingCharacters(in: .whitespaces)
        guard !text.isEmpty else { return }
        let ticket = session.forum?.ticket(post.forumRoot)
        let rootRef = post.record?.reply?.root ?? StrongRef(uri: post.uri, cid: post.cid)
        let transport = session.transport
        let facets = await RichText.detectFacets(in: text) { handle in
            try? await BskyAPI.resolveHandle(transport, handle: handle)
        }
        var record: [String: JSONValue] = [
            "$type": .string("app.bsky.feed.post"),
            "text": .string(text),
            "createdAt": .string(isoNow()),
            "langs": .array(PostLanguages.current.map { .string($0) }),
            "reply": .object([
                "root": .object(["uri": .string(rootRef.uri), "cid": .string(rootRef.cid)]),
                "parent": .object(["uri": .string(post.uri), "cid": .string(post.cid)]),
            ]),
        ]
        if forum, let channel = post.discussionChannel { record["tags"] = .array([.string(channel)]) }
        if !facets.isEmpty, let data = try? JSONEncoder().encode(facets),
           let json = try? JSONDecoder().decode(JSONValue.self, from: data) {
            record["facets"] = json
        }
        guard session.activeDid == did else { throw CancellationError() }
        let sentAt = record["createdAt"]?.stringValue.flatMap(parseISODate) ?? Date()
        let created = try await session.withAuthRetry { [record] t in
            try await BskyAPI.createRecord(t, repo: did, collection: "app.bsky.feed.post",
                                           record: .object(record))
        }
        if let author = session.active, author.did == did {
            session.liveReplies.confirm(StrongRef(uri: created.uri, cid: created.cid), record: record, author: author)
        }
        session.watchAfterReply(ticket, account: did, reply: created.uri, sentAt: sentAt)
    }
}

/// A compact comment field that sits under a feed row. Send posts the reply; the photo
/// button hands off to the full composer with whatever is already typed.
struct QuickReplyBar: View {
    let post: PostView
    // The thread footer stays visible without opening the keyboard on scroll.
    var isForum = false
    var onSent: () -> Void = {}

    @Environment(SessionStore.self) private var session
    @Environment(Router.self) private var router
    @State private var text = ""
    @State private var busy = false
    @State private var error: String?
    @FocusState private var focused: Bool

    private var draft: String { text.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var canSend: Bool {
        !busy && !draft.isEmpty
    }
    private var needsReview: Bool {
        isForum && !ForumPostPlan.fits(draft)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                TextField(isForum ? "Write a reply…" : "Write a comment…", text: $text, axis: .vertical)
                    .focused($focused)
                    .accessibilityLabel(isForum ? "Reply to \(post.author.name)" : "Write a comment")
                    .disabled(busy)
                    .lineLimit(1...4)
                    .textFieldStyle(.plain)
                Button {
                    router.compose(replyingTo: post, text: text, forum: isForum)
                } label: {
                    Image(systemName: "photo.badge.plus")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .frame(width: 28, height: 28)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .disabled(busy)
                .accessibilityLabel("Reply with media")
                Button {
                    Task { await send() }
                } label: {
                    Group {
                        if busy {
                            SendingIndicator()
                        } else {
                            Image(systemName: "arrow.up.circle.fill")
                                .font(.title3)
                                .foregroundStyle(canSend ? Color.accentColor : Color.secondary.opacity(0.45))
                        }
                    }
                    .frame(width: 28, height: 28)
                    .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .disabled(!canSend)
                .accessibilityLabel(needsReview ? "Review post breaks" : (isForum ? "Send reply" : "Send comment"))
            }
            .padding(.leading, 12)
            .padding(.trailing, 4)
            .padding(.vertical, 8)
            .background(.quaternary.opacity(0.5), in: .rect(cornerRadius: 20))
            .clipShape(.rect(cornerRadius: 20))
            if needsReview {
                Button("Review Bluesky post breaks", systemImage: "text.insert") {
                    router.compose(replyingTo: post, text: text, forum: true)
                }.font(.caption.bold())
            }
            if let error {
                Text(error)
                    .font(.caption2)
                    .foregroundStyle(.red)
            }
        }
        .onAppear { if !isForum { focused = true } }
        .onChange(of: focused) { _, isFocused in
            // Scroll-to-dismiss (and any other blur) collapses the inline reply bar.
            if !isForum && !isFocused { onSent() }
        }
    }

    private func send() async {
        guard canSend, session.isLoggedIn else { return }
        if needsReview {
            router.compose(replyingTo: post, text: text, forum: true)
            return
        }
        error = nil
        busy = true
        defer { busy = false }
        do {
            try await PostReply.send(isForum ? draft : text, to: post, session: session, forum: isForum)
            text = ""
            focused = false
            onSent()
        } catch {
            self.error = friendlyError(error)
        }
    }
}
