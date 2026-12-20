import SwiftUI

struct SendingIndicator: View {
    var body: some View {
        Image(systemName: "arrow.up.circle.fill").font(.title2).foregroundStyle(.blue)
            .symbolEffect(.bounce.up, options: .repeating)
            .accessibilityLabel("Sending")
    }
}

struct ReplyUpdatesButton: View {
    let count: Int
    let show: () -> Void
    var body: some View {
        Button(action: show) {
            Label(count == 1 ? "1 new reply" : "\(count) new replies", systemImage: "bubble.left.and.bubble.right.fill")
                .font(.subheadline.bold()).padding(.vertical, 4)
        }
        .buttonStyle(.borderedProminent).buttonBorderShape(.capsule).padding(.top, 8)
    }
}
