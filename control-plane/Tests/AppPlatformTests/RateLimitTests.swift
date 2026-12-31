import Testing
import Vapor
import VaporTesting
import AppTestSupport
@testable import App

@Suite("Rate Limiting Tests", .serialized)
struct RateLimitTests {

    /// Build a minimal app wired with only the rate-limit middleware and a couple
    /// of test routes, so these tests exercise the limiter in isolation without a
    /// database or the full middleware stack.
    private func withRateLimitedApp(
        config: RateLimitConfig,
        valkeyStore: (any RateLimitStore)? = nil,
        backendDeadline: Duration = RateLimitMiddleware.backendDeadline,
        _ test: (Application) async throws -> Void
    ) async throws {
        let app = try await Application.make(.testing)
        do {
            app.middleware.use(
                RateLimitMiddleware(
                    config: config,
                    fallbackStore: InMemoryRateLimitStore(),
                    valkeyStore: valkeyStore,
                    backendDeadline: backendDeadline
                ))
            // General API route (scope: api).
            app.get("api", "things") { _ in "ok" }
            app.post("auth", "login", "begin") { _ in Response(status: .ok) }
            app.post("oauth", "revoke") { _ in Response(status: .ok) }
            app.post("auth", "login", "finish") { req -> Response in
                switch req.headers.first(name: "X-Test-Outcome") {
                case "throw": throw Abort(.unauthorized)
                case "success": return Response(status: .ok)
                default: return Response(status: .unauthorized)
                }
            }
            // Session probes may return or throw 401; neither is a failed login.
            app.get("auth", "session") { req -> Response in
                if req.headers.first(name: "X-Test-Session") == "valid" {
                    return Response(status: .ok)
                }
                if req.headers.first(name: "X-Test-Throw") == "true" {
                    throw Abort(.unauthorized)
                }
                return Response(status: .unauthorized)
            }
            // Health probe (must never be throttled).
            app.get("health") { _ in "healthy" }
            // Guest minting is limited only after mTLS authentication in its
            // controller; the global middleware must not use the sidecar IP.
            app.post("agent", "vms", ":vmID", "jwt-svid") { _ in "minted" }

            try await test(app)
        } catch {
            try await app.shutdownForTesting()
            throw error
        }
        try await app.shutdownForTesting()
    }

    private func baseConfig(
        authLimit: Int = 100,
        authWindow: Int = 60,
        apiLimit: Int = 100,
        apiWindow: Int = 60,
        failureThreshold: Int = 5,
        failureBaseDelay: Int = 2,
        failureMaxDelay: Int = 300,
        failureWindow: Int = 900,
        trustedProxyHops: Int = 1
    ) -> RateLimitConfig {
        RateLimitConfig(
            enabled: true,
            authLimit: authLimit,
            authWindow: authWindow,
            apiLimit: apiLimit,
            apiWindow: apiWindow,
            oidcExchangeAddressLimit: 60,
            oidcExchangeAccountLimit: 20,
            oidcExchangeWindow: 60,
            failureThreshold: failureThreshold,
            failureBaseDelay: failureBaseDelay,
            failureMaxDelay: failureMaxDelay,
            failureWindow: failureWindow,
            proxyTrust: ProxyTrustConfig(
                trustForwardedFor: true, trustedProxyHops: trustedProxyHops)
        )
    }

    @Test("Requests under the API limit succeed and carry rate-limit headers")
    func testUnderLimitHasHeaders() async throws {
        try await withRateLimitedApp(config: baseConfig(apiLimit: 5)) { app in
            try await app.test(.GET, "/api/things") { res async throws in
                #expect(res.status == .ok)
                #expect(res.headers.first(name: "X-RateLimit-Limit") == "5")
                #expect(res.headers.first(name: "X-RateLimit-Remaining") == "4")
                #expect(res.headers.first(name: "X-RateLimit-Reset") != nil)
            }
        }
    }

    @Test("Exceeding the API limit returns 429 with Retry-After")
    func testApiLimitExceeded() async throws {
        try await withRateLimitedApp(config: baseConfig(apiLimit: 3)) { app in
            for _ in 0..<3 {
                try await app.test(.GET, "/api/things") { res async throws in
                    #expect(res.status == .ok)
                }
            }
            try await app.test(.GET, "/api/things") { res async throws in
                #expect(res.status == .tooManyRequests)
                #expect(res.headers.first(name: "Retry-After") != nil)
                #expect(res.headers.first(name: "X-RateLimit-Remaining") == "0")
            }
        }
    }

    @Test("Auth routes use the stricter auth limit, independent of the API bucket")
    func testAuthLimitStricter() async throws {
        // Low auth limit, high api limit: auth throttles while api keeps flowing.
        try await withRateLimitedApp(config: baseConfig(authLimit: 2, apiLimit: 1000)) { app in
            for _ in 0..<2 {
                try await app.test(.POST, "/auth/login/begin") { res async throws in
                    #expect(res.status == .ok)
                }
            }
            try await app.test(.POST, "/auth/login/begin") { res async throws in
                #expect(res.status == .tooManyRequests)
            }
        }
    }

    @Test("CI jobs that share an address can all sign out")
    func testRevokeUsesAPILimit() async throws {
        try await withRateLimitedApp(config: baseConfig(authLimit: 2, apiLimit: 1000)) { app in
            for _ in 0..<5 {
                try await app.test(.POST, "/oauth/revoke") { res async throws in
                    #expect(res.status == .ok)
                }
            }
        }
    }

    @Test(
        "Anonymous session probes use API throttling without locking out login",
        arguments: [false, true], [1, 100]
    )
    func testSessionProbesDoNotLockOutLogin(throwsUnauthorized: Bool, authLimit: Int) async throws {
        let config = baseConfig(authLimit: authLimit, apiLimit: 4, failureThreshold: 1, failureBaseDelay: 60)
        try await withRateLimitedApp(config: config) { app in
            var headers = HTTPHeaders()
            headers.add(name: "X-Test-Throw", value: String(throwsUnauthorized))
            for _ in 0..<4 {
                try await app.test(.GET, "/auth/session", headers: headers) { res async throws in
                    #expect(res.status == .unauthorized)
                }
            }
            try await app.test(.GET, "/auth/session", headers: headers) { res async throws in
                #expect(res.status == .tooManyRequests)
                #expect(res.headers.first(name: "X-RateLimit-Limit") == "4")
                #expect(res.headers.first(name: "X-RateLimit-Remaining") == "0")
                #expect(res.headers.first(name: "Retry-After") != nil)
            }
            try await app.test(.POST, "/auth/login/begin") { res async throws in
                #expect(res.status == .ok)
            }
        }
    }

    @Test("Successful session probes do not clear login failures")
    func testSessionSuccessDoesNotResetBackoff() async throws {
        let config = baseConfig(failureThreshold: 1, failureBaseDelay: 60)
        try await withRateLimitedApp(config: config) { app in
            try await app.test(.POST, "/auth/login/finish") { res async throws in
                #expect(res.status == .unauthorized)
            }
            var headers = HTTPHeaders()
            headers.add(name: "X-Test-Session", value: "valid")
            try await app.test(.GET, "/auth/session", headers: headers) { res async throws in
                #expect(res.status == .ok)
            }
            try await app.test(.POST, "/auth/login/finish") { res async throws in
                #expect(res.status == .unauthorized)
            }
            try await app.test(.POST, "/auth/login/finish") { res async throws in
                #expect(res.status == .tooManyRequests)
            }
        }
    }

    @Test("Login lockouts do not block session probes", arguments: [false, true])
    func testSessionProbesIgnoreLoginLockout(validSession: Bool) async throws {
        let config = baseConfig(failureThreshold: 1, failureBaseDelay: 60)
        try await withRateLimitedApp(config: config) { app in
            for _ in 0..<2 {
                try await app.test(.POST, "/auth/login/finish") { res async throws in
                    #expect(res.status == .unauthorized)
                }
            }
            var headers = HTTPHeaders()
            headers.add(name: "X-Test-Session", value: validSession ? "valid" : "missing")
            try await app.test(.GET, "/auth/session", headers: headers) { res async throws in
                #expect(res.status == (validSession ? .ok : .unauthorized))
            }
            try await app.test(.POST, "/auth/login/finish") { res async throws in
                #expect(res.status == .tooManyRequests)
            }
        }
    }

    @Test("Health checks are never throttled")
    func testHealthNotThrottled() async throws {
        try await withRateLimitedApp(config: baseConfig(apiLimit: 1)) { app in
            for _ in 0..<10 {
                try await app.test(.GET, "/health") { res async throws in
                    #expect(res.status == .ok)
                    #expect(res.headers.first(name: "X-RateLimit-Limit") == nil)
                }
            }
        }
    }

    @Test("Guest minting bypasses the shared pre-authentication IP bucket")
    func testGuestMintNotLimitedBySidecarIP() async throws {
        try await withRateLimitedApp(config: baseConfig(apiLimit: 1)) { app in
            for _ in 0..<5 {
                try await app.test(
                    .POST,
                    "/agent/vms/00000000-0000-0000-0000-000000000001/jwt-svid"
                ) { res async throws in
                    #expect(res.status == .ok)
                    #expect(res.headers.first(name: "X-RateLimit-Limit") == nil)
                }
            }
        }
    }

    @Test("An unavailable Valkey rate-limit backend enforces local windows")
    func testBackendFailureFailsOpen() async throws {
        try await withRateLimitedApp(
            config: baseConfig(apiLimit: 1),
            valkeyStore: UnavailableRateLimitStore()
        ) { app in
            try await app.test(.GET, "/api/things") { res async throws in
                #expect(res.status == .ok)
                #expect(res.body.string == "ok")
                #expect(res.headers.first(name: "X-RateLimit-Limit") == "1")
            }
            try await app.test(.GET, "/api/things") { res async throws in
                #expect(res.status == .tooManyRequests)
            }
        }
    }

    @Test("A stalled Valkey rate-limit backend fails open before the request deadline")
    func testBackendStallFailsOpenPromptly() async throws {
        let clock = ContinuousClock()
        let started = clock.now

        try await withRateLimitedApp(
            config: baseConfig(apiLimit: 1),
            valkeyStore: StalledRateLimitStore(),
            backendDeadline: .milliseconds(10)
        ) { app in
            try await app.test(.GET, "/api/things") { res async throws in
                #expect(res.status == .ok)
                #expect(res.body.string == "ok")
            }
        }

        // The store answers after a minute. The bound has room for a busy machine.
        #expect(started.duration(to: clock.now) < .seconds(20))
    }

    @Test("Repeated auth failures trigger an exponential lockout")
    func testExponentialBackoffOnFailures() async throws {
        // threshold 2, base delay 5s, high auth limit so the fixed window doesn't
        // mask the backoff. Failures: 1,2 (no lock), 3rd arms a lock; the 4th
        // request is rejected with a lockout 429.
        let config = baseConfig(authLimit: 1000, failureThreshold: 2, failureBaseDelay: 5)
        try await withRateLimitedApp(config: config) { app in
            for _ in 0..<3 {
                try await app.test(.POST, "/auth/login/finish") { res async throws in
                    #expect(res.status == .unauthorized)
                }
            }
            try await app.test(.POST, "/auth/login/finish") { res async throws in
                #expect(res.status == .tooManyRequests)
                #expect(res.headers.first(name: "Retry-After") != nil)
            }
        }
    }

    @Test("Backoff counts failures that surface as thrown Aborts")
    func testExponentialBackoffOnThrownFailures() async throws {
        let config = baseConfig(authLimit: 1000, failureThreshold: 2, failureBaseDelay: 5)
        try await withRateLimitedApp(config: config) { app in
            for _ in 0..<3 {
                try await app.test(.POST, "/auth/login/begin") { res async throws in
                    #expect(res.status == .ok)
                }
                try await app.test(.POST, "/auth/login/finish", headers: ["X-Test-Outcome": "throw"]) {
                    res async throws in
                    #expect(res.status == .unauthorized)
                }
            }
            try await app.test(.POST, "/auth/login/finish", headers: ["X-Test-Outcome": "throw"]) { res async throws in
                #expect(res.status == .tooManyRequests)
                #expect(res.headers.first(name: "Retry-After") != nil)
            }
        }
    }

    @Test("A successful auth clears the failure backoff state")
    func testSuccessResetsBackoff() async throws {
        let config = baseConfig(authLimit: 1000, failureThreshold: 2, failureBaseDelay: 5)
        try await withRateLimitedApp(config: config) { app in
            // Two failures — below the threshold, no lock yet.
            for _ in 0..<2 {
                try await app.test(.POST, "/auth/login/finish") { res async throws in
                    #expect(res.status == .unauthorized)
                }
            }
            // A success clears the counter.
            try await app.test(.POST, "/auth/login/finish", headers: ["X-Test-Outcome": "success"]) {
                res async throws in
                #expect(res.status == .ok)
            }
            // Failures start over: a single further failure must not lock out.
            try await app.test(.POST, "/auth/login/finish") { res async throws in
                #expect(res.status == .unauthorized)
            }
        }
    }

    @Test("A spoofed left-most X-Forwarded-For entry can't mint a fresh bucket")
    func testForwardedForUsesRightmostHop() async throws {
        // Trusted proxy appends the real peer, so the right-most entry is the one
        // the client can't forge. Two requests that vary only the left-most
        // (attacker-supplied) entry must share a bucket — otherwise a client could
        // evade the limiter by rotating that value per request.
        try await withRateLimitedApp(config: baseConfig(apiLimit: 1)) { app in
            var first = HTTPHeaders()
            first.add(name: "X-Forwarded-For", value: "1.1.1.1, 9.9.9.9")
            try await app.test(.GET, "/api/things", headers: first) { res async throws in
                #expect(res.status == .ok)
            }
            var second = HTTPHeaders()
            second.add(name: "X-Forwarded-For", value: "2.2.2.2, 9.9.9.9")
            try await app.test(.GET, "/api/things", headers: second) { res async throws in
                #expect(res.status == .tooManyRequests)
            }
        }
    }

    @Test("With two trusted hops the client is read second-from-right, not spoofable")
    func testTrustedProxyHopsSelectsClient() async throws {
        // Topology: client -> TLS terminator -> nginx -> app. The two rightmost
        // XFF entries are appended by nginx and the terminator; the client is the
        // third-from... i.e. hops=2 → second-from-right. Varying only the leftmost
        // (client-supplied) entry must not create a new bucket.
        try await withRateLimitedApp(config: baseConfig(apiLimit: 1, trustedProxyHops: 2)) { app in
            var first = HTTPHeaders()
            first.add(name: "X-Forwarded-For", value: "1.1.1.1, 5.5.5.5, 9.9.9.9")
            try await app.test(.GET, "/api/things", headers: first) { res async throws in
                #expect(res.status == .ok)
            }
            var second = HTTPHeaders()
            second.add(name: "X-Forwarded-For", value: "2.2.2.2, 5.5.5.5, 9.9.9.9")
            try await app.test(.GET, "/api/things", headers: second) { res async throws in
                // Same second-from-right entry (5.5.5.5) → same bucket → throttled.
                #expect(res.status == .tooManyRequests)
            }
        }
    }

    @Test("A distinct client second-from-right gets its own bucket")
    func testTrustedProxyHopsDistinctClients() async throws {
        try await withRateLimitedApp(config: baseConfig(apiLimit: 1, trustedProxyHops: 2)) { app in
            var first = HTTPHeaders()
            first.add(name: "X-Forwarded-For", value: "1.1.1.1, 5.5.5.5, 9.9.9.9")
            try await app.test(.GET, "/api/things", headers: first) { res async throws in
                #expect(res.status == .ok)
            }
            var second = HTTPHeaders()
            second.add(name: "X-Forwarded-For", value: "1.1.1.1, 6.6.6.6, 9.9.9.9")
            try await app.test(.GET, "/api/things", headers: second) { res async throws in
                // Different second-from-right (6.6.6.6) → separate bucket → allowed.
                #expect(res.status == .ok)
            }
        }
    }

    @Test("Disabled config lets all traffic through untouched")
    func testDisabledPassesThrough() async throws {
        try await withRateLimitedApp(config: baseConfig(apiLimit: 1).with { $0.enabled = false }) { app in
            for _ in 0..<5 {
                try await app.test(.GET, "/api/things") { res async throws in
                    #expect(res.status == .ok)
                    #expect(res.headers.first(name: "X-RateLimit-Limit") == nil)
                }
            }
        }
    }
}

private enum TestRateLimitStoreError: Error {
    case unavailable
}

private struct UnavailableRateLimitStore: RateLimitStore {
    func hit(_ key: String, window: Int) async throws -> RateLimitCount {
        throw TestRateLimitStoreError.unavailable
    }

    func readInt(_ key: String) async throws -> Int? {
        throw TestRateLimitStoreError.unavailable
    }

    func writeInt(_ key: String, value: Int, ttl: Int) async throws {
        throw TestRateLimitStoreError.unavailable
    }

    func reset(_ key: String) async throws {
        throw TestRateLimitStoreError.unavailable
    }
}

private struct StalledRateLimitStore: RateLimitStore {
    func hit(_ key: String, window: Int) async throws -> RateLimitCount {
        try await Task.sleep(for: .seconds(60))
        return RateLimitCount(count: 1, ttl: window)
    }

    func readInt(_ key: String) async throws -> Int? { nil }
    func writeInt(_ key: String, value: Int, ttl: Int) async throws {}
    func reset(_ key: String) async throws {}
}

private extension RateLimitConfig {
    /// Small mutating-copy helper for tweaking one field in a test.
    func with(_ mutate: (inout RateLimitConfig) -> Void) -> RateLimitConfig {
        var copy = self
        mutate(&copy)
        return copy
    }
}
