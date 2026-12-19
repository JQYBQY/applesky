import Foundation

/// Mute is an app setting, not a per-video one: turning it off on one video leaves it off
/// for the next, until something turns it back on.
@MainActor
@Observable
final class VideoMute {
    static let shared = VideoMute()

    private let defaults: UserDefaults
    var muted: Bool {
        didSet { defaults.set(muted, forKey: "videosMuted") }
    }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        // Focused videos start with sound unless the user explicitly muted one.
        // Autoplaying feed previews use a separate, always-muted player.
        muted = defaults.bool(forKey: "videosMuted")
    }
}
