import Foundation

/// Error returned by an XRPC endpoint (or transport failure).
struct XRPCError: Error, LocalizedError, Sendable {
    var status: Int
    var code: String?      // e.g. "ExpiredToken", "RateLimitExceeded"
    var message: String?
    /// `Retry-After` in milliseconds. Int.max marks an unusable header and disables automatic retries.
    var retryAfterMs: Int? = nil

    var errorDescription: String? { message ?? code ?? "Request failed (\(status))" }
    var isExpiredToken: Bool { (status == 400 || status == 401) && code == "ExpiredToken" }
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
        if error.code == "ServiceCooldown" { return false }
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

/// Origin only. Never key shared state by token, request path or query.
struct HTTPOrigin: Hashable, Sendable {
    let scheme: String
    let host: String
    let port: Int

    init(_ url: URL) {
        scheme = url.scheme?.lowercased() ?? "https"
        host = url.host?.lowercased() ?? ""
        port = url.port ?? (scheme == "https" ? 443 : 80)
    }
}

/// Share service delays across screens in this process. Fail new work immediately
/// instead of accumulating a queue of stale reads or deferred writes.
actor XRPCBackoff {
    static let shared = XRPCBackoff()
    private var deadlines: [HTTPOrigin: (until: ContinuousClock.Instant, status: Int)] = [:]

    func check(_ service: URL, now: ContinuousClock.Instant = .now) throws {
        try Task.checkCancellation()
        guard let entry = deadlines[HTTPOrigin(service)], now < entry.until else { return }
        let seconds = max(1, now.duration(to: entry.until).components.seconds + 1)
        let reason = entry.status == 429 ? "Too many requests." : "The service is temporarily unavailable."
        let wait = seconds == 1 ? "1 second" : "\(seconds) seconds"
        throw XRPCError(status: entry.status, code: "ServiceCooldown",
                        message: "\(reason) Try again in \(wait).", retryAfterMs: min(Int.max / 1_000, Int(clamping: seconds)) * 1_000)
    }

    func record(_ error: XRPCError, for service: URL, now: ContinuousClock.Instant = .now) {
        guard error.status == 429 || error.status == 503 else { return }
        // With no usable hint, briefly suppress bursts. A malformed header still
        // disables this request's automatic retry without disabling the host forever.
        let fallback = error.status == 429 ? 1_000 : 500
        let delay = error.retryAfterMs.flatMap { $0 == Int.max ? nil : $0 } ?? fallback
        let until = now.advanced(by: .milliseconds(delay))
        let origin = HTTPOrigin(service)
        deadlines = deadlines.filter { $0.value.until > now }
        if until > (deadlines[origin]?.until ?? now) {
            deadlines[origin] = (until, error.status)
        }
    }

    static func retryAfterMs(from response: HTTPURLResponse, now: Date = Date()) -> Int? {
        guard response.statusCode == 429 || (500...599).contains(response.statusCode),
              let raw = response.value(forHTTPHeaderField: "Retry-After") else { return nil }
        let value = raw.trimmingCharacters(in: .whitespaces)
        if let seconds = Double(value) {
            let ms = (seconds * 1_000).rounded(.up)
            guard ms.isFinite, seconds >= 0, ms < Double(Int.max) else { return Int.max }
            return Int(ms)
        }

        // HTTP-date. Prefer the server's own clock so device skew can't shorten the wait.
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX")
        format.timeZone = TimeZone(secondsFromGMT: 0)
        format.dateFormat = "EEE, dd MMM yyyy HH:mm:ss 'GMT'"
        guard let date = format.date(from: value) else { return Int.max }
        let base = response.value(forHTTPHeaderField: "Date").flatMap(format.date(from:)) ?? now
        return max(0, Int((date.timeIntervalSince(base) * 1_000).rounded(.up)))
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

    // FeedStore owns retries so a failing generator never monopolizes a
    // concurrency slot through successive transport timeouts and backoffs.
    private var feedPage = false
    var forFeedPage: Self {
        var copy = self
        copy.feedPage = true
        return copy
    }

    var session: URLSession = XRPCTransport.defaultSession
    private static let defaultSession: URLSession = {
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
        var request = URLRequest(url: comps.url!)
        if feedPage { request.timeoutInterval = 12 }
        return try await run(request, idempotent: !feedPage)
    }

    func getWithRepeatedParam<Out: Decodable>(_ nsid: String, name: String, values: [String], params: [String: String?] = [:]) async throws -> Out {
        var comps = URLComponents(url: service.appending(path: "/xrpc/\(nsid)"), resolvingAgainstBaseURL: false)!
        var items = values.map { URLQueryItem(name: name, value: $0) }
        items += params.compactMap { k, v in v.map { URLQueryItem(name: k, value: $0) } }
        comps.queryItems = items
        return try await run(URLRequest(url: comps.url!), idempotent: true)
    }

    func post<In: Encodable, Out: Decodable>(_ nsid: String, input: In, as type: Out.Type = Out.self) async throws -> Out {
        var req = URLRequest(url: service.appending(path: "/xrpc/\(nsid)"))
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try Self.encoder.encode(input)
        return try await run(req)
    }

    /// Procedure with no input body.
    func post<Out: Decodable>(_ nsid: String, as type: Out.Type = Out.self) async throws -> Out {
        var req = URLRequest(url: service.appending(path: "/xrpc/\(nsid)"))
        req.httpMethod = "POST"
        return try await run(req)
    }

    /// Upload raw data (com.atproto.repo.uploadBlob).
    func upload<Out: Decodable>(_ nsid: String, data: Data, mimeType: String) async throws -> Out {
        var req = URLRequest(url: service.appending(path: "/xrpc/\(nsid)"))
        req.httpMethod = "POST"
        req.setValue(mimeType, forHTTPHeaderField: "Content-Type")
        req.httpBody = data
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
        try await XRPCBackoff.shared.check(service)
        apply(&req)
        let (data, resp) = try await session.upload(for: req, fromFile: fileURL)
        let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else {
            throw await failure(resp, data: data)
        }
        return try Self.decoder.decode(Out.self, from: data)
    }

    /// Streams a response straight to disk — repo exports are far too big to hold in memory.
    func download(_ nsid: String, params: [String: String?] = [:], to destination: URL) async throws {
        var comps = URLComponents(url: service.appending(path: "/xrpc/\(nsid)"), resolvingAgainstBaseURL: false)!
        let items = params.compactMap { k, v in v.map { URLQueryItem(name: k, value: $0) } }
        if !items.isEmpty { comps.queryItems = items }
        var req = URLRequest(url: comps.url!)
        try await XRPCBackoff.shared.check(service)
        apply(&req)
        let (temp, resp) = try await session.download(for: req)
        let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else {
            try? FileManager.default.removeItem(at: temp)
            throw await failure(resp, data: nil)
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
        try await XRPCBackoff.shared.check(service)
        apply(&req)
        var (data, resp) = try await session.data(for: req)
        if case .dpop = auth, let url = req.url { DPoPNonceStore.shared.update(from: resp, url: url) }
        var status = (resp as? HTTPURLResponse)?.statusCode ?? 0

        // DPoP nonce rotation: server rejects with use_dpop_nonce + a DPoP-Nonce header — retry once.
        if case .dpop = auth, status == 401 || status == 400,
           (try? Self.decoder.decode(WireError.self, from: data))?.error == "use_dpop_nonce" {
            var retry = base
            try await XRPCBackoff.shared.check(service)
            apply(&retry)
            (data, resp) = try await session.data(for: retry)
            if let url = retry.url { DPoPNonceStore.shared.update(from: resp, url: url) }
            status = (resp as? HTTPURLResponse)?.statusCode ?? 0
        }

        guard (200..<300).contains(status) else {
            throw await failure(resp, data: data)
        }
        if Out.self == EmptyResponse.self, data.isEmpty { return EmptyResponse() as! Out }
        do {
            return try Self.decoder.decode(Out.self, from: data)
        } catch {
            if Out.self == EmptyResponse.self { return EmptyResponse() as! Out }
            throw error
        }
    }

    private func failure(_ response: URLResponse, data: Data?) async -> XRPCError {
        let http = response as? HTTPURLResponse
        let wire = data.flatMap { try? Self.decoder.decode(WireError.self, from: $0) }
        let error = XRPCError(status: http?.statusCode ?? 0, code: wire?.error,
                              message: data == nil ? "Download failed" : wire?.message,
                              retryAfterMs: http.flatMap { XRPCBackoff.retryAfterMs(from: $0) })
        // Generators share a proxy. A bare 503 from one generator doesn't
        // imply a host-wide outage. Always honor rate limits and Retry-After.
        if http?.url?.lastPathComponent != "app.bsky.feed.getFeed" || error.status != 503 || error.retryAfterMs != nil {
            await XRPCBackoff.shared.record(error, for: service)
        }
        return error
    }

    /// Sends the request, retrying transient failures when the request is safe to repeat.
    /// Only queries (GET) pass `idempotent` — a retried procedure could double-post.
    private func run<Out: Decodable>(_ base: URLRequest, idempotent: Bool = false) async throws -> Out {
        var lastError: Error?
        for attemptIndex in 0...XRPCRetryPolicy.maxRetries {
            do {
                return try await attempt(base)
            } catch let error as XRPCError {
                let limit = error.status == 429 || error.status == 503 ? 1 : XRPCRetryPolicy.maxRetries
                guard idempotent, attemptIndex < limit,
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
