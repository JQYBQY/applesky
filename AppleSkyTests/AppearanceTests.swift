import Foundation
import SwiftUI
import Testing
@testable import AppleSky

@MainActor
struct AppearanceTests {
    @Test func themeChoicesFollowSystemOrPersistAnOverride() throws {
        let name = "theme-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let settings = AppSettings(defaults: defaults)
        #expect(settings.theme == .system)
        #expect(ThemeMode.allCases.map(\.label) == ["Auto", "Light", "Dark"])
        for (mode, scheme) in [(ThemeMode.light, ColorScheme.light as ColorScheme?),
                               (.dark, .dark), (.system, nil)] {
            settings.theme = mode
            let restored = AppSettings(defaults: defaults)
            #expect(restored.theme == mode)
            #expect(restored.theme.colorScheme == scheme)
        }
        #expect(defaults.string(forKey: "theme") == "system")
    }

    @Test func defaultAndInvalidAccentsAreBlue() throws {
        let name = "appearance-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        #expect(AppSettings(defaults: defaults).accent == .blue)
        defaults.set("unknown", forKey: "appAccent")
        #expect(AppSettings(defaults: defaults).accent == .blue)
    }

    @Test func accentSurvivesRelaunchAndAccountChanges() throws {
        let name = "appearance-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let settings = AppSettings(defaults: defaults)
        settings.theme = .dark
        for option in AppAccent.allCases {
            settings.accent = option
            settings.accountDid = "did:plc:sample"
            #expect(settings.accent == option)
            settings.accountDid = nil
            let restored = AppSettings(defaults: defaults)
            #expect(restored.accent == option)
            #expect(restored.theme == .dark)
        }
    }
}
