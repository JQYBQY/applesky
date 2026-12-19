import Foundation
import CryptoKit

/// AT Protocol OAuth (https://atproto.com/specs/oauth): identity resolution → authorization
/// server discovery → PAR → browser authorization → DPoP-bound token exchange → refresh.
/// Public client (no secret); all security is PKCE + DPoP + exact redirect matching.
enum ATOAuth {

    struct Config: Sendable {
        /// URL of the hosted client-metadata.json — this IS the app's OAuth identity.
        var clientId: String
        /// Custom-scheme redirect; scheme must be the client_id host in reverse-domain form.
        var redirectURI: String
        var scope: String

        var callbackScheme: String { String(redirectURI.prefix(while: { $0 != ":" })) }

        static let production = Config(
            clientId: "https://jqybqy.github.io/applesky/client-metadata.json",
            redirectURI: "io.github.jqybqy:/oauth/callback",
            scope: "atproto transition:generic transition:chat.bsky"
        )
    }

    struct AuthServer: Sendable {
        var issuer: URL
        var authorizationEndpoint: URL
        var tokenEndpoint: URL
        var parEndpoint: URL
    }

    /// Everything needed to finish the flow after the browser redirect.
    struct PendingAuth: Sendable {
        var authorizeURL: URL
        var state: String
        var pkceVerifier: String
        var dpopKey: Data          // P256 raw representation
        var server: AuthServer
        var expectedDid: String?   // when login started from a handle
        var pdsURL: URL
    }

    struct TokenResponse: Decodable, Sendable {
        var access_token: String
        var refresh_token: String?
        var token_type: String
        var expires_in: Int?
        var scope: String?
        var sub: String?

        func validate(expectedDid: String?) throws {
            guard token_type.lowercased() == "dpop", !access_token.isEmpty,
                  scope?.split(separator: " ").contains("atproto") == true else {
                throw OAuthError.serverError("Invalid AT Protocol token response.")
            }
            if let expectedDid, sub != expectedDid { throw OAuthError.identityMismatch }
        }
    }

    enum OAuthError: LocalizedError {
        case handleNotFound(String)
        case discoveryFailed(String)
        case badCallback(String)
        case serverError(String)
        /// The token endpoint refused the grant: the refresh token is expired, revoked or replayed.
        case invalidGrant(String)
        case identityMismatch

        var errorDescription: String? {
            switch self {
            case .handleNotFound(let h): "Couldn't find @\(h) — check the handle."
            case .discoveryFailed(let m): "OAuth discovery failed: \(m)"
            case .badCallback(let m): "Sign-in was interrupted: \(m)"
            case .serverError(let m): m
            case .invalidGrant(let m): m
            case .identityMismatch: "Identity check failed — the server returned tokens for a different account."
            }
        }
    }

    // MARK: Discovery

    /// Discovery must answer directly. Never forward PAR or token form bodies to a redirect.
    final class NoRedirects: NSObject, URLSessionTaskDelegate {
        static let shared = NoRedirects()

        func urlSession(_ session: URLSession, task: URLSessionTask,
                        willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest) async -> URLRequest? { nil }
    }

    /// PDS base URL → its authorization server metadata.
    static func discoverAuthServer(forPDS pds: URL) async throws -> AuthServer {
        // 1. Protected resource metadata names the authorization server(s).
        let prURL = pds.appending(path: "/.well-known/oauth-protected-resource")
        struct PR: Decodable {
            var resource: String
            var authorization_servers: [String]
        }
        let (prData, prResp) = try await URLSession.shared.data(from: prURL, delegate: NoRedirects.shared)
        guard (prResp as? HTTPURLResponse)?.statusCode == 200, prResp.url == prURL,
              prResp.mimeType == "application/json",
              let pr = try? JSONDecoder().decode(PR.self, from: prData),
              let resource = URL(string: pr.resource), resource.scheme == "https", HTTPOrigin(resource) == HTTPOrigin(pds),
              resource.user == nil, resource.password == nil, resource.path.isEmpty || resource.path == "/",
              resource.query == nil, resource.fragment == nil, pr.authorization_servers.count == 1,
              let asURLString = pr.authorization_servers.first,
              let asURL = URL(string: asURLString), asURL.scheme == "https", asURL.host != nil,
              asURL.user == nil, asURL.password == nil, asURL.port != 443,
              asURL.path.isEmpty, asURL.query == nil, asURL.fragment == nil else {
            throw OAuthError.discoveryFailed("no authorization server advertised by \(pds.host() ?? "PDS")")
        }
        return try await authorizationServer(at: asURL)
    }

    private static func authorizationServer(at asURL: URL) async throws -> AuthServer {
        // The hosted sign-in entry point is itself an authorization server.
        // Only an account PDS needs protected-resource discovery first.
        let asMetaURL = asURL.appending(path: "/.well-known/oauth-authorization-server")
        struct ASMeta: Decodable {
            var issuer: String
            var authorization_endpoint: String
            var token_endpoint: String
            var pushed_authorization_request_endpoint: String
        }
        let (asData, asResp) = try await URLSession.shared.data(from: asMetaURL, delegate: NoRedirects.shared)
        guard (asResp as? HTTPURLResponse)?.statusCode == 200, asResp.mimeType == "application/json",
              let meta = try? JSONDecoder().decode(ASMeta.self, from: asData),
              let issuer = URL(string: meta.issuer),
              let authz = URL(string: meta.authorization_endpoint),
              let token = URL(string: meta.token_endpoint),
              let par = URL(string: meta.pushed_authorization_request_endpoint) else {
            throw OAuthError.discoveryFailed("invalid authorization server metadata")
        }
        // Issuer must match the origin we resolved (spec requirement).
        guard meta.issuer == asURL.absoluteString, asResp.url == asMetaURL else {
            throw OAuthError.discoveryFailed("issuer mismatch")
        }
        for endpoint in [authz, token, par] {
            guard endpoint.scheme == "https", endpoint.host != nil,
                  endpoint.user == nil, endpoint.password == nil, endpoint.fragment == nil else {
                throw OAuthError.discoveryFailed("invalid authorization endpoint")
            }
        }
        return AuthServer(issuer: issuer, authorizationEndpoint: authz, tokenEndpoint: token, parEndpoint: par)
    }

    /// Resolve a handle or DID to (did, pds).
    private static func resolveIdentity(_ id: String) async throws -> (did: String, pds: URL) {
        let did: String
        if id.hasPrefix("did:") {
            did = id
        } else {
            do {
                did = try await BskyAPI.resolveHandle(XRPCTransport(service: publicAppView), handle: id)
            } catch let error as XRPCError where error.status == 429 || error.status >= 500 {
                throw error
            } catch {
                try Task.checkCancellation()
                throw OAuthError.handleNotFound(id)
            }
        }
        let pds = try await BskyAPI.pdsForDid(did, verifying: id.hasPrefix("did:") ? nil : id)
        return (did, pds)
    }

    // MARK: PAR + authorize URL

    /// Start the flow: resolve identity (optional), discover the AS, push the authorization
    /// request (PAR, DPoP-signed), and return the browser URL + state to finish later.
    static func begin(config: Config, identifier: String?) async throws -> PendingAuth {
        let login = LoginIdentifier(identifier)
        guard !login.isEmail else { throw HostedEmailLogin.Failure.invalidEmail }
        let identifier = login.value
        let (did, pds): (String?, URL)
        if !identifier.isEmpty {
            let r = try await resolveIdentity(identifier)
            (did, pds) = (r.did, r.pds)
        } else {
            (did, pds) = (nil, defaultPDS)
        }
        let server: AuthServer
        if did == nil {
            server = try await authorizationServer(at: defaultPDS)
        } else {
            server = try await discoverAuthServer(forPDS: pds)
        }

        return try await pushAuthorization(config: config, server: server, pds: pds, did: did,
                                           identifier: identifier, creatingGroup: false)
    }

    /// Request only identity for the separate group account. The host itself
    /// collects the handle, profile and policy and checks who may create one.
    static func createGroup(at host: URL) async throws -> PendingAuth {
        let server = try await discoverAuthServer(forPDS: host)
        guard HTTPOrigin(server.issuer) == HTTPOrigin(host) else { throw OAuthError.identityMismatch }
        var config = Config.production
        config.scope = "atproto"
        return try await pushAuthorization(config: config, server: server, pds: host, did: nil,
                                           identifier: "", creatingGroup: true)
    }

    private static func pushAuthorization(config: Config, server: AuthServer, pds: URL, did: String?,
                                          identifier: String, creatingGroup: Bool) async throws -> PendingAuth {
        let key = P256.Signing.PrivateKey()
        let verifier = DPoP.pkceVerifier()
        let state = DPoP.randomState()

        var form: [String: String] = [
            "client_id": config.clientId,
            "response_type": "code",
            "redirect_uri": config.redirectURI,
            "scope": config.scope,
            "state": state,
            "code_challenge": DPoP.pkceChallenge(for: verifier),
            "code_challenge_method": "S256",
        ]
        if creatingGroup { form["prompt"] = "create" }
        if !identifier.isEmpty {
            form["login_hint"] = identifier
        }

        struct PARResponse: Decodable { var request_uri: String }
        let par: PARResponse = try await postForm(url: server.parEndpoint, form: form, dpopKey: key)

        var comps = URLComponents(url: server.authorizationEndpoint, resolvingAgainstBaseURL: false)!
        comps.queryItems = [
            URLQueryItem(name: "client_id", value: config.clientId),
            URLQueryItem(name: "request_uri", value: par.request_uri),
        ]
        return PendingAuth(authorizeURL: comps.url!, state: state, pkceVerifier: verifier,
                           dpopKey: key.rawRepresentation, server: server,
                           expectedDid: did, pdsURL: pds)
    }

    // MARK: Callback + token exchange

    static func callbackCode(config: Config, pending: PendingAuth, callback: URL) throws -> String {
        guard var components = URLComponents(url: callback, resolvingAgainstBaseURL: false) else {
            throw OAuthError.badCallback("invalid redirect")
        }
        let items = components.queryItems ?? []
        components.query = nil
        guard components.string == config.redirectURI else { throw OAuthError.badCallback("redirect mismatch") }
        func value(_ name: String) -> String? { items.first { $0.name == name }?.value }
        for field in ["code", "state", "iss", "error"] where items.filter({ $0.name == field }).count > 1 {
            throw OAuthError.badCallback("duplicate parameter")
        }
        guard value("state") == pending.state else { throw OAuthError.badCallback("state mismatch") }
        guard value("iss") == pending.server.issuer.absoluteString else { throw OAuthError.badCallback("issuer mismatch") }
        if let error = value("error") {
            throw OAuthError.serverError(value("error_description") ?? error)
        }
        guard let code = value("code"), !code.isEmpty else { throw OAuthError.badCallback("missing code") }
        return code
    }

    /// Finish the flow with the redirect URL from ASWebAuthenticationSession.
    static func complete(config: Config, pending: PendingAuth, callback: URL) async throws -> Account {
        let code = try callbackCode(config: config, pending: pending, callback: callback)
        let key = try P256.Signing.PrivateKey(rawRepresentation: pending.dpopKey)
        let form: [String: String] = [
            "grant_type": "authorization_code",
            "code": code,
            "redirect_uri": config.redirectURI,
            "client_id": config.clientId,
            "code_verifier": pending.pkceVerifier,
        ]
        let tokens: TokenResponse = try await postForm(url: pending.server.tokenEndpoint, form: form, dpopKey: key)
        try tokens.validate(expectedDid: pending.expectedDid)
        guard let sub = tokens.sub, let refresh = tokens.refresh_token, !refresh.isEmpty else {
            throw OAuthError.serverError("token response missing sub/refresh_token")
        }

        // Identity verification: the DID we got tokens for must live on a PDS whose
        // authorization server is the issuer we talked to (and match the login handle's DID).
        let subPds = try await BskyAPI.pdsForDid(sub)
        let subServer = try await discoverAuthServer(forPDS: subPds)
        guard subServer.issuer == pending.server.issuer else { throw OAuthError.identityMismatch }

        // Handle for display: from the sub's repo description (fall back to DID).
        var handle = sub
        struct Repo: Decodable { var handleIsCorrect: Bool?; var handle: String? }
        if let r: Repo = try? await XRPCTransport(service: subPds)
            .get("com.atproto.repo.describeRepo", params: ["repo": sub]), r.handleIsCorrect == true, let h = r.handle {
            handle = h
        }

        return Account(did: sub, handle: handle, pds: subPds,
                       accessJwt: tokens.access_token, refreshJwt: refresh,
                       avatar: nil, authType: .oauth, dpopKey: pending.dpopKey,
                       tokenEndpoint: pending.server.tokenEndpoint, issuer: pending.server.issuer)
    }

    // MARK: Refresh

    static func refresh(account: Account, config: Config) async throws -> Account {
        guard let keyData = account.dpopKey, let tokenEndpoint = account.tokenEndpoint else {
            throw OAuthError.serverError("not an OAuth account")
        }
        let key = try P256.Signing.PrivateKey(rawRepresentation: keyData)
        let form: [String: String] = [
            "grant_type": "refresh_token",
            "refresh_token": account.refreshJwt,
            "client_id": config.clientId,
        ]
        let tokens: TokenResponse = try await postForm(url: tokenEndpoint, form: form, dpopKey: key)
        try tokens.validate(expectedDid: account.did)
        var updated = account
        updated.accessJwt = tokens.access_token
        if let r = tokens.refresh_token { updated.refreshJwt = r }
        return updated
    }

    // MARK: Form POST with DPoP + nonce retry

    private struct WireErr: Decodable { var error: String?; var error_description: String? }

    private static func postForm<Out: Decodable>(url: URL, form: [String: String],
                                                 dpopKey: P256.Signing.PrivateKey) async throws -> Out {
        func attempt() async throws -> (Data, URLResponse) {
            var req = URLRequest(url: url)
            req.httpMethod = "POST"
            req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
            req.httpBody = form.map { k, v in
                "\(k)=\(v.addingPercentEncoding(withAllowedCharacters: .formURLEncodedAllowed) ?? v)"
            }.joined(separator: "&").data(using: .utf8)
            req.setValue(DPoP.proof(key: dpopKey, htm: "POST", htu: url,
                                    nonce: DPoPNonceStore.shared.nonce(for: url)),
                         forHTTPHeaderField: "DPoP")
            let out = try await URLSession.shared.data(for: req, delegate: NoRedirects.shared)
            DPoPNonceStore.shared.update(from: out.1, url: url)
            return out
        }

        var (data, resp) = try await attempt()
        var status = (resp as? HTTPURLResponse)?.statusCode ?? 0
        if status == 400 || status == 401,
           (try? JSONDecoder().decode(WireErr.self, from: data))?.error == "use_dpop_nonce" {
            (data, resp) = try await attempt()   // retry once with the fresh nonce
            status = (resp as? HTTPURLResponse)?.statusCode ?? 0
        }
        guard (200..<300).contains(status) else {
            let e = try? JSONDecoder().decode(WireErr.self, from: data)
            let message = e?.error_description ?? e?.error ?? "OAuth request failed (\(status))"
            if status == 400 && e?.error == "invalid_grant" { throw OAuthError.invalidGrant(message) }
            throw OAuthError.serverError(message)
        }
        return try JSONDecoder().decode(Out.self, from: data)
    }
}

extension CharacterSet {
    /// application/x-www-form-urlencoded safe characters.
    static let formURLEncodedAllowed: CharacterSet = {
        var set = CharacterSet.alphanumerics
        set.insert(charactersIn: "-._~")
        return set
    }()
}
