import Crypto
import Foundation
import Logging
import NIOConcurrencyHelpers
import SPIFFEKit
import StratoShared
import Testing
import X509

@testable import StratoAgentSPIFFE

@Suite("Guest certificate manager", .timeLimit(.minutes(1)))
struct GuestCertificateManagerTests {
    private static let domain = "org-0123456789abcdef.strato.local"

    private static func assignment(
        _ guest: GuestWorkload, placement: Int64 = 1, generation: Int64 = 1
    ) -> GuestCertificateManager.Desired {
        .init(
            generation: generation,
            certificate: .assigned(
                .init(
                    identity: SPIFFEIdentity(trustDomain: domain, path: guest.spiffePath),
                    placementGeneration: placement)))
    }

    private static func manager(
        _ authority: FakeAuthority, clock: ManualSleep = ManualSleep(), concurrentRequests: Int = 8
    ) -> GuestCertificateManager {
        var timing = GuestCertificateManager.Timing()
        timing.jitter = 1...1
        timing.sleep = { try await clock.sleep($0) }
        return GuestCertificateManager(
            concurrentRequests: concurrentRequests, timing: timing, meter: GuestIdentityMeter(),
            logger: Logger(label: "test")
        ) { try await authority.issue($0, $1) }
    }

    @Test("Every guest gets a certificate of its own, with a bounded number of requests at once")
    func concurrentGuests() async throws {
        let authority = FakeAuthority(answersAfter: .milliseconds(5))
        let manager = Self.manager(authority, concurrentRequests: 3)
        let guests = (0..<20).map { GuestWorkload(kind: $0.isMultiple(of: 2) ? .vm : .sandbox, id: UUID()) }
        await manager.reconcile(Dictionary(uniqueKeysWithValues: guests.map { ($0, Self.assignment($0)) }))

        var keys: Set<[UInt8]> = []
        for guest in guests {
            let credential = try await manager.credential(for: guest)
            #expect(credential.belongs(to: guest))
            keys.insert(credential.privateKey)
        }
        #expect(keys.count == guests.count)
        #expect(authority.mostAtOnce <= 3)
        // A sync that changes nothing asks for nothing.
        await manager.reconcile(Dictionary(uniqueKeysWithValues: guests.map { ($0, Self.assignment($0)) }))
        #expect(authority.requests.count == guests.count)
        await manager.shutdown()
    }

    @Test("Renewal happens at half of the lifetime, with a new key and the bundle of that moment")
    func renewalAndBundleRotation() async throws {
        let authority = FakeAuthority()
        let clock = ManualSleep()
        let manager = Self.manager(authority, clock: clock)
        let guest = GuestWorkload(kind: .vm, id: UUID())
        await manager.reconcile([guest: Self.assignment(guest)])
        let first = try await manager.credential(for: guest)

        let pause = try await clock.next()
        #expect(abs(pause.components.seconds - 450) <= 2)
        authority.rotateRoot()
        clock.wake()
        let second = try await manager.credential(for: guest) { $0 != first }
        #expect(second.bundleSequence == 2)
        #expect(second.bundle != first.bundle)
        #expect(second.privateKey != first.privateKey)
        await manager.shutdown()
    }

    @Test("Failed renewals back off and keep the certificate until it expires")
    func backoff() async throws {
        let authority = FakeAuthority()
        authority.lifetime = 4
        let clock = ManualSleep()
        let manager = Self.manager(authority, clock: clock)
        let guest = GuestWorkload(kind: .sandbox, id: UUID())
        await manager.reconcile([guest: Self.assignment(guest)])
        let credential = try await manager.credential(for: guest)

        authority.failure = Unreachable()
        _ = try await clock.next()
        clock.wake()
        #expect(try await clock.next() == .seconds(1))
        #expect(await manager.state(of: guest) == .issued(credential))

        try await Task.sleep(for: .seconds(max(0, credential.notAfter.timeIntervalSinceNow) + 0.01))
        clock.wake()
        #expect(try await clock.next() == .seconds(2))
        #expect(await manager.state(of: guest) == .issuing)
        for expected in [4, 8, 16, 32, 64, 128, 256, 300, 300] {
            clock.wake()
            #expect(try await clock.next() == .seconds(expected))
        }

        // The control plane is back.
        authority.failure = nil
        clock.wake()
        #expect(try await manager.credential(for: guest) != credential)
        await manager.shutdown()
    }

    @Test("A refusal withdraws the certificate, and a later yes restores it", arguments: [403, 404, 409])
    func refusal(status: Int) async throws {
        let authority = FakeAuthority()
        let clock = ManualSleep()
        let manager = Self.manager(authority, clock: clock)
        let guest = GuestWorkload(kind: .vm, id: UUID())
        await manager.reconcile([guest: Self.assignment(guest)])
        _ = try await manager.credential(for: guest)

        let refusal = try #require(GuestCertificateManager.Withdrawn(status: status))
        authority.failure = refusal
        _ = try await clock.next()
        clock.wake()
        _ = try await clock.next()
        #expect(await manager.state(of: guest) == .withheld(refusal.reason))
        authority.failure = nil
        clock.wake()
        _ = try await manager.credential(for: guest)
        await manager.shutdown()
    }

    @Test("Health follows a guest through issuing, failing, refusal and expiry")
    func health() async throws {
        let authority = FakeAuthority()
        let clock = ManualSleep()
        let manager = Self.manager(authority, clock: clock)
        #expect(await manager.health() == nil)

        let guest = GuestWorkload(kind: .vm, id: UUID())
        authority.failure = Unreachable()
        await manager.reconcile([guest: Self.assignment(guest)])
        _ = try await clock.next()
        var health = try #require(await manager.health(at: Date(timeIntervalSinceNow: 60)))
        #expect(!health.hasSandboxes)
        #expect(health.vms.issuing == 1)
        #expect(health.vms.failing == 1)
        #expect(health.vms.longestFailureSeconds >= 60)
        #expect(health.vms.issues.unreachable == 1)
        #expect(health.vms.channelsMissing == 1)

        authority.failure = GuestCertificateManager.Unavailable("HTTP 503")
        clock.wake()
        _ = try await clock.next()
        authority.failure = nil
        clock.wake()
        let credential = try await manager.credential(for: guest)
        _ = try await clock.next()
        health = try #require(await manager.health())
        #expect(health.vms.ready == 1)
        #expect(health.vms.failing == 0)
        #expect(health.vms.longestFailureSeconds == 0)
        #expect(health.vms.issues.unavailable == 1)
        #expect(health.vms.issues.issued == 1)
        #expect(health.vms.renewals == .none)

        // Two thirds of it gone, and all of it.
        health = try #require(await manager.health(at: credential.notAfter.addingTimeInterval(-200)))
        #expect(health.vms.ready == 0)
        #expect(health.vms.expiring == 1)
        #expect(health.vms.oldestBundleAgeSeconds > 600)
        health = try #require(await manager.health(at: credential.notAfter))
        #expect(health.vms.expiring == 0)
        #expect(health.vms.issuing == 1)

        authority.lie = .key
        clock.wake()
        _ = try await clock.next()
        #expect(await manager.health()?.vms.renewals.rejected == 1)
        authority.failure = GuestCertificateManager.Unreadable("not JSON")
        clock.wake()
        _ = try await clock.next()
        #expect(await manager.health()?.vms.renewals.rejected == 2)
        #expect(await manager.health()?.vms.renewals.unreachable == 0)
        authority.failure = GuestCertificateManager.Withdrawn(reason: .disabled)
        clock.wake()
        _ = try await clock.next()
        health = try #require(await manager.health())
        #expect(health.vms.refused == 1)
        #expect(health.vms.renewals.refused == 1)

        // Turned off: nothing is wrong, and the totals stay.
        await manager.reconcile([guest: .init(generation: 2, certificate: .off)])
        health = try #require(await manager.health())
        #expect(health.vms.refused + health.vms.issuing + health.vms.failing + health.vms.channelsMissing == 0)
        #expect(health.vms.issues.issued == 1)
        await manager.shutdown()
    }

    @Test("A guest whose bundle is behind its neighbor's is counted")
    func outdatedBundle() async throws {
        let authority = FakeAuthority()
        let manager = Self.manager(authority)
        let first = GuestWorkload(kind: .sandbox, id: UUID()), second = GuestWorkload(kind: .vm, id: UUID())
        await manager.reconcile([first: Self.assignment(first)])
        _ = try await manager.credential(for: first)
        #expect(await manager.health()?.sandboxes.outdatedBundles == 0)
        authority.rotateRoot()
        await manager.reconcile([first: Self.assignment(first), second: Self.assignment(second)])
        _ = try await manager.credential(for: second)
        #expect(await manager.health()?.sandboxes.outdatedBundles == 1)
        #expect(await manager.health()?.vms.outdatedBundles == 0)
        await manager.shutdown()
    }

    @Test("Only refusals withdraw: an overloaded or broken control plane doesn't")
    func otherStatuses() {
        for status in [400, 401, 429, 500, 502, 503] {
            #expect(GuestCertificateManager.Withdrawn(status: status) == nil)
        }
    }

    @Test("A guest that comes back after a migration gets a new key, not its old one")
    func migration() async throws {
        let authority = FakeAuthority()
        let manager = Self.manager(authority)
        let guest = GuestWorkload(kind: .vm, id: UUID())
        await manager.reconcile([guest: Self.assignment(guest)])
        let first = try await manager.credential(for: guest)

        var changes = manager.states(for: guest).makeAsyncIterator()
        #expect(await changes.next() == .issued(first))
        authority.failure = GuestCertificateManager.Withdrawn(reason: .notPlaced)
        await manager.reconcile([:])
        #expect(await changes.next() == .withheld(.notPlaced))
        #expect(authority.requests.count == 2)
        // Settled: later syncs ask no more.
        await manager.reconcile([:])

        authority.failure = nil
        await manager.reconcile([guest: Self.assignment(guest, placement: 3)])
        let second = try await manager.credential(for: guest)
        #expect(second.privateKey != first.privateKey)
        #expect(authority.requests.map(\.placementGeneration) == [1, 1, 3])
        await manager.shutdown()
    }

    @Test("A guest that a sync leaves out keeps its certificate until the control plane refuses it")
    func omittedFromSync() async throws {
        let authority = FakeAuthority()
        let clock = ManualSleep()
        let manager = Self.manager(authority, clock: clock)
        let guest = GuestWorkload(kind: .vm, id: UUID())
        await manager.reconcile([guest: Self.assignment(guest)])
        let first = try await manager.credential(for: guest)
        _ = try await clock.next()

        // Asked right away, and only once, however many syncs leave it out.
        authority.failure = Unreachable()
        await manager.reconcile([:])
        #expect(try await clock.next() == .seconds(1))
        await manager.reconcile([:])
        #expect(await manager.state(of: guest) == .issued(first))
        #expect(authority.requests.count == 2)

        // The control plane still wants it here, so renewal goes on.
        authority.failure = nil
        clock.wake()
        let second = try await manager.credential(for: guest) { $0 != first }
        _ = try await clock.next()

        // Named again, nothing starts over.
        await manager.reconcile([guest: Self.assignment(guest)])
        #expect(await manager.state(of: guest) == .issued(second))
        #expect(authority.requests.count == 3)
        await manager.shutdown()
    }

    @Test("What an older snapshot says about a guest is ignored")
    func staleSnapshots() async throws {
        let authority = FakeAuthority()
        let manager = Self.manager(authority)
        let guest = GuestWorkload(kind: .sandbox, id: UUID())
        await manager.reconcile([guest: Self.assignment(guest, placement: 3, generation: 5)])
        let credential = try await manager.credential(for: guest)

        for stale in [
            GuestCertificateManager.Desired(generation: 4, certificate: .off),
            .init(generation: 4, certificate: .guestRemoved),
            Self.assignment(guest, placement: 3, generation: 4),
            Self.assignment(guest, placement: 2, generation: 5),
        ] {
            await manager.reconcile([guest: stale])
            #expect(await manager.state(of: guest) == .issued(credential))
        }

        // Turning certificates off moves no generation.
        await manager.reconcile([guest: .init(generation: 5, certificate: .off)])
        #expect(await manager.state(of: guest) == .withheld(.disabled))
        // Deleted and then no longer named, before an older snapshot arrives that
        // still wants a certificate.
        await manager.reconcile([guest: .init(generation: 6, certificate: .guestRemoved)])
        await manager.reconcile([:])
        await manager.reconcile([guest: Self.assignment(guest, placement: 3, generation: 5)])
        #expect(authority.requests.count == 1)
        await manager.shutdown()
    }

    @Test("An answer that arrives after the guest was deleted is dropped")
    func deletedWhileAsking() async throws {
        let authority = FakeAuthority()
        authority.hold()
        let manager = Self.manager(authority)
        let guest = GuestWorkload(kind: .sandbox, id: UUID())
        await manager.reconcile([guest: Self.assignment(guest)])
        while authority.requests.isEmpty { await Task.yield() }

        await manager.reconcile([guest: .init(generation: 2, certificate: .guestRemoved)])
        authority.release()
        // Ends only once the task that asked has ended.
        await manager.shutdown()
        #expect(await manager.state(of: guest) == nil)

        let other = Self.manager(authority)
        await other.reconcile([guest: Self.assignment(guest)])
        _ = try await other.credential(for: guest)
        await other.reconcile([guest: .init(generation: 1, certificate: .off)])
        #expect(await other.state(of: guest) == .withheld(.disabled))
        await other.shutdown()
    }

    @Test("Shutting down ends every stream and asks for nothing more")
    func shutdown() async throws {
        let authority = FakeAuthority()
        let manager = Self.manager(authority)
        let guest = GuestWorkload(kind: .vm, id: UUID())
        await manager.reconcile([guest: Self.assignment(guest)])
        _ = try await manager.credential(for: guest)
        var changes = manager.states(for: guest).makeAsyncIterator()
        _ = await changes.next()

        await manager.shutdown()
        #expect(await changes.next() == nil)
        await manager.reconcile([guest: Self.assignment(guest, placement: 2)])
        #expect(await manager.state(of: guest) == nil)
        #expect(authority.requests.count == 1)
    }

    @Test(
        "An answer for another guest, organization, placement or key is not used",
        arguments: FakeAuthority.Lie.allCases)
    fileprivate func wrongAnswers(lie: FakeAuthority.Lie) async throws {
        let authority = FakeAuthority()
        authority.lie = lie
        let clock = ManualSleep()
        let manager = Self.manager(authority, clock: clock)
        let guest = GuestWorkload(kind: .vm, id: UUID())
        await manager.reconcile([guest: Self.assignment(guest)])
        #expect(try await clock.next() == .seconds(1))
        #expect(await manager.state(of: guest) == .issuing)
        await manager.shutdown()
    }
}

private struct Unreachable: Error {}

extension GuestCertificateManager {
    fileprivate func state(of guest: GuestWorkload) async -> GuestCredentialState? {
        for await state in states(for: guest) { return state }
        return nil
    }

    fileprivate func credential(
        for guest: GuestWorkload, where matches: (GuestCredential) -> Bool = { _ in true }
    ) async throws -> GuestCredential {
        for await state in states(for: guest) {
            if case .issued(let credential) = state, matches(credential) { return credential }
        }
        throw CancellationError()
    }
}

/// Time that passes when a test says so. One sleeper at a time.
final class ManualSleep: Sendable {
    private let slept = AsyncStream<Duration>.makeStream()
    private let sleeper = NIOLockedValueBox<AsyncStream<Void>.Continuation?>(nil)

    func sleep(_ duration: Duration) async throws {
        let (woken, waker) = AsyncStream<Void>.makeStream()
        sleeper.withLockedValue { $0 = waker }
        slept.continuation.yield(duration)
        for await _ in woken { return }
        throw CancellationError()
    }

    /// Wait for the next sleep to begin, and return how long it was meant to be.
    func next() async throws -> Duration {
        for await duration in slept.stream { return duration }
        throw CancellationError()
    }

    func wake() { sleeper.withLockedValue { $0 }?.yield() }
}

final class FakeAuthority: Sendable {
    enum Lie: CaseIterable {
        case name, organization, placement, key, root, expired
    }

    private struct Root {
        let key = Certificate.PrivateKey(P256.Signing.PrivateKey())
        let certificate: Certificate

        init() {
            let name = try! DistinguishedName { CommonName("root \(UUID())") }
            certificate = try! Certificate(
                version: .v3, serialNumber: .init(), publicKey: key.publicKey,
                notValidBefore: Date(timeIntervalSinceNow: -60), notValidAfter: Date(timeIntervalSinceNow: 86_400),
                issuer: name, subject: name, signatureAlgorithm: .ecdsaWithSHA256,
                extensions: Certificate.Extensions {
                    Critical(BasicConstraints.isCertificateAuthority(maxPathLength: 0))
                },
                issuerPrivateKey: key)
        }
    }

    private struct State {
        var root = Root()
        var sequence: Int64 = 1
        var lifetime: TimeInterval = 900
        var failure: (any Error)?
        var lie: Lie?
        var requests: [GuestCertificateRequest] = []
        var asking = 0
        var mostAtOnce = 0
        var held = false
    }

    private let state = NIOLockedValueBox(State())
    private let delay: Duration

    init(answersAfter delay: Duration = .zero) { self.delay = delay }

    var lifetime: TimeInterval {
        get { state.withLockedValue { $0.lifetime } }
        set { state.withLockedValue { $0.lifetime = newValue } }
    }
    var failure: (any Error)? {
        get { state.withLockedValue { $0.failure } }
        set { state.withLockedValue { $0.failure = newValue } }
    }
    var lie: Lie? {
        get { state.withLockedValue { $0.lie } }
        set { state.withLockedValue { $0.lie = newValue } }
    }
    var requests: [GuestCertificateRequest] { state.withLockedValue { $0.requests } }
    var mostAtOnce: Int { state.withLockedValue { $0.mostAtOnce } }

    func rotateRoot() {
        state.withLockedValue {
            $0.root = Root()
            $0.sequence += 1
        }
    }
    func hold() { state.withLockedValue { $0.held = true } }
    func release() { state.withLockedValue { $0.held = false } }

    func issue(_ guest: GuestWorkload, _ request: GuestCertificateRequest) async throws -> GuestCertificateResponse {
        state.withLockedValue {
            $0.requests.append(request)
            $0.asking += 1
            $0.mostAtOnce = max($0.mostAtOnce, $0.asking)
        }
        defer { state.withLockedValue { $0.asking -= 1 } }
        if delay > .zero { try await Task.sleep(for: delay) }
        // Not cancellable, like an answer that is already on its way.
        while state.withLockedValue({ $0.held }) { await Task.yield() }

        let now = state.withLockedValue { $0 }
        if let failure = now.failure { throw failure }

        let csr = try CertificateSigningRequest(derEncoded: Array(request.certificateSigningRequest))
        #expect(csr.publicKey.isValidSignature(csr.signature, for: csr))
        let domain = now.lie == .organization ? "org-other.strato.local" : "org-0123456789abcdef.strato.local"
        let path = now.lie == .name ? "/vm/\(UUID().uuidString.lowercased())" : guest.spiffePath
        let name = SPIFFEIdentity(trustDomain: domain, path: path).uri
        let expiry = Date(timeIntervalSinceNow: now.lie == .expired ? -5 : now.lifetime)
        let leaf = try Certificate(
            version: .v3, serialNumber: .init(),
            publicKey: now.lie == .key
                ? Certificate.PrivateKey(P256.Signing.PrivateKey()).publicKey : csr.publicKey,
            notValidBefore: Date(timeIntervalSinceNow: -60), notValidAfter: expiry,
            issuer: now.root.certificate.subject, subject: DistinguishedName(),
            signatureAlgorithm: .ecdsaWithSHA256,
            // Critical and without a subject, as OpenBao makes them.
            extensions: try Certificate.Extensions {
                Critical(SubjectAlternativeNames([.uniformResourceIdentifier(name)]))
            },
            issuerPrivateKey: now.root.key)
        let bundle = now.lie == .root ? Root().certificate : now.root.certificate
        return GuestCertificateResponse(
            spiffeId: name,
            placementGeneration: request.placementGeneration + (now.lie == .placement ? 1 : 0),
            certificateChain: [Data(try leaf.serializeAsPEM().derBytes)],
            trustBundle: [Data(try bundle.serializeAsPEM().derBytes)],
            bundleSequence: now.sequence, expiresAt: expiry)
    }
}
