import Foundation
import Logging
import StratoShared
import Synchronization
import Testing

@testable import StratoAgentCore

@Suite("Metadata Guest Identity Tests")
struct MetadataIdentityTests {
    private enum MintFailure: Error { case unavailable }

    private enum MintOutcome: Sendable {
        case token(GuestJWTSVIDResponse)
        case failure
    }

    private actor ScriptedMinter {
        private var outcomes: [MintOutcome]
        private(set) var requests: [(UUID, String, Int)] = []

        init(_ outcomes: [MintOutcome]) { self.outcomes = outcomes }

        func mint(vmId: UUID, audience: String, ttlSeconds: Int) throws -> GuestJWTSVIDResponse {
            requests.append((vmId, audience, ttlSeconds))
            guard !outcomes.isEmpty else { throw MintFailure.unavailable }
            switch outcomes.removeFirst() {
            case .token(let response): return response
            case .failure: throw MintFailure.unavailable
            }
        }

        var requestCount: Int { requests.count }
    }

    private static let networkId = UUID()
    private static let source = "10.0.0.5"
    private static let audience = "spiffe://strato.local/control-plane"

    private static func instance(
        vmId: UUID,
        identity: IdentityPolicy?
    ) -> InstanceMetadata {
        InstanceMetadata(
            instanceId: vmId,
            projectId: UUID(),
            nics: [
                MetadataNIC(
                    deviceName: "net0", macAddress: "52:54:00:00:00:01",
                    networkId: networkId, networkName: "tenant",
                    ipAddress: source, prefixLength: 24)
            ],
            identity: identity,
            serviceEnabled: true)
    }

    private static func request(
        _ method: String,
        _ target: String,
        token: String? = nil
    ) -> MetadataRequest {
        var headers: [(name: String, value: String)] = []
        if let token { headers.append((MetadataHeaderName.token, token)) }
        return MetadataRequest(
            method: method, target: target, headers: MetadataHeaders(headers),
            source: MetadataCallerAddress(source)!)
    }

    private static func session(
        from responder: MetadataResponder,
        at now: ContinuousClock.Instant
    ) async -> String {
        await responder.respond(
            to: MetadataRequest(
                method: "PUT", target: MetadataRouter.tokenPath,
                headers: MetadataHeaders([(MetadataHeaderName.tokenTTL, "600")]),
                source: MetadataCallerAddress(source)!),
            at: now
        ).body
    }

    private static func endpoint(_ audience: String = audience) -> String {
        let encoded = audience.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed)!
        return "\(MetadataRouter.identityPath)?audience=\(encoded)"
    }

    private static func token(
        _ value: String,
        vmId: UUID,
        issuedAt: Date,
        expiresAt: Date
    ) -> GuestJWTSVIDResponse {
        GuestJWTSVIDResponse(
            token: value,
            spiffeId: "spiffe://strato.local/vm/\(vmId.uuidString)",
            audiences: [audience],
            expiresAt: expiresAt,
            issuedAt: issuedAt)
    }

    @Test("A valid IMDSv2 session is required")
    func sessionIsRequired() async {
        let vmId = UUID()
        let minter = ScriptedMinter([])
        let responder = MetadataResponder(
            snapshot: MetadataSnapshot(
                networkId: Self.networkId, origin: .live,
                instances: [
                    Self.instance(
                        vmId: vmId,
                        identity: IdentityPolicy(
                            spiffeId: "spiffe://strato.local/vm/\(vmId.uuidString)",
                            audiences: [Self.audience], ttlSeconds: 900))
                ]),
            identityMinter: GuestIdentityMinter { vmId, audience, ttl in
                try await minter.mint(vmId: vmId, audience: audience, ttlSeconds: ttl)
            },
            logger: Logger(label: "test"))

        let response = await responder.respond(
            to: Self.request("GET", Self.endpoint()), at: .now)
        #expect(response.status == 401)
        #expect(await minter.requestCount == 0)
    }

    @Test("An audience outside the VM policy is rejected before minting")
    func audienceAllowlistIsEnforced() async {
        let vmId = UUID()
        let minter = ScriptedMinter([])
        let responder = MetadataResponder(
            snapshot: MetadataSnapshot(
                networkId: Self.networkId, origin: .live,
                instances: [
                    Self.instance(
                        vmId: vmId,
                        identity: IdentityPolicy(
                            spiffeId: "spiffe://strato.local/vm/\(vmId.uuidString)",
                            audiences: [Self.audience], ttlSeconds: 900))
                ]),
            identityMinter: GuestIdentityMinter { vmId, audience, ttl in
                try await minter.mint(vmId: vmId, audience: audience, ttlSeconds: ttl)
            },
            logger: Logger(label: "test"))
        let now = ContinuousClock.now
        let session = await Self.session(from: responder, at: now)

        let response = await responder.respond(
            to: Self.request("GET", Self.endpoint("https://untrusted.example"), token: session),
            at: now)
        #expect(response.status == 403)
        #expect(await minter.requestCount == 0)
    }

    @Test("Identity-disabled VMs receive the same 404 as an unknown surface")
    func disabledIdentityIsHidden() async {
        let vmId = UUID()
        let minter = ScriptedMinter([])
        let responder = MetadataResponder(
            snapshot: MetadataSnapshot(
                networkId: Self.networkId, origin: .live,
                instances: [
                    Self.instance(
                        vmId: vmId,
                        identity: IdentityPolicy(
                            spiffeId: "spiffe://strato.local/vm/\(vmId.uuidString)"))
                ]),
            identityMinter: GuestIdentityMinter { vmId, audience, ttl in
                try await minter.mint(vmId: vmId, audience: audience, ttlSeconds: ttl)
            },
            logger: Logger(label: "test"))
        let now = ContinuousClock.now
        let session = await Self.session(from: responder, at: now)

        let response = await responder.respond(
            to: Self.request("GET", Self.endpoint(), token: session), at: now)
        #expect(response.status == 404)
        #expect(await minter.requestCount == 0)
    }

    @Test("Tokens refresh at half-life and a failed refresh serves the still-valid token")
    func refreshAndFallback() async {
        let vmId = UUID()
        let wallStart = Date(timeIntervalSince1970: 2_000_000_000)
        let first = Self.token(
            "token-a", vmId: vmId, issuedAt: wallStart,
            expiresAt: wallStart.addingTimeInterval(300))
        let secondIssued = wallStart.addingTimeInterval(151)
        let second = Self.token(
            "token-b", vmId: vmId, issuedAt: secondIssued,
            expiresAt: secondIssued.addingTimeInterval(300))
        let minter = ScriptedMinter([.token(first), .token(second), .failure])
        let policy = IdentityPolicy(
            spiffeId: "spiffe://strato.local/vm/\(vmId.uuidString)",
            audiences: [Self.audience], ttlSeconds: 900)
        let responder = MetadataResponder(
            snapshot: MetadataSnapshot(
                networkId: Self.networkId, origin: .live,
                instances: [Self.instance(vmId: vmId, identity: policy)]),
            identityMinter: GuestIdentityMinter { vmId, audience, ttl in
                try await minter.mint(vmId: vmId, audience: audience, ttlSeconds: ttl)
            },
            logger: Logger(label: "test"))
        let monotonic = ContinuousClock.now
        let session = await Self.session(from: responder, at: monotonic)
        let request = Self.request("GET", Self.endpoint(), token: session)

        let initial = await responder.respond(to: request, at: monotonic, wallTime: wallStart)
        #expect(initial.body == "token-a")

        // One second beyond A's half-life refreshes while A is still valid.
        let refreshed = await responder.respond(
            to: request, at: monotonic,
            wallTime: wallStart.addingTimeInterval(151))
        #expect(refreshed.body == "token-b")

        // B reaches its half-life; the third mint fails, so B is served rather
        // than turning a transient SPIRE outage into an IMDS error.
        let fallback = await responder.respond(
            to: request, at: monotonic,
            wallTime: wallStart.addingTimeInterval(302))
        #expect(fallback.status == 200)
        #expect(fallback.body == "token-b")
        #expect(await minter.requestCount == 3)
        let requests = await minter.requests
        #expect(requests.map { $0.2 } == [300, 300, 300])
    }

    @Test("A policy change invalidates a still-fresh cached token")
    func policyChangeInvalidatesCache() async {
        let vmId = UUID()
        let wallStart = Date(timeIntervalSince1970: 2_000_000_000)
        let first = Self.token(
            "token-a", vmId: vmId, issuedAt: wallStart,
            expiresAt: wallStart.addingTimeInterval(300))
        let second = Self.token(
            "token-b", vmId: vmId, issuedAt: wallStart.addingTimeInterval(1),
            expiresAt: wallStart.addingTimeInterval(121))
        let minter = ScriptedMinter([.token(first), .token(second)])
        let initialPolicy = IdentityPolicy(
            spiffeId: "spiffe://strato.local/vm/\(vmId.uuidString)",
            audiences: [Self.audience], ttlSeconds: 900)
        let responder = MetadataResponder(
            snapshot: MetadataSnapshot(
                networkId: Self.networkId, origin: .live,
                instances: [Self.instance(vmId: vmId, identity: initialPolicy)]),
            identityMinter: GuestIdentityMinter { vmId, audience, ttl in
                try await minter.mint(vmId: vmId, audience: audience, ttlSeconds: ttl)
            },
            logger: Logger(label: "test"))
        let monotonic = ContinuousClock.now
        let session = await Self.session(from: responder, at: monotonic)
        let request = Self.request("GET", Self.endpoint(), token: session)

        let initial = await responder.respond(to: request, at: monotonic, wallTime: wallStart)
        #expect(initial.body == "token-a")

        let tightenedPolicy = IdentityPolicy(
            spiffeId: initialPolicy.spiffeID,
            audiences: initialPolicy.audiences.values,
            ttlSeconds: 120)
        await responder.update(
            MetadataSnapshot(
                networkId: Self.networkId, origin: .live,
                instances: [Self.instance(vmId: vmId, identity: tightenedPolicy)]))

        let afterUpdate = await responder.respond(
            to: request, at: monotonic,
            wallTime: wallStart.addingTimeInterval(1))
        #expect(afterUpdate.body == "token-b")
        let requests = await minter.requests
        #expect(requests.map { $0.2 } == [300, 120])
    }

    @Test("A mint response cannot exceed the policy lifetime")
    func policyLifetimeBoundsResponse() async {
        let vmId = UUID()
        let wallStart = Date(timeIntervalSince1970: 2_000_000_000)
        let tooLong = Self.token(
            "too-long", vmId: vmId, issuedAt: wallStart,
            expiresAt: wallStart.addingTimeInterval(121))
        let minter = ScriptedMinter([.token(tooLong)])
        let policy = IdentityPolicy(
            spiffeId: "spiffe://strato.local/vm/\(vmId.uuidString)",
            audiences: [Self.audience], ttlSeconds: 120)
        let responder = MetadataResponder(
            snapshot: MetadataSnapshot(
                networkId: Self.networkId, origin: .live,
                instances: [Self.instance(vmId: vmId, identity: policy)]),
            identityMinter: GuestIdentityMinter { vmId, audience, ttl in
                try await minter.mint(vmId: vmId, audience: audience, ttlSeconds: ttl)
            },
            logger: Logger(label: "test"))
        let monotonic = ContinuousClock.now
        let session = await Self.session(from: responder, at: monotonic)

        let response = await responder.respond(
            to: Self.request("GET", Self.endpoint(), token: session),
            at: monotonic,
            wallTime: wallStart)

        #expect(response.status == 503)
        let requests = await minter.requests
        #expect(requests.map { $0.2 } == [120])
    }

    @Test("A token that expires while minting is never served")
    func expiryIsRecheckedAfterMint() async {
        let vmId = UUID()
        let wallStart = Date(timeIntervalSince1970: 2_000_000_000)
        let currentDate = Mutex(wallStart)
        let cache = GuestIdentityTokenCache(
            currentDate: { currentDate.withLock { $0 } })
        let response = Self.token(
            "already-expired", vmId: vmId, issuedAt: wallStart,
            expiresAt: wallStart.addingTimeInterval(1))
        let policy = IdentityPolicy(
            spiffeId: "spiffe://strato.local/vm/\(vmId.uuidString)",
            audiences: [Self.audience], ttlSeconds: 1)
        let responder = MetadataResponder(
            snapshot: MetadataSnapshot(
                networkId: Self.networkId, origin: .live,
                instances: [Self.instance(vmId: vmId, identity: policy)]),
            identityTokens: cache,
            identityMinter: GuestIdentityMinter { _, _, _ in
                currentDate.withLock { $0 = wallStart.addingTimeInterval(2) }
                return response
            },
            logger: Logger(label: "test"))
        let monotonic = ContinuousClock.now
        let session = await Self.session(from: responder, at: monotonic)

        let result = await responder.respond(
            to: Self.request("GET", Self.endpoint(), token: session),
            at: monotonic,
            wallTime: wallStart)

        #expect(result.status == 503)
    }

    /// Asks a cache for a token when the control plane's clock reads
    /// `controlPlaneNow` and the host's differs from it by `hostOffset`.
    private static func mint(
        hostOffset: TimeInterval,
        lifetime: TimeInterval = 300,
        ttlSeconds: Int = 300
    ) async throws -> GuestJWTSVIDResponse {
        let vmId = UUID()
        let hostNow = controlPlaneNow.addingTimeInterval(hostOffset)
        let cache = GuestIdentityTokenCache(currentDate: { hostNow })
        let response = token(
            "token", vmId: vmId, issuedAt: controlPlaneNow,
            expiresAt: controlPlaneNow.addingTimeInterval(lifetime))
        return try await cache.token(
            vmId: vmId, audience: audience,
            policy: IdentityPolicy(
                spiffeId: "spiffe://strato.local/vm/\(vmId.uuidString)",
                audiences: [audience], ttlSeconds: ttlSeconds),
            now: hostNow,
            minter: GuestIdentityMinter { _, _, _ in response })
    }

    private static let controlPlaneNow = Date(timeIntervalSince1970: 2_000_000_000)

    @Test(
        "A token is served when the host's clock is a little behind or ahead",
        arguments: [-60, -5, -1.1, -0.5, 0, 0.5, 1.1, 5, 60, 200])
    func smallClockOffsetIsAccepted(hostOffset: TimeInterval) async throws {
        #expect(try await Self.mint(hostOffset: hostOffset).token == "token")
    }

    @Test("A short-lived token is served on a host whose clock is past its expiry")
    func shortTokenOnHostAhead() async throws {
        #expect(try await Self.mint(hostOffset: 15, lifetime: 10, ttlSeconds: 10).token == "token")
    }

    @Test("A one-second token is served when it arrives at once", arguments: [-5, 0, 0.9, 5])
    func oneSecondTokenIsServed(hostOffset: TimeInterval) async throws {
        #expect(try await Self.mint(hostOffset: hostOffset, lifetime: 1, ttlSeconds: 1).token == "token")
    }

    @Test("A token that lives longer than requested is refused whatever the clocks say", arguments: [-5, 0, 5])
    func longLifetimeIsRefusedWithClockOffset(hostOffset: TimeInterval) async {
        await #expect(throws: GuestIdentityMintingError.invalidResponse) {
            try await Self.mint(hostOffset: hostOffset, lifetime: 301)
        }
    }

    @Test("Clocks that are too far apart are named with the difference")
    func largeClockOffsetIsReported() async {
        let behind = await #expect(throws: GuestIdentityMintingError.self) {
            try await Self.mint(hostOffset: -90)
        }
        #expect(behind == .clockMismatch(hostOffset: -90))
        #expect(behind.map { "\($0)" }?.contains("90.0 seconds behind the control plane's") == true)

        let ahead = await #expect(throws: GuestIdentityMintingError.self) {
            try await Self.mint(hostOffset: 401)
        }
        #expect(ahead == .clockMismatch(hostOffset: 401))
        #expect(ahead.map { "\($0)" }?.contains("401.0 seconds ahead of the control plane's") == true)
    }

    @Test("A cached token refreshes at half-life and expires by the host's clock", arguments: [-30, 31])
    func cacheFollowsHostClock(hostOffset: TimeInterval) async throws {
        let vmId = UUID()
        let hostNow = Self.controlPlaneNow.addingTimeInterval(hostOffset)
        let clock = Mutex(hostNow)
        let cache = GuestIdentityTokenCache(currentDate: { clock.withLock { $0 } })
        let scripted = ScriptedMinter([
            .token(
                Self.token(
                    "token", vmId: vmId, issuedAt: Self.controlPlaneNow,
                    expiresAt: Self.controlPlaneNow.addingTimeInterval(300)))
        ])
        let policy = IdentityPolicy(
            spiffeId: "spiffe://strato.local/vm/\(vmId.uuidString)",
            audiences: [Self.audience], ttlSeconds: 300)
        func ask(after seconds: TimeInterval) async throws -> String {
            let now = hostNow.addingTimeInterval(seconds)
            clock.withLock { $0 = now }
            return try await cache.token(
                vmId: vmId, audience: Self.audience, policy: policy, now: now,
                minter: GuestIdentityMinter { vmId, audience, ttl in
                    try await scripted.mint(vmId: vmId, audience: audience, ttlSeconds: ttl)
                }
            ).token
        }

        #expect(try await ask(after: 0) == "token")
        #expect(try await ask(after: 148) == "token")
        #expect(await scripted.requestCount == 1)
        // Every later mint fails, so the cached token is served until it expires.
        #expect(try await ask(after: 151) == "token")
        #expect(try await ask(after: 298) == "token")
        #expect(await scripted.requestCount == 3)
        await #expect(throws: MintFailure.self) { try await ask(after: 300) }
    }

    @Test(
        "A slow answer never keeps a cached token past its expiry",
        arguments: [-30, -5, 0, 30])
    func slowAnswerDoesNotExtendExpiry(hostOffset: TimeInterval) async throws {
        let vmId = UUID()
        let requestedAt = Self.controlPlaneNow.addingTimeInterval(hostOffset)
        let clock = Mutex(requestedAt)
        let cache = GuestIdentityTokenCache(currentDate: { clock.withLock { $0 } })
        let policy = IdentityPolicy(
            spiffeId: "spiffe://strato.local/vm/\(vmId.uuidString)",
            audiences: [Self.audience], ttlSeconds: 300)
        let response = Self.token(
            "token", vmId: vmId, issuedAt: Self.controlPlaneNow,
            expiresAt: Self.controlPlaneNow.addingTimeInterval(300))

        // Issued at once, but the answer takes ten seconds to arrive.
        let first = try await cache.token(
            vmId: vmId, audience: Self.audience, policy: policy, now: requestedAt,
            minter: GuestIdentityMinter { _, _, _ in
                clock.withLock { $0 = requestedAt.addingTimeInterval(10) }
                return response
            })
        #expect(first.token == "token")

        let expiry = requestedAt.addingTimeInterval(300)
        clock.withLock { $0 = expiry }
        await #expect(throws: MintFailure.self) {
            try await cache.token(
                vmId: vmId, audience: Self.audience, policy: policy, now: expiry,
                minter: GuestIdentityMinter { _, _, _ in throw MintFailure.unavailable })
        }
    }
}
