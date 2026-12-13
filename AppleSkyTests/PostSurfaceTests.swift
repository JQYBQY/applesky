import SwiftUI
import Testing
@testable import AppleSky

struct PostSurfaceTests {
    @Test(arguments: [ColorScheme.light, .dark])
    func cardsStayLighterThanGaps(_ scheme: ColorScheme) {
        var environment = EnvironmentValues()
        environment.colorScheme = scheme
        func brightness(_ surface: PostSurface) -> Float {
            let color = surface.resolve(in: environment).resolve(in: environment)
            #expect(color.opacity == 1)
            #expect(abs(color.red - color.green) < 0.001)
            #expect(abs(color.green - color.blue) < 0.001)
            return color.red
        }
        let read = brightness(.readCard)
        #expect(read - brightness(.backdrop) > 0.05)
        #expect(brightness(.card) > read)
    }
}
