import Foundation

/// Only explicitly prefixed handles can be looked up while typing. A bare
/// prefix might be part of a private email address, even before the @ arrives.
struct LoginIdentifier {
    let value: String
    let isEmail: Bool
    let email: String?
    let suggestionQuery: String?

    init(_ raw: String?) {
        var input = raw?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let explicitHandle = input.hasPrefix("@")
        if explicitHandle { input.removeFirst() }
        isEmail = input.contains("@")
        value = isEmail ? "" : input
        let parts = input.split(separator: "@", omittingEmptySubsequences: false)
        email = parts.count == 2 && !explicitHandle && !parts[0].isEmpty &&
            parts[1].contains(".") && !parts[1].hasPrefix(".") && !parts[1].hasSuffix(".") &&
            !parts[1].contains("..") &&
            !input.contains(where: { $0.isWhitespace || $0.isNewline }) ? input : nil
        suggestionQuery = explicitHandle && !isEmail && input.count >= 2 &&
            !input.hasPrefix("did:") ? input.lowercased() : nil
    }

    enum Route: Equatable {
        case oauth(String?)
        case email(String)
        case incompleteEmail
    }

    var route: Route {
        if let email { return .email(email) }
        if isEmail { return .incompleteEmail }
        return .oauth(value.isEmpty ? nil : value)
    }
}

/// The only destination for credentials entered in the email form.
/// Keep credentials out of URL parameters, public handle lookups and OAuth.
enum HostedEmailLogin {
    static let endpoint = URL(string: "https://bsky.social/xrpc/com.atproto.server.createSession")!

    enum Failure: LocalizedError, Equatable {
        case invalidEmail, missingPassword, verificationRequired, invalidCode, expiredCode, rejected, limited, unavailable

        var errorDescription: String? {
            switch self {
            case .invalidEmail: "Enter a complete email address."
            case .missingPassword: "Enter your Bluesky password."
            case .verificationRequired: "Enter the verification code Bluesky emailed you."
            case .invalidCode: "That code is incorrect. Check the email and try again."
            case .expiredCode: "That code expired. Tap Sign in to request a new one."
            case .rejected: "Check your email and password, then try again."
            case .limited: "Too many attempts. Wait a few minutes before signing in again."
            case .unavailable: "Bluesky sign-in is unavailable. Try again later."
            }
        }
    }

    static func request(email: String, password: String, code: String) throws -> URLRequest {
        struct Input: Encodable {
            let identifier: String
            let password: String
            let authFactorToken: String?
        }
        guard case .email(let address) = LoginIdentifier(email).route else { throw Failure.invalidEmail }
        // Passwords are opaque. Preserve case, punctuation and surrounding whitespace.
        guard !password.isEmpty else { throw Failure.missingPassword }
        var token = code.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        if token.wholeMatch(of: /[A-Z0-9]{10}/) != nil {
            token.insert("-", at: token.index(token.startIndex, offsetBy: 5))
        }
        var request = URLRequest(url: endpoint, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 30)
        request.httpMethod = "POST"
        request.httpShouldHandleCookies = false
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("no-store", forHTTPHeaderField: "Cache-Control")
        request.httpBody = try JSONEncoder().encode(Input(identifier: address, password: password,
                                                         authFactorToken: token.isEmpty ? nil : token))
        return request
    }

    static func check(_ response: URLResponse, data: Data) throws {
        struct WireError: Decodable { let error: String }
        guard let http = response as? HTTPURLResponse, http.url == endpoint else { throw Failure.unavailable }
        switch http.statusCode {
        case 200: return
        case 429: throw Failure.limited
        case 400, 401, 403:
            switch (try? JSONDecoder().decode(WireError.self, from: data))?.error {
            case "AuthFactorTokenRequired": throw Failure.verificationRequired
            case "InvalidToken": throw Failure.invalidCode
            case "ExpiredToken": throw Failure.expiredCode
            default: throw Failure.rejected
            }
        default: throw Failure.unavailable
        }
    }
}
