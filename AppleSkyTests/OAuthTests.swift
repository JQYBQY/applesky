import Testing
import Foundation
import CryptoKit
@testable import AppleSky

struct OAuthCryptoTests {

    // RFC 7636 appendix B test vector.
    @Test func pkceChallengeMatchesRFCVector() {
        let verifier = "dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk"
        #expect(DPoP.pkceChallenge(for: verifier) == "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM")
    }

    @Test func pkceVerifierLengthAndCharset() {
        let v = DPoP.pkceVerifier()
        #expect(v.count >= 43 && v.count <= 128)
        #expect(v.allSatisfy { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" })
    }

    @Test func dpopProofStructureAndSignature() throws {
        let key = P256.Signing.PrivateKey()
        let url = URL(string: "https://bsky.social/oauth/par?foo=bar#frag")!
        let jwt = DPoP.proof(key: key, htm: "POST", htu: url, accessToken: "tok123", nonce: "n1")
        let parts = jwt.split(separator: ".").map(String.init)
        #expect(parts.count == 3)

        func decode(_ s: String) throws -> [String: Any] {
            var b64 = s.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
            while b64.count % 4 != 0 { b64 += "=" }
            let data = Data(base64Encoded: b64)!
            return try JSONSerialization.jsonObject(with: data) as! [String: Any]
        }

        let header = try decode(parts[0])
        #expect(header["typ"] as? String == "dpop+jwt")
        #expect(header["alg"] as? String == "ES256")
        let jwk = header["jwk"] as! [String: String]
        #expect(jwk["kty"] == "EC" && jwk["crv"] == "P-256")
        #expect(jwk["x"] != nil && jwk["y"] != nil)

        let payload = try decode(parts[1])
        #expect(payload["htm"] as? String == "POST")
        // Query and fragment must be stripped from htu.
        #expect(payload["htu"] as? String == "https://bsky.social/oauth/par")
        #expect(payload["nonce"] as? String == "n1")
        #expect(payload["jti"] != nil)
        // ath = b64url(sha256(access token))
        let expectedAth = DPoP.b64url(Data(SHA256.hash(data: Data("tok123".utf8))))
        #expect(payload["ath"] as? String == expectedAth)

        // Signature verifies with the embedded public key over header.payload.
        var sig64 = parts[2].replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while sig64.count % 4 != 0 { sig64 += "=" }
        let sigData = Data(base64Encoded: sig64)!
        let signature = try P256.Signing.ECDSASignature(rawRepresentation: sigData)
        let signed = Data((parts[0] + "." + parts[1]).utf8)
        #expect(key.publicKey.isValidSignature(signature, for: signed))
    }

    @Test func nonceStoreTracksPerOrigin() {
        let store = DPoPNonceStore()
        let bsky = URL(string: "https://bsky.social/oauth/token")!
        let pds = URL(string: "https://shimeji.us-east.host.bsky.network/xrpc/x")!
        #expect(store.nonce(for: bsky) == nil)
        let resp = HTTPURLResponse(url: bsky, statusCode: 200, httpVersion: nil,
                                   headerFields: ["DPoP-Nonce": "abc"])!
        store.update(from: resp, url: bsky)
        #expect(store.nonce(for: bsky) == "abc")
        #expect(store.nonce(for: URL(string: "https://bsky.social/other")!) == "abc") // same origin
        #expect(store.nonce(for: pds) == nil) // different origin
    }

    @Test func accountKeychainRoundTripWithOAuthFields() throws {
        let key = P256.Signing.PrivateKey()
        let account = Account(did: "did:plc:test", handle: "test.bsky.social",
                              pds: URL(string: "https://pds.example")!,
                              accessJwt: "a", refreshJwt: "r", avatar: nil,
                              authType: .oauth, dpopKey: key.rawRepresentation,
                              tokenEndpoint: URL(string: "https://bsky.social/oauth/token"),
                              issuer: URL(string: "https://bsky.social"))
        let data = try JSONEncoder().encode([account])
        let decoded = try JSONDecoder().decode([Account].self, from: data)
        #expect(decoded.first?.isOAuth == true)
        #expect(decoded.first?.dpopKey == key.rawRepresentation)
        if case .dpop(let token, let keyData) = decoded.first!.transportAuth {
            #expect(token == "a" && keyData == key.rawRepresentation)
        } else {
            Issue.record("expected dpop transport auth")
        }
        // Legacy JSON without the new fields still decodes (app-password default).
        let legacy = #"[{"did":"did:plc:x","handle":"h","pds":"https://bsky.social","accessJwt":"a","refreshJwt":"r"}]"#
        let old = try JSONDecoder().decode([Account].self, from: Data(legacy.utf8))
        #expect(old.first?.isOAuth == false)
    }

    @Test func callbackSchemeDerivedFromRedirectURI() {
        #expect(ATOAuth.Config.production.callbackScheme == "io.github.x1nn1x")
    }
}
