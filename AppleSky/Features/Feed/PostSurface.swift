import SwiftUI

/// Keep the gaps darker than both card states, including when the app overrides
/// the device theme. Only the surface changes when a post is read.
enum PostSurface: ShapeStyle {
    case backdrop, readCard, card

    func resolve(in environment: EnvironmentValues) -> Color {
        let increased = environment.colorSchemeContrast == .increased
        let white: Double = switch (environment.colorScheme, self) {
        case (.dark, .backdrop): increased ? 0 : 0.055
        case (.dark, .readCard): increased ? 0.16 : 0.12
        case (.dark, .card): increased ? 0.20 : 0.15
        case (_, .backdrop): increased ? 0.82 : 0.91
        case (_, .readCard): 0.97
        case (_, .card): 1
        }
        return Color(white: white)
    }
}
