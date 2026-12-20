import SwiftUI

struct FeedPreset: Identifiable, Codable, Sendable {
    var id = UUID()
    var name: String
    var home: [FeedMixEntry]
    var reels: [FeedMixEntry]
    var frequencies: [UUID: Int]
    var mixIn: Bool
    var strength: Int
    var layout: CardViewMode
    var media: MediaMode

    @MainActor init(name: String, settings: AppSettings, preferences: Preferences) {
        self.name = name
        home = settings.activeFeeds
        reels = settings.onePostMix
        frequencies = Dictionary(preferences.interests.map { ($0.id, $0.frequency) }, uniquingKeysWith: { a, _ in a })
        mixIn = preferences.mixIn
        strength = preferences.strength
        layout = settings.cardView
        media = settings.mediaMode
    }

    @MainActor func apply(to settings: AppSettings, library: DiscoveryLibrary) {
        settings.restoreMix(home: home, reels: reels)
        settings.cardView = layout
        settings.mediaMode = media
        var next = library.prefs
        next.strength = strength
        next.mixIn = mixIn
        for i in next.interests.indices { next.interests[i].frequency = frequencies[next.interests[i].id] ?? 0 }
        library.prefs = next
        library.revision += 1
        library.changedPreset += 1
    }
}

struct PresetsView: View {
    @Environment(AppSettings.self) private var settings
    @Environment(\.dismiss) private var dismiss
    @State private var library = DiscoveryLibrary.shared
    @State private var title = ""
    var body: some View {
        let presets = library.prefs.presets ?? []
        List {
            Section {
                TextField("Preset name", text: $title)
                Button("Save current mix", systemImage: "plus.circle") {
                    let preset = FeedPreset(name: title.trimmingCharacters(in: .whitespacesAndNewlines),
                                            settings: settings, preferences: library.prefs)
                    library.prefs.presets = [preset] + presets
                    title = ""
                }.disabled(title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            } footer: {
                Text("Saves Home and Reels feeds, weights, layout, post filter and interest frequencies. Later interests stay in your library with Home frequency off when applying this preset.")
            }
            Section("Tap to apply") {
                ForEach(presets) { preset in
                    Button { preset.apply(to: settings, library: library); dismiss() } label: {
                        VStack(alignment: .leading, spacing: 5) {
                            Text(preset.name).font(.headline)
                            Text(preset.home.map(\.source.label).joined(separator: " · ") + " · " + preset.layout.label)
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }.onDelete { library.prefs.presets?.remove(atOffsets: $0) }
            }
        }.navigationTitle("Feed presets")
    }
}
