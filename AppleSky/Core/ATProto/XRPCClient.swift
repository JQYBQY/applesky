import Foundation

/// Error returned by an XRPC endpoint (or transport failure).
struct XRPCError: Error, LocalizedError, Sendable {
    var status: Int
    var code: String?      // e.g. "ExpiredToken", "RateLimitExceeded"
    var message: String?
    /// `Retry-After` in milliseconds, when the server sent one (429 / 503).
    var retryAfterMs: Int? = nil

    var errorDescription: String? { message ?? code ?? "Request failed (\(status))" }
    var isExpiredToken: Bool { code == "ExpiredToken" }
}

/// Which failures are worth another attempt. Blips — a dropped connection, a timeout, a
/// server restarting under load — usually clear up within a second or two; auth errors and
/// real 4xx answers never do, and retrying writes risks duplicate records.
enum XRPCRetryPolicy {
    /// Attempts beyond the first (so 2 means three tries total).
    static let maxRetries = 2
    /// Never sleep longer than this waiting out a server's `Retry-After`.
    static let retryAfterCapMs = 10_000

    static func isTransient(_ error: URLError) -> Bool {
        switch error.code {
        case .networkConnectionLost, .timedOut, .cannotConnectToHost, .cannotFindHost,
             .dnsLookupFailed, .notConnectedToInternet:
            return true
        default:
            return false
        }
    }

    static func isRetryableStatus(_ error: XRPCError) -> Bool {
        if let delay = error.retryAfterMs, !(0...retryAfterCapMs).contains(delay) { return false }
        if [500, 502, 503, 504].contains(error.status) { return true }
        // Rate limits only get retried when the server said how long to wait — hammering
        // a 429 with nothing but hope just burns more of the budget.
        return error.status == 429 && error.retryAfterMs != nil
    }

    /// Delay before attempt `attempt` (0-based), in milliseconds. Exponential with jitter.
    static func delay(for error: XRPCError, attempt: Int) -> Int {
        if let after = error.retryAfterMs { return after }
        let base = 500 * (1 << UInt(attempt))
        return base + Int.random(in: 0...250)
    }
}

/// Minimal AT Protocol XRPC transport: query (GET) and procedure (POST) against a service base URL.
/// Deliberately dependency-free and tiny — AppleSky only speaks the endpoints it uses.
struct XRPCTransport: Sendable {
    /// How requests are authenticated.
    enum Auth: Sendable {
        case none
        case bearer(String)
        /// OAuth: DPoP-bound access token + the P-256 key (raw representation) it's bound to.
        case dpop(token: String, keyData: Data)
    }

    var service: URL
    var auth: Auth = .none
    /// Extra headers, e.g. `atproto-proxy` for the chat service.
    var headers: [String: String] = [:]

    init(service: URL, auth: Auth = .none, headers: [String: String] = [:]) {
        self.service = service
        self.auth = auth
        self.headers = headers
    }

    /// Convenience kept for app-password (bearer) callers.
    init(service: URL, accessToken: String?, headers: [String: String] = [:]) {
        self.init(service: service, auth: accessToken.map { .bearer($0) } ?? .none, headers: headers)
    }

    private static let session: URLSession = {
        let cfg = URLSessionConfiguration.default
        cfg.timeoutIntervalForRequest = 30
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev"
        cfg.httpAdditionalHeaders = ["User-Agent": "AppleSky/\(version) (https://github.com/JQYBQY/applesky)"]
        cfg.urlCache = nil // API responses are not disk-cached: tiny storage footprint by design
        return URLSession(configuration: cfg)
    }()

    static let decoder = JSONDecoder()
    static let encoder = JSONEncoder()

    func get<Out: Decodable>(_ nsid: String, params: [String: String?] = [:], as type: Out.Type = Out.self) async throws -> Out {
        var comps = URLComponents(url: service.appending(path: "/xrpc/\(nsid)"), resolvingAgainstBaseURL: false)!
        let items = params.compactMap { k, v in v.map { URLQueryItem(name: k, value: $0) } }
        if !items.isEmpty { comps.queryItems = items }
        var req = URLRequest(url: comps.url!)
        apply(&req)
        return try await run(req, idempotent: true)
    }

    func getWithRepeatedParam<Out: Decodable>(_ nsid: String, name: String, values: [String], params: [String: String?] = [:]) async throws -> Out {
        var comps = URLComponents(url: service.appending(path: "/xrpc/\(nsid)"), resolvingAgainstBaseURL: false)!
        var items = values.map { URLQueryItem(name: name, value: $0) }
        items += params.compactMap { k, v in v.map { URLQueryItem(name: k, value: $0) } }
        comps.queryItems = items
        var req = URLRequest(url: comps.url!)
        apply(&req)
        return try await run(req, idempotent: true)
    }

    func post<In: Encodable, Out: Decodable>(_ nsid: String, input: In, as type: Out.Type = Out.self) async throws -> Out {
        var req = URLRequest(url: service.appending(path: "/xrpc/\(nsid)"))
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try Self.encoder.encode(input)
        apply(&req)
        return try await run(req)
    }

    /// Procedure with no input body.
    func post<Out: Decodable>(_ nsid: String, as type: Out.Type = Out.self) async throws -> Out {
        var req = URLRequest(url: service.appending(path: "/xrpc/\(nsid)"))
        req.httpMethod = "POST"
        apply(&req)
        return try await run(req)
    }

    /// Upload raw data (com.atproto.repo.uploadBlob).
    func upload<Out: Decodable>(_ nsid: String, data: Data, mimeType: String) async throws -> Out {
        var req = URLRequest(url: service.appending(path: "/xrpc/\(nsid)"))
        req.httpMethod = "POST"
        req.setValue(mimeType, forHTTPHeaderField: "Content-Type")
        req.httpBody = data
        apply(&req)
        return try await run(req)
    }

    /// Streams a file from disk instead of holding it in memory — videos run to 100 MB.
    func uploadFile<Out: Decodable>(_ nsid: String, fileURL: URL, mimeType: String,
                                    params: [String: String?] = [:]) async throws -> Out {
        var comps = URLComponents(url: service.appending(path: "/xrpc/\(nsid)"), resolvingAgainstBaseURL: false)!
        let items = params.compactMap { k, v in v.map { URLQueryItem(name: k, value: $0) } }
        if !items.isEmpty { comps.queryItems = items }
        var req = URLRequest(url: comps.url!)
        req.httpMethod = "POST"
        req.setValue(mimeType, forHTTPHeaderField: "Content-Type")
        apply(&req)
        let (data, resp) = try await Self.session.upload(for: req, fromFile: fileURL)
        let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else {
            let e = try? Self.decoder.decode(WireError.self, from: data)
            throw XRPCError(status: status, code: e?.error, message: e?.message)
        }
        return try Self.decoder.decode(Out.self, from: data)
    }

    /// Streams a response straight to disk — repo exports are far too big to hold in memory.
    func download(_ nsid: String, params: [String: String?] = [:], to destination: URL) async throws {
        var comps = URLComponents(url: service.appending(path: "/xrpc/\(nsid)"), resolvingAgainstBaseURL: false)!
        let items = params.compactMap { k, v in v.map { URLQueryItem(name: k, value: $0) } }
        if !items.isEmpty { comps.queryItems = items }
        var req = URLRequest(url: comps.url!)
        apply(&req)
        let (temp, resp) = try await Self.session.download(for: req)
        let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else {
            try? FileManager.default.removeItem(at: temp)
            throw XRPCError(status: status, code: nil, message: "Download failed")
        }
        try? FileManager.default.removeItem(at: destination)
        try FileManager.default.moveItem(at: temp, to: destination)
    }

    private func apply(_ req: inout URLRequest) {
        switch auth {
        case .none:
            break
        case .bearer(let token):
            req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        case .dpop(let token, let keyData):
            req.setValue("DPoP \(token)", forHTTPHeaderField: "Authorization")
            if let key = try? DPoP.privateKey(keyData), let url = req.url {
                req.setValue(DPoP.proof(key: key, htm: req.httpMethod ?? "GET", htu: url,
                                        accessToken: token, nonce: DPoPNonceStore.shared.nonce(for: url)),
                             forHTTPHeaderField: "DPoP")
            }
        }
        for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
    }

    private struct WireError: Decodable { var error: String?; var message: String? }

    /// One send, including the DPoP nonce rotation retry. Throws whatever came back.
    private func attempt<Out: Decodable>(_ base: URLRequest) async throws -> Out {
        var req = base
        apply(&req)
        var (data, resp) = try await Self.session.data(for: req)
        if case .dpop = auth, let url = req.url { DPoPNonceStore.shared.update(from: resp, url: url) }
        var status = (resp as? HTTPURLResponse)?.statusCode ?? 0

        // DPoP nonce rotation: server rejects with use_dpop_nonce + a DPoP-Nonce header — retry once.
        if case .dpop = auth, status == 401 || status == 400,
           (try? Self.decoder.decode(WireError.self, from: data))?.error == "use_dpop_nonce" {
            var retry = base
            apply(&retry)
            (data, resp) = try await Self.session.data(for: retry)
            if let url = retry.url { DPoPNonceStore.shared.update(from: resp, url: url) }
            status = (resp as? HTTPURLResponse)?.statusCode ?? 0
        }

        guard (200..<300).contains(status) else {
            let e = try? Self.decoder.decode(WireError.self, from: data)
            throw XRPCError(status: status, code: e?.error, message: e?.message,
                            retryAfterMs: Self.retryAfterMs(from: resp, status: status))
        }
        if Out.self == EmptyResponse.self, data.isEmpty { return EmptyResponse() as! Out }
        do {
            return try Self.decoder.decode(Out.self, from: data)
        } catch {
            if Out.self == EmptyResponse.self { return EmptyResponse() as! Out }
            throw error
        }
    }

    private static func retryAfterMs(from resp: URLResponse, status: Int) -> Int? {
        guard status == 429 || status == 503,
              let raw = (resp as? HTTPURLResponse)?.value(forHTTPHeaderField: "Retry-After") else { return nil }
        // A long or unrecognized delay disables automatic retry instead of shortening the wait.
        guard let seconds = Double(raw), seconds.isFinite, seconds >= 0,
              seconds <= Double(XRPCRetryPolicy.retryAfterCapMs) / 1000 else { return Int.max }
        return Int((seconds * 1000).rounded(.up))
    }

    /// Sends the request, retrying transient failures when the request is safe to repeat.
    /// Only queries (GET) pass `idempotent` — a retried procedure could double-post.
    private func run<Out: Decodable>(_ base: URLRequest, idempotent: Bool = false) async throws -> Out {
        var lastError: Error?
        for attemptIndex in 0...XRPCRetryPolicy.maxRetries {
            do {
                return try await attempt(base)
            } catch let error as XRPCError {
                guard idempotent, attemptIndex < XRPCRetryPolicy.maxRetries,
                      XRPCRetryPolicy.isRetryableStatus(error) else { throw error }
                lastError = error
                try await Task.sleep(for: .milliseconds(XRPCRetryPolicy.delay(for: error, attempt: attemptIndex)))
            } catch let error as URLError {
                guard idempotent, attemptIndex < XRPCRetryPolicy.maxRetries,
                      XRPCRetryPolicy.isTransient(error) else { throw error }
                lastError = error
                let e = XRPCError(status: 0, code: nil, message: nil)
                try await Task.sleep(for: .milliseconds(XRPCRetryPolicy.delay(for: e, attempt: attemptIndex)))
            }
        }
        throw lastError ?? XRPCError(status: 0, code: nil, message: "Request failed")
    }
}

struct EmptyResponse: Codable, Sendable {}

/// Anything JSON-encodable by structure — used for putRecord/createRecord bodies where
/// record shapes are dynamic (custom lexicons).
enum JSONValue: Codable, Sendable, Hashable {
    case string(String)
    case number(Double)
    case int(Int)
    case bool(Bool)
    case null
    case array([JSONValue])
    case object([String: JSONValue])

    init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if c.decodeNil() { self = .null }
        else if let b = try? c.decode(Bool.self) { self = .bool(b) }
        else if let i = try? c.decode(Int.self) { self = .int(i) }
        else if let d = try? c.decode(Double.self) { self = .number(d) }
        else if let s = try? c.decode(String.self) { self = .string(s) }
        else if let a = try? c.decode([JSONValue].self) { self = .array(a) }
        else { self = .object(try c.decode([String: JSONValue].self)) }
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .string(let s): try c.encode(s)
        case .number(let d): try c.encode(d)
        case .int(let i): try c.encode(i)
        case .bool(let b): try c.encode(b)
        case .null: try c.encodeNil()
        case .array(let a): try c.encode(a)
        case .object(let o): try c.encode(o)
        }
    }

    var stringValue: String? { if case .string(let s) = self { return s }; return nil }
    var boolValue: Bool? { if case .bool(let b) = self { return b }; return nil }
    var arrayValue: [JSONValue]? { if case .array(let a) = self { return a }; return nil }
    var objectValue: [String: JSONValue]? { if case .object(let o) = self { return o }; return nil }
    subscript(key: String) -> JSONValue? { objectValue?[key] }
}
