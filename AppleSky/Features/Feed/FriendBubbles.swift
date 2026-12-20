import SwiftUI
import UIKit

/// A mutual (follow each other) who liked or reposted the post you're looking at.
struct FriendEngagement: Identifiable, Hashable, Sendable {
    enum Kind: Hashable, Sendable { case like, repost }

    var profile: ProfileViewBasic
    var kind: Kind
    var id: String { "\(profile.did)-\(kind == .like ? "like" : "repost")" }
}

/// Samples recent likes/reposts and keeps mutuals. Same approach as Bluesky's known-likers
/// prototype: one page of each endpoint (max 100), filtered client-side.
enum FriendEngagements {
    /// Cap is generous; the overlay shrinks bubbles as the count grows.
    static let maxBubbles = 8

    /// A missing count is unknown. Only a confirmed zero can skip the request.
    static func needsPage(count: Int?) -> Bool { count != 0 }

    @MainActor
    static func load(for post: PostView, session: SessionStore,
                     limit: Int = FriendEngagements.maxBubbles) async -> [FriendEngagement] {
        guard !Task.isCancelled, limit > 0, session.isLoggedIn, let me = session.activeDid else { return [] }
        let uri = post.uri
        let checkLikes = needsPage(count: post.likeCount)
        let checkReposts = needsPage(count: post.repostCount)
        guard checkLikes || checkReposts else { return [] }
        let key = EmptyFriendActivity.Key(uri: uri, cid: post.cid, likes: post.likeCount,
                                          reposts: post.repostCount, generation: session.generation)
        guard !session.emptyFriendActivity.contains(key) else { return [] }
        async let likesPage = checkLikes ? try? session.withAuthRetry { t in try await BskyAPI.likes(t, uri: uri) } : nil
        async let repostsPage = checkReposts ? try? session.withAuthRetry { t in try await BskyAPI.repostedBy(t, uri: uri) } : nil
        let likes = await likesPage?.likes
        let reposts = await repostsPage?.repostedBy
        guard !Task.isCancelled, session.activeDid == me, session.generation == key.generation else { return [] }

        var seen = Set<String>()
        var out: [FriendEngagement] = []
        func consider(_ profile: ProfileViewBasic, kind: FriendEngagement.Kind) {
            guard profile.did != me else { return }
            guard isMutual(profile) else { return }
            guard seen.insert(profile.did).inserted else { return }
            out.append(FriendEngagement(profile: profile, kind: kind))
        }
        for like in likes ?? [] {
            consider(like.actor, kind: .like)
            if out.count == limit { return out }
        }
        for actor in reposts ?? [] {
            consider(actor, kind: .repost)
            if out.count == limit { break }
        }
        if out.isEmpty, !checkLikes || likes != nil, !checkReposts || reposts != nil {
            session.emptyFriendActivity.record(key)
        }
        return out
    }

    /// Follow each other — `viewer.following` and `viewer.followedBy` both set.
    private static func isMutual(_ profile: ProfileViewBasic) -> Bool {
        let v = profile.viewer
        guard v?.following != nil, v?.followedBy != nil else { return false }
        if v?.muted == true { return false }
        if v?.blocking != nil || v?.blockedBy == true { return false }
        return true
    }
}

/// Layout metrics that shrink as more friends show up, with enough gaps to tap one cleanly.
enum FriendBubbleMetrics {
    /// Diameter — smaller than Instagram's ~44pt bubbles; tightens further with a crowd.
    static func size(count: Int) -> CGFloat {
        switch count {
        case ...2: return 32
        case 3: return 28
        case 4, 5: return 24
        default: return 22
        }
    }

    /// Center-to-center spacing — always a bit more than the diameter so rings don't eat taps.
    static func spacing(count: Int) -> CGFloat {
        size(count: count) + (count >= 5 ? 10 : 8)
    }

    static func clusterSize(count: Int) -> CGSize {
        guard count > 0 else { return .zero }
        let n = CGFloat(count)
        let step = spacing(count: count)
        // One loose row with a slight vertical stagger — width grows with count.
        return CGSize(width: size(count: count) + (n - 1) * step + 8,
                      height: size(count: count) + 18)
    }

    static func restOffset(index: Int, count: Int) -> CGSize {
        let step = spacing(count: count)
        let x = CGFloat(index) * step
        // Alternate up/down so neighbors aren't stacked on the same tap line.
        let y: CGFloat = index % 2 == 0 ? 0 : -10
        return CGSize(width: x, height: y)
    }

    static func badgeSize(count: Int) -> CGFloat {
        size(count: count) >= 28 ? 9 : 7
    }
}

/// Instagram-style floating avatars of mutuals who engaged with this post.
struct FriendBubblesOverlay: View {
    let friends: [FriendEngagement]
    /// Off while the post isn't on screen, comments are open, or a reply sheet is up —
    /// no reason to keep animating then.
    var animating = true
    let onTap: (FriendEngagement) -> Void
    let onDismissAll: () -> Void

    var body: some View {
        let count = friends.count
        let cluster = FriendBubbleMetrics.clusterSize(count: count)
        ZStack(alignment: .topLeading) {
            ForEach(friends.enumerated(), id: \.element.id) { index, friend in
                FriendBubble(friend: friend, index: index, count: count,
                             animating: animating,
                             onTap: { onTap(friend) },
                             onFlickAway: onDismissAll)
            }
        }
        .frame(width: cluster.width, height: cluster.height, alignment: .topLeading)
    }
}

private struct FriendBubble: View {
    let friend: FriendEngagement
    let index: Int
    let count: Int
    let animating: Bool
    let onTap: () -> Void
    let onFlickAway: () -> Void

    @State private var drag: CGSize = .zero
    @State private var dragging = false

    private var size: CGFloat { FriendBubbleMetrics.size(count: count) }
    private var rest: CGSize { FriendBubbleMetrics.restOffset(index: index, count: count) }
    private var amp: CGFloat { count >= 5 ? 2 : 3 }

    /// Hit target stays a little larger than the drawn bubble so a tight pack is still tappable.
    private var hitSlop: CGFloat { max(36, size + 8) }

    var body: some View {
        let content = bubbleChrome
            .frame(width: hitSlop, height: hitSlop)
            .contentShape(Circle())
            .onTapGesture(perform: onTap)
            .highPriorityGesture(
                DragGesture(minimumDistance: 6)
                    .onChanged { value in
                        dragging = true
                        drag = value.translation
                    }
                    .onEnded { value in
                        dragging = false
                        let thrown = hypot(value.predictedEndTranslation.width,
                                           value.predictedEndTranslation.height) > 160
                            || hypot(value.translation.width, value.translation.height) > 110
                        if thrown {
                            onFlickAway()
                        } else {
                            withAnimation(.smooth(duration: 0.25)) { drag = .zero }
                        }
                    }
            )
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(accessibilityLabel)
            .accessibilityAddTraits(.isButton)
            .accessibilityAction(named: "Message") { onTap() }
            .accessibilityAction(named: "Hide") { onFlickAway() }
            .zIndex(dragging ? 10 : Double(index))

        Group {
            if animating {
                // Two-phase ease, not a 30 Hz clock — SwiftUI interpolates between rests.
                PhaseAnimator([false, true]) { up in
                    content.offset(x: rest.width + drag.width + (up ? amp : -amp * 0.6),
                                   y: rest.height + drag.height + (up ? -(amp + 1) : amp * 0.5))
                } animation: { _ in
                    .easeInOut(duration: 1.35 + Double(index) * 0.11)
                }
            } else {
                content.offset(x: rest.width + drag.width, y: rest.height + drag.height)
            }
        }
    }

    private var bubbleChrome: some View {
        ZStack(alignment: .bottomTrailing) {
            AvatarView(url: friend.profile.avatar, size: size)
                .overlay(Circle().strokeBorder(.white, lineWidth: count >= 5 ? 1.25 : 1.5))
                .shadow(color: .black.opacity(0.35), radius: 3, y: 1)
            badge
                .offset(x: 1, y: 1)
        }
    }

    @ViewBuilder
    private var badge: some View {
        let s = FriendBubbleMetrics.badgeSize(count: count)
        Image(systemName: friend.kind == .like ? "heart.fill" : "arrow.2.squarepath")
            .font(.system(size: s, weight: .bold))
            .foregroundStyle(.white)
            .padding(s >= 9 ? 3.5 : 2.5)
            .background(friend.kind == .like ? Color.pink : Color.green, in: Circle())
            .overlay(Circle().strokeBorder(.white, lineWidth: 1.25))
    }

    private var accessibilityLabel: String {
        let name = friend.profile.name
        return friend.kind == .like ? "\(name) liked this" : "\(name) reposted this"
    }
}

/// Compact DM composer after tapping a bubble — docks above the keyboard, not a full sheet.
struct FriendBubbleReplyBar: View {
    let friend: FriendEngagement
    let post: PostView
    let bottomInset: CGFloat
    // Only a mounted reply composer needs keyboard notifications.
    @State private var keyboard = KeyboardBackdrop()
    var onOpenProfile: () -> Void = {}
    var onClose: () -> Void
    var onSent: () -> Void

    @Environment(SessionStore.self) private var session
    @State private var text = ""
    @State private var sending = false
    @State private var error: String?
    @FocusState private var focused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                Button(action: onOpenProfile) {
                    ZStack(alignment: .bottomTrailing) {
                        AvatarView(url: friend.profile.avatar, size: 32)
                        Image(systemName: friend.kind == .like ? "heart.fill" : "arrow.2.squarepath")
                            .font(.system(size: 7, weight: .bold))
                            .foregroundStyle(.white)
                            .padding(2.5)
                            .background(friend.kind == .like ? Color.pink : Color.green, in: Circle())
                            .offset(x: 2, y: 2)
                    }
                }
                .buttonStyle(.plain)
                .accessibilityLabel("View \(friend.profile.name)'s profile")

                headline
                    .font(.subheadline)
                    .foregroundStyle(.white)
                    .lineLimit(2)
                Spacer(minLength: 0)
                Button(action: onClose) {
                    Image(systemName: "xmark")
                        .font(.system(size: 12, weight: .bold))
                        .foregroundStyle(.white.opacity(0.7))
                        .frame(width: 28, height: 28)
                        .background(Color.white.opacity(0.12), in: Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Close")
            }

            HStack(spacing: 8) {
                TextField("Reply to \(friend.profile.name)…", text: $text, axis: .vertical)
                    .focused($focused)
                    .lineLimit(1...4)
                    .textFieldStyle(.plain)
                    .foregroundStyle(.white)
                    .tint(.accentColor)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Button {
                    Task { await send() }
                } label: {
                    if sending {
                        ProgressView().controlSize(.small).tint(.white)
                    } else {
                        Image(systemName: "arrow.up.circle.fill")
                            .font(.title2)
                            .foregroundStyle(canSend ? Color.accentColor : Color.white.opacity(0.35))
                    }
                }
                .disabled(!canSend)
                .accessibilityLabel("Send")
            }
            .padding(.leading, 14)
            .padding(.trailing, 8)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity)
            .background(Color.white.opacity(0.12), in: Capsule())

            if let error {
                Text(error).font(.caption).foregroundStyle(.red)
            }
        }
        .padding(.horizontal, 14)
        .padding(.top, 10)
        .padding(.bottom, 10)
        .frame(maxWidth: .infinity)
        .background(Color(white: 0.14).ignoresSafeArea(edges: .bottom))
        .padding(.bottom, keyboard.height > 0 ? keyboard.height : bottomInset)
        .onAppear { focused = true }
    }

    private var headline: Text {
        let action = friend.kind == .like ? " liked this post." : " reposted this post."
        return Text("\(Text(friend.profile.name).fontWeight(.semibold))\(Text(action).foregroundStyle(.white.opacity(0.65)))")
    }

    private var canSend: Bool {
        !sending && !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private func send() async {
        let body = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !body.isEmpty else { return }
        sending = true
        defer { sending = false }
        do {
            let quote = StrongRef(uri: post.uri, cid: post.cid)
            _ = try await session.withChatRetry { [did = friend.profile.did] t in
                let convo = try await BskyAPI.convoForMembers(t, members: [did])
                return try await BskyAPI.sendMessage(t, convoId: convo.id, text: body,
                                                     quoting: quote, replyTo: nil)
            }
            text = ""
            onSent()
            onClose()
        } catch {
            self.error = friendlyError(error)
        }
    }
}

/// Tracks the keyboard so a bottom composer can sit flush on it inside views that ignore
/// the safe area (Flow's pager).
@MainActor
@Observable
final class KeyboardBackdrop {
    private(set) var height: CGFloat = 0
    @ObservationIgnored nonisolated(unsafe) private var observer: NSObjectProtocol?

    init() {
        observer = NotificationCenter.default.addObserver(
            forName: UIResponder.keyboardWillChangeFrameNotification, object: nil, queue: .main
        ) { [weak self] note in
            let frame = note.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect
            let duration = (note.userInfo?[UIResponder.keyboardAnimationDurationUserInfoKey] as? Double) ?? 0.25
            Task { @MainActor in self?.update(frame: frame, duration: duration) }
        }
    }

    deinit {
        if let observer { NotificationCenter.default.removeObserver(observer) }
    }

    private func update(frame: CGRect?, duration: Double) {
        guard let frame,
              let window = UIApplication.shared.connectedScenes
                .compactMap({ $0 as? UIWindowScene })
                .flatMap(\.windows)
                .first(where: \.isKeyWindow)
        else {
            height = 0
            return
        }
        let overlap = max(0, window.bounds.maxY - frame.minY)
        withAnimation(.easeOut(duration: duration)) {
            height = overlap
        }
    }
}
