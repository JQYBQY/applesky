import Foundation

/// Email belongs on the provider's page, never in public handle lookup or login_hint.
struct LoginIdentifier {
    let value: String
    let isEmail: Bool

    init(_ raw: String?) {
        var input = raw?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if input.hasPrefix("@") { input.removeFirst() }
        isEmail = input.contains("@")
        value = isEmail ? "" : input
    }
}
