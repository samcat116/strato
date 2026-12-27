import NIOConcurrencyHelpers
import NIOCore
import NIOPosix
import Testing
import Vapor

@testable import App

/// Exercises `GuardedHTTPClient` — the single outbound path every
/// tenant-influenced fetch goes through — against a real origin server.
///
/// The property under test is that **the address validated is the address
/// connected to**: `SSRFGuard` classifying a host is worthless if the connect
/// then re-resolves the name, because a low-TTL record can rebind it to an
/// internal address in between. That is not reproducible with real DNS, so the
/// tests inject the address validator and approve an address the URL's host
/// does *not* resolve to. If the pin works, the origin — sitting at the address
/// the name really resolves to — never sees the request.
///
/// `[::1]` is the stand-in for "an approved address with nothing behind it":
/// the origin binds `127.0.0.1` only, so a connection aimed at IPv6 loopback on
/// the same port is refused rather than silently succeeding.
@Suite("Guarded HTTP Client", .serialized)
struct GuardedHTTPClientTests {
    private static func hasIPv6Loopback() async -> Bool {
        let bootstrap = ServerBootstrap(group: MultiThreadedEventLoopGroup.singleton)
        guard let channel = try? await bootstrap.bind(host: "::1", port: 0).get() else { return false }
        try? await channel.close()
        return true
    }

    /// An origin server on `address` that counts the requests that actually
    /// reached it, plus a second bare application to host the client under test.
    private func withOrigin(
        on address: String = "127.0.0.1",
        _ test: (Application, Int, NIOLockedValueBox<Int>) async throws -> Void
    ) async throws {
        var env = Environment.testing
        env.arguments = ["vapor"]

        let origin = try await Application.make(env)
        origin.logger.logLevel = .error
        let hits = NIOLockedValueBox(0)
        origin.get("ping") { _ -> String in
            hits.withLockedValue { $0 += 1 }
            return "pong"
        }
        try await origin.server.start(address: .hostname(address, port: 0))

        let app = try await Application.make(env)
        app.logger.logLevel = .error

        func teardown() async {
            await origin.server.shutdown()
            try? await origin.asyncShutdown()
            try? await app.asyncShutdown()
        }

        do {
            guard let port = origin.http.server.shared.localAddress?.port else {
                Issue.record("origin server did not report a bound port")
                await teardown()
                return
            }
            try await test(app, port, hits)
        } catch {
            await teardown()
            throw error
        }
        await teardown()
    }

    /// A generous request timeout on purpose: the client's own (shorter)
    /// connect timeout should be what a dead address trips, not the caller's
    /// deadline — only the former is classified as a connect failure.
    private func get(_ url: String, timeout: TimeAmount = .seconds(30)) -> ClientRequest {
        ClientRequest(method: .GET, url: URI(string: url), headers: [:], body: nil, timeout: timeout)
    }

    /// The rebind simulation: validation approves `::1`, the URL's host resolves
    /// to `127.0.0.1` where the origin is listening. The fetch must fail rather
    /// than reach the origin — the connection followed the validated address,
    /// not a second, independent resolution of the name.
    @Test("Connects to the validated address, not a re-resolution of the name")
    func pinsTheValidatedAddress() async throws {
        try await withOrigin { app, port, hits in
            app.guardedHTTPClient = GuardedHTTPClient(app: app, validator: { _ in ["::1"] })

            await #expect(throws: (any Error).self) {
                try await app.guardedHTTPClient.send(self.get("http://localhost:\(port)/ping"))
            }
            #expect(hits.withLockedValue { $0 } == 0)
        }
    }

    /// The `dnsOverride` key is matched against the host AsyncHTTPClient parses
    /// out of the request URL, so a host that differs only in case would miss
    /// the pin — and the connection would resolve the name fresh while
    /// validation still "passed". A missed pin here would show up as a *hit* on
    /// the origin, because `LOCALHOST` resolves to where it is listening.
    @Test("Pin is not defeated by host case")
    func pinMatchesRegardlessOfHostCase() async throws {
        try await withOrigin { app, port, hits in
            app.guardedHTTPClient = GuardedHTTPClient(app: app, validator: { _ in ["::1"] })

            await #expect(throws: (any Error).self) {
                try await app.guardedHTTPClient.send(self.get("http://LOCALHOST:\(port)/ping"))
            }
            #expect(hits.withLockedValue { $0 } == 0)
        }
    }

    /// `dnsOverride` takes one address per host, so pinning to the first
    /// approved address alone would turn a dead address into an outage — for a
    /// multi-gigabyte image download, a new availability failure mode. The
    /// remaining approved addresses are tried when the connection cannot be
    /// established.
    @Test("A dead first address falls over to the next approved address")
    func failsOverToNextApprovedAddress() async throws {
        try await withOrigin { app, port, hits in
            app.guardedHTTPClient = GuardedHTTPClient(
                app: app, validator: { _ in ["::1", "127.0.0.1"] })

            let response = try await app.guardedHTTPClient.send(
                self.get("http://localhost:\(port)/ping"))

            #expect(response.status == .ok)
            #expect(response.body.map { String(buffer: $0) } == "pong")
            #expect(hits.withLockedValue { $0 } == 1)
        }
    }

    /// A network without IPv4 drops packets instead of refusing them, and the
    /// resolver lists every IPv4 address before the first IPv6 one. Trying them
    /// in that order takes five seconds each, longer than a caller waits for a
    /// registry. `192.0.2.0/24` is reserved for documentation, so nothing
    /// answers there.
    @Test(
        "Unreachable IPv4 addresses do not delay a host that also has IPv6",
        .enabled("needs an IPv6 loopback address") { await GuardedHTTPClientTests.hasIPv6Loopback() })
    func racesAddressFamilies() async throws {
        try await withOrigin(on: "::1") { app, port, hits in
            app.guardedHTTPClient = GuardedHTTPClient(
                app: app, validator: { _ in ["192.0.2.1", "192.0.2.2", "192.0.2.3", "::1"] })

            var response: ClientResponse?
            let elapsed = try await ContinuousClock().measure {
                response = try await app.guardedHTTPClient.send(self.get("http://localhost:\(port)/ping"))
            }

            #expect(response?.status == .ok)
            #expect(hits.withLockedValue { $0 } == 1)
            #expect(elapsed < .seconds(4))
        }
    }

    /// Every attempt starts 250 ms after the one before, so the 21st starts when
    /// the first has used up its five seconds. It must still get its own.
    @Test(
        "The last of many addresses is reached when all others are dead",
        .enabled("needs an IPv6 loopback address") { await GuardedHTTPClientTests.hasIPv6Loopback() })
    func reachesTheLastAddress() async throws {
        try await withOrigin(on: "::1") { app, port, hits in
            let dead = (1...24).map { "2001:db8::\($0)" }
            app.guardedHTTPClient = GuardedHTTPClient(
                app: app, validator: { _ in ["192.0.2.1"] + dead + ["::1"] })

            let response = try await app.guardedHTTPClient.send(self.get("http://localhost:\(port)/ping"))

            #expect(response.status == .ok)
            #expect(hits.withLockedValue { $0 } == 1)
        }
    }

    /// A service that restarts refuses connections on all its addresses for a
    /// moment. A pinned client's pool rides that out, so the race must too.
    @Test("A host that refuses for a moment is tried again")
    func retriesWhileEveryAddressRefuses() async throws {
        try await withOrigin { app, port, _ in
            // The origin only lends its port number: it listens on another address.
            var env = Environment.testing
            env.arguments = ["vapor"]
            let late = try await Application.make(env)
            late.logger.logLevel = .error
            late.get("ping") { _ in "back" }
            app.guardedHTTPClient = GuardedHTTPClient(app: app, validator: { _ in ["127.0.0.3", "::1"] })

            let fetch = Task { try await app.guardedHTTPClient.send(self.get("http://localhost:\(port)/ping")) }
            try await Task.sleep(for: .milliseconds(500))
            try await late.server.start(address: .hostname("127.0.0.3", port: port))
            let result = await fetch.result
            await late.server.shutdown()
            try await late.asyncShutdown()

            #expect(try result.get().body.map { String(buffer: $0) } == "back")
        }
    }

    /// Nothing answers in either documentation range, so the race lasts its
    /// whole budget, just under six seconds. Trying the four addresses again one
    /// by one would take twenty more, and a caller such as a webhook delivery
    /// holds its slot for all of it.
    @Test("A host that no address reaches fails after one race")
    func unreachableHostFailsAfterOneRace() async throws {
        try await withOrigin { app, port, _ in
            app.guardedHTTPClient = GuardedHTTPClient(
                app: app, validator: { _ in ["192.0.2.1", "192.0.2.2", "2001:db8::1", "2001:db8::2"] })

            let elapsed = await ContinuousClock().measure {
                await #expect(throws: (any Error).self) {
                    try await app.guardedHTTPClient.send(self.get("http://localhost:\(port)/ping"))
                }
            }
            #expect(elapsed < .seconds(9))
        }
    }

    @Test("Cancelling a fetch ends the race at once")
    func cancellationEndsTheRace() async throws {
        try await withOrigin { app, port, _ in
            app.guardedHTTPClient = GuardedHTTPClient(
                app: app, validator: { _ in ["192.0.2.1", "2001:db8::1"] })

            let elapsed = await ContinuousClock().measure {
                let fetch = Task { try await app.guardedHTTPClient.send(self.get("http://localhost:\(port)/ping")) }
                try? await Task.sleep(for: .milliseconds(100))
                fetch.cancel()
                await #expect(throws: (any Error).self) { try await fetch.value }
            }
            #expect(elapsed < .seconds(3))
        }
    }

    /// A host can have any number of addresses, so attempts that outlive their
    /// fetch would pile up open sockets.
    @Test("Cancelling a race closes its open attempts and starts no more")
    func cancellationClosesAttempts() async throws {
        let race = GuardedHTTPClient.ConnectionRace()
        func makeChannel() async throws -> any Channel {
            try await DatagramBootstrap(group: MultiThreadedEventLoopGroup.singleton)
                .bind(host: "127.0.0.1", port: 0).get()
        }
        let open = try await makeChannel()
        let late = try await makeChannel()

        await #expect(throws: CancellationError.self) {
            _ = try await withCheckedThrowingContinuation { continuation in
                #expect(race.begin(continuation))
                _ = race.admit(open)
                race.cancel()
            }
        }
        try await open.closeFuture.get()
        await #expect(throws: CancellationError.self) { try await race.admit(late).get() }
        try await late.close()
    }

    @Test("Cancelling a fetch from a host with a thousand addresses ends at once")
    func cancellationWithManyAddresses() async throws {
        try await withOrigin { app, port, _ in
            let dead = (1...1000).map { "2001:db8::\($0)" }
            app.guardedHTTPClient = GuardedHTTPClient(app: app, validator: { _ in ["192.0.2.1"] + dead })

            let elapsed = await ContinuousClock().measure {
                let fetch = Task { try await app.guardedHTTPClient.send(self.get("http://localhost:\(port)/ping")) }
                try? await Task.sleep(for: .milliseconds(600))
                fetch.cancel()
                await #expect(throws: (any Error).self) { try await fetch.value }
            }
            #expect(elapsed < .seconds(3))
        }
    }

    /// Racing must not widen the pin: with both families approved and neither
    /// listening, the fetch fails instead of finding the origin by name.
    @Test("Racing only connects to approved addresses")
    func racingStaysOnApprovedAddresses() async throws {
        try await withOrigin { app, port, hits in
            app.guardedHTTPClient = GuardedHTTPClient(
                app: app, validator: { _ in ["127.0.0.2", "::1"] })

            await #expect(throws: (any Error).self) {
                try await app.guardedHTTPClient.send(self.get("http://localhost:\(port)/ping"))
            }
            #expect(hits.withLockedValue { $0 } == 0)
        }
    }

    /// A `user:pass@host` URL is where two parsers are most likely to disagree
    /// about which part is the host — exactly the case that makes a pin miss
    /// silently — and no guarded fetch needs credentials in the URL.
    @Test("Rejects a URL with embedded credentials")
    func rejectsEmbeddedCredentials() async throws {
        try await withOrigin { app, port, hits in
            app.guardedHTTPClient = GuardedHTTPClient(app: app, validator: { _ in ["127.0.0.1"] })

            await #expect(throws: SSRFGuard.BlockedHostError.self) {
                try await app.guardedHTTPClient.send(
                    self.get("http://user:pass@localhost:\(port)/ping"))
            }
            #expect(hits.withLockedValue { $0 } == 0)
        }
    }

    /// When the guard approves nothing there is nothing to pin to — that only
    /// happens where private hosts are deliberately allowed
    /// (`.testing`/`.development`, or `IMAGE_FETCH_ALLOW_PRIVATE_HOSTS`). The
    /// fetch still goes out, through `app.client`, so a scripted client
    /// installed by a test is still honored.
    @Test("Falls back to the shared client when there is nothing to pin")
    func fallsBackWhenNothingToPin() async throws {
        try await withOrigin { app, port, hits in
            app.guardedHTTPClient = GuardedHTTPClient(app: app, validator: { _ in [] })

            let response = try await app.guardedHTTPClient.send(
                self.get("http://localhost:\(port)/ping"))

            #expect(response.status == .ok)
            #expect(hits.withLockedValue { $0 } == 1)
        }
    }

    /// A host that is already an IP literal has no name to rebind, so it takes
    /// the unpinned path — and must still reach its destination.
    @Test("An IP-literal host needs no pin and still connects")
    func ipLiteralHostConnects() async throws {
        try await withOrigin { app, port, hits in
            app.guardedHTTPClient = GuardedHTTPClient(app: app, validator: { _ in ["127.0.0.1"] })

            let response = try await app.guardedHTTPClient.send(
                self.get("http://127.0.0.1:\(port)/ping"))

            #expect(response.status == .ok)
            #expect(hits.withLockedValue { $0 } == 1)
        }
    }
}
