import Foundation

/// Mute is an app setting, not a per-video one: turning it off on one video leaves it off
/// for the next, until something turns it back on.
@MainActor
@Observable
final class VideoMute {
    static let shared = VideoMute()

    var muted: Bool {
        didSet { UserDefaults.standard.set(muted, forKey: "videosMuted") }
    }

    init() {
        if UserDefaults.standard.object(forKey: "videosMuted") == nil {
            muted = true
        } else {
            muted = UserDefaults.standard.bool(forKey: "videosMuted")
        }
    }
}
