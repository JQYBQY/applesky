import Foundation
import Synchronization
import Testing
@testable import AppleSky

/// This session never leaves the process, even if a retry takes an unexpected path.
private final class ThrottleFixture: URLProtocol, @unchecked Sendable {
    static let sends = Mutex<[URL: Int]>([:])

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        let url = request.url!
        let attempt = Self.sends.withLock {
            $0[url, default: 0] += 1
            return $0[url]!
        }
        let short = url.lastPathComponent == "short"
        let status = short && attempt == 1 ? 429 : (Int(url.lastPathComponent) ?? 200)
        let generator = url.lastPathComponent == "app.bsky.feed.getFeed"
        let headers = status == 500 || generator ? [:] : ["Retry-After": short ? "0.05" : "60"]
        let response = HTTPURLResponse(url: url, statusCode: generator ? 503 : status, httpVersion: nil,
                                       headerFields: headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data("{}".utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}

struct TransportTests {
    @Test func serverDatesAndDelays() {
        let service = URL(string: "https://example.com")!
        func delay(_ value: String) -> Int? {
            let response = HTTPURLResponse(url: service, statusCode: 503, httpVersion: nil,
                                           headerFields: ["Date": "Sun, 06 Nov 1994 08:49:37 GMT",
                                                          "Retry-After": value])!
            return XRPCBackoff.retryAfterMs(from: response)
        }
        #expect(delay("Sun, 06 Nov 1994 08:50:37 GMT") == 60_000)
        #expect(delay("10.0001") == 10_001)
        #expect(delay("3600") == 3_600_000)
        for invalid in ["tomorrow", "-1", "inf", "1e100"] {
            #expect(delay(invalid) == Int.max)
        }
    }

    @Test func overlappingHintsOnlyExtendTheDeadline() async throws {
        let gate = XRPCBackoff()
        let now = ContinuousClock.now
        let service = URL(string: "https://example.com")!
        await gate.record(XRPCError(status: 503, retryAfterMs: 60_000), for: service, now: now)
        await gate.record(XRPCError(status: 429, retryAfterMs: 100), for: service, now: now + .seconds(1))
        await #expect(throws: XRPCError.self) {
            try await gate.check(URL(string: "https://EXAMPLE.com:443/other")!, now: now + .seconds(59))
        }
        try await gate.check(URL(string: "https://example.com:444")!, now: now)
        try await gate.check(service, now: now + .seconds(60))
    }

    @Test(arguments: [429, 503])
    func sharedCooldownBlocksOtherScreensAndWrites(status: Int) async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ThrottleFixture.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let service = URL(string: "https://\(UUID().uuidString).example.com")!
        var initial = XRPCTransport(service: service)
        initial.session = session
        do {
            _ = try await initial.get(String(status), as: EmptyResponse.self)
            Issue.record("Expected throttling")
        } catch let error as XRPCError {
            #expect(error.status == status)
            #expect(error.retryAfterMs == 60_000)
        }
        await withTaskGroup(of: Void.self) { group in
            for index in 0..<8 {
                group.addTask {
                    var other = XRPCTransport(service: service, headers: ["atproto-proxy": "test"])
                    other.session = session
                    do {
                        if index.isMultiple(of: 2) {
                            _ = try await other.get("read", as: EmptyResponse.self)
                        } else {
                            _ = try await other.post("write", as: EmptyResponse.self)
                        }
                        Issue.record("Expected a local cooldown")
                    } catch let error as XRPCError {
                        #expect(error.code == "ServiceCooldown")
                        #expect(error.status == status)
                    } catch { Issue.record(error) }
                }
            }
        }
        let count = ThrottleFixture.sends.withLock {
            $0.filter { $0.key.host == service.host }.values.reduce(0, +)
        }
        #expect(count == 1)
    }

    @Test func bareGeneratorFailureDoesNotThrottleFollowingOnSameProxy() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ThrottleFixture.self]
        let service = URL(string: "https://\(UUID().uuidString).example.com")!
        var transport = XRPCTransport(service: service)
        transport.session = URLSession(configuration: configuration)
        defer { transport.session.invalidateAndCancel() }
        await #expect(throws: XRPCError.self) {
            _ = try await transport.forFeedPage.get("app.bsky.feed.getFeed", as: EmptyResponse.self)
        }
        _ = try await transport.forFeedPage.get("app.bsky.feed.getTimeline", as: EmptyResponse.self)
        let count = ThrottleFixture.sends.withLock {
            $0.filter { $0.key.host == service.host }.values.reduce(0, +)
        }
        #expect(count == 2)
    }

    @Test func safeReadWaitsThenRetriesOnce() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ThrottleFixture.self]
        let service = URL(string: "https://\(UUID().uuidString).example.com")!
        var transport = XRPCTransport(service: service)
        transport.session = URLSession(configuration: configuration)
        defer { transport.session.invalidateAndCancel() }
        let start = ContinuousClock.now
        _ = try await transport.get("short", as: EmptyResponse.self)
        #expect(start.duration(to: .now) >= .milliseconds(50))
        let sends = ThrottleFixture.sends.withLock { $0[service.appending(path: "/xrpc/short")] }
        #expect(sends == 2)
    }

    @Test func serverFailureCannotTriggerAuthReplay() {
        for status in [429, 500, 503] {
            #expect(!XRPCError(status: status, code: "ExpiredToken").isExpiredToken)
        }
    }

    @Test func proceduresDoNotReplayAfterTransientFailure() async {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ThrottleFixture.self]
        let service = URL(string: "https://\(UUID().uuidString).example.com")!
        var transport = XRPCTransport(service: service)
        transport.session = URLSession(configuration: configuration)
        defer { transport.session.invalidateAndCancel() }
        await #expect(throws: XRPCError.self) {
            _ = try await transport.post("500", as: EmptyResponse.self)
        }
        let sends = ThrottleFixture.sends.withLock { $0[service.appending(path: "/xrpc/500")] }
        #expect(sends == 1)
    }
}
