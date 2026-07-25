import Foundation
import CryptoKit

/// DPoP (RFC 9449) for AT Protocol OAuth: ES256 proof JWTs bound to a per-account
/// P-256 key that never leaves the device (stored only inside the Keychain account record).
enum DPoP {

    static func privateKey(_ raw: Data) throws -> P256.Signing.PrivateKey {
        try P256.Signing.PrivateKey(rawRepresentation: raw)
    }

    // MARK: Base64url

    static func b64url(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    // MARK: JWK

    /// Public JWK for a P-256 key: raw representation is x||y (32 bytes each).
    static func jwk(for key: P256.Signing.PrivateKey) -> [String: String] {
        let raw = key.publicKey.rawRepresentation
        return [
            "kty": "EC",
            "crv": "P-256",
            "x": b64url(raw.prefix(32)),
            "y": b64url(raw.suffix(32)),
        ]
    }

    // MARK: Proof JWT

    /// Build a DPoP proof for one HTTP request.
    /// - Parameters:
    ///   - htu: full request URL (query/fragment are stripped per RFC 9449)
    ///   - accessToken: when calling a resource server, binds the proof via `ath`
    ///   - nonce: latest server-issued DPoP nonce, if any
    static func proof(key: P256.Signing.PrivateKey, htm: String, htu: URL,
                      accessToken: String? = nil, nonce: String? = nil) -> String {
        var comps = URLComponents(url: htu, resolvingAgainstBaseURL: false)!
        comps.query = nil
        comps.fragment = nil

        let header: [String: Any] = [
            "typ": "dpop+jwt",
            "alg": "ES256",
            "jwk": jwk(for: key),
        ]
        var payload: [String: Any] = [
            "jti": UUID().uuidString,
            "htm": htm,
            "htu": comps.string ?? htu.absoluteString,
            "iat": Int(Date().timeIntervalSince1970),
        ]
        if let nonce { payload["nonce"] = nonce }
        if let accessToken {
            payload["ath"] = b64url(Data(SHA256.hash(data: Data(accessToken.utf8))))
        }

        let signingInput = encodeSegment(header) + "." + encodeSegment(payload)
        // CryptoKit's rawRepresentation is r||s — exactly the JWS ES256 signature format.
        let signature = try! key.signature(for: Data(signingInput.utf8))
        return signingInput + "." + b64url(signature.rawRepresentation)
    }

    private static func encodeSegment(_ obj: [String: Any]) -> String {
        let data = try! JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys])
        return b64url(data)
    }

    // MARK: PKCE

    static func pkceVerifier() -> String {
        var bytes = [UInt8](repeating: 0, count: 48)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        return b64url(Data(bytes))
    }

    static func pkceChallenge(for verifier: String) -> String {
        b64url(Data(SHA256.hash(data: Data(verifier.utf8))))
    }

    static func randomState() -> String {
        var bytes = [UInt8](repeating: 0, count: 24)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        return b64url(Data(bytes))
    }
}

/// Latest DPoP nonce per server origin (auth server and resource server each rotate their own).
final class DPoPNonceStore: @unchecked Sendable {
    static let shared = DPoPNonceStore()
    private let lock = NSLock()
    private var nonces: [String: String] = [:]

    private func origin(of url: URL) -> String {
        "\(url.scheme ?? "https")://\(url.host() ?? "")"
    }

    func nonce(for url: URL) -> String? {
        lock.lock(); defer { lock.unlock() }
        return nonces[origin(of: url)]
    }

    func update(from response: URLResponse?, url: URL) {
        guard let http = response as? HTTPURLResponse,
              let nonce = http.value(forHTTPHeaderField: "DPoP-Nonce") else { return }
        lock.lock(); defer { lock.unlock() }
        nonces[origin(of: url)] = nonce
    }
}
