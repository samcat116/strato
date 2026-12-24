import Foundation
import GRPCCore
import Logging
import NIOConcurrencyHelpers
import StratoAgentCore
import Testing

@testable import StratoAgentSPIFFE

/// The guest-facing Workload API (STR-169) over the identity channel's Unix
/// transport, against a fake credential source.
@Suite("Guest Workload API", .timeLimit(.minutes(1)))
struct GuestWorkloadAPITests {
    private let pki: SPIFFETestPKI
    private let guest = GuestWorkload(kind: .sandbox, id: UUID())

    init() throws { pki = try SPIFFETestPKI() }

    // MARK: - Serving

    @Test("A guest receives its own identity, key and bundle in one message")
    func servesCompleteCredential() async throws {
        let credential = try pki.makeGuestCredential(for: guest, federatedWith: ["partner.example"])
        try await GuestIdentityHarness.run(guest: guest, state: .issued(credential)) { harness async throws in
            try await harness.withClient { client async throws in
                let response = try await client.fetchX509SVID { messages in
                    for try await message in messages { return message }
                    throw RPCError(code: .unknown, message: "no message")
                }
                let svid = try #require(response.svids.first)
                #expect(response.svids.count == 1)
                #expect(svid.spiffeID == "spiffe://strato.local/sandbox/\(guest.id.uuidString.lowercased())")
                #expect(svid.x509Svid == Data(credential.certificateChain.joined()))
                #expect(svid.x509SvidKey == Data(credential.privateKey))
                #expect(svid.bundle == pki.caDER)
                #expect(response.federatedBundles == ["spiffe://partner.example": pki.caDER])
            }
        }
    }

    @Test("Bundles are keyed by trust domain and include federated ones")
    func servesBundles() async throws {
        let credential = try pki.makeGuestCredential(for: guest, federatedWith: ["partner.example"])
        try await GuestIdentityHarness.run(guest: guest, state: .issued(credential)) { harness async throws in
            let response = try await harness.withClient { try await $0.firstBundles() }
            #expect(
                response?.bundles
                    == ["spiffe://strato.local": pki.caDER, "spiffe://partner.example": pki.caDER])
        }
    }

    @Test("An open stream receives a renewal, and nothing for a repeated state")
    func pushesRenewal() async throws {
        let first = try pki.makeGuestCredential(for: guest)
        let second = try pki.makeGuestCredential(for: guest)
        try await GuestIdentityHarness.run(guest: guest, state: .issued(first)) { harness async throws in
            let keys = try await harness.withClient { client async throws in
                try await client.fetchX509SVID { messages in
                    var keys: [Data] = []
                    for try await message in messages {
                        keys.append(message.svids[0].x509SvidKey)
                        if keys.count == 2 { break }
                        harness.source.publish(.issued(first), for: guest)
                        // Same credential after a renewed bundle sequence only.
                        try await Task.sleep(for: .milliseconds(50))
                        harness.source.publish(.issued(second), for: guest)
                    }
                    return keys
                }
            }
            #expect(keys == [Data(first.privateKey), Data(second.privateKey)])
        }
    }

    @Test("Two guests on one host each see only themselves")
    func guestsAreSeparate() async throws {
        let other = GuestWorkload(kind: .vm, id: UUID())
        let mine = try pki.makeGuestCredential(for: guest)
        let theirs = try pki.makeGuestCredential(for: other)
        try await GuestIdentityHarness.run(guest: guest, state: .issued(mine)) { first in
            try await GuestIdentityHarness.run(guest: other, state: .issued(theirs)) { second async throws in
                async let a = first.withClient { try await $0.firstSVID()?.spiffeID }
                async let b = second.withClient { try await $0.firstSVID()?.spiffeID }
                #expect(try await a == mine.identity.uri)
                #expect(try await b == theirs.identity.uri)
            }
        }
    }

    // MARK: - Not serving

    @Test("A request without the security header is rejected")
    func requiresSecurityHeader() async throws {
        let credential = try pki.makeGuestCredential(for: guest)
        try await GuestIdentityHarness.run(guest: guest, state: .issued(credential)) { harness async throws in
            try await harness.withClient { client async throws in
                #expect(try await client.refusal(metadata: [:]) == .invalidArgument)
                #expect(try await client.refusal(metadata: ["workload.spiffe.io": "false"]) == .invalidArgument)
                #expect(try await client.refusal() == nil)
            }
        }
    }

    @Test("While the first credential is on its way, callers are told to retry")
    func issuingIsUnavailable() async throws {
        let credential = try pki.makeGuestCredential(for: guest)
        try await GuestIdentityHarness.run(guest: guest, state: .issuing) { harness async throws in
            try await harness.withClient { client async throws in
                #expect(try await client.refusal() == .unavailable)
                harness.source.publish(.issued(credential), for: guest)
                try await harness.waitForState { $0 == .issued(credential) }
                #expect(try await client.firstSVID()?.spiffeID == credential.identity.uri)
            }
        }
    }

    @Test("Another guest's credential is never served")
    func refusesForeignCredential() async throws {
        let foreign = try pki.makeGuestCredential(for: GuestWorkload(kind: .sandbox, id: UUID()))
        // Same UUID, other kind: the path is what differs.
        let otherKind = try pki.makeGuestCredential(for: GuestWorkload(kind: .vm, id: guest.id))
        let mine = try pki.makeGuestCredential(for: guest)
        try await GuestIdentityHarness.run(guest: guest, state: .issued(mine)) { harness async throws in
            for wrong in [foreign, otherKind] {
                harness.source.publish(.issued(wrong), for: guest)
                try await harness.waitForState { $0 == .issuing }
                let answer = try await harness.withClient { try await $0.refusal() }
                #expect(answer == .unavailable)
                harness.source.publish(.issued(mine), for: guest)
                try await harness.waitForState { $0 == .issued(mine) }
            }
        }
    }

    @Test("A credential that is not renewed stops being served when it expires")
    func stopsServingAtExpiry() async throws {
        let credential = try pki.makeGuestCredential(for: guest, validFor: 3)
        try await GuestIdentityHarness.run(guest: guest, state: .issued(credential)) { harness async throws in
            try await harness.withClient { client async throws in
                let ended: RPCError.Code? = try await {
                    do {
                        try await client.fetchX509SVID { messages in for try await _ in messages {} }
                        return nil
                    } catch let error as RPCError {
                        return error.code
                    }
                }()
                #expect(ended == .unavailable)
                #expect(Date() >= credential.notAfter)
                #expect(try await client.refusal() == .unavailable)
            }
        }
    }

    // MARK: - Withdrawal

    @Test(
        "Turning identity off closes open connections and refuses new ones",
        arguments: [
            (GuestIdentityWithheldReason.disabled, GuestIdentityChannelProtocol.Refusal.disabled),
            (.notPlaced, .notPlaced),
        ])
    func withdrawalCloses(
        reason: GuestIdentityWithheldReason, refusal: GuestIdentityChannelProtocol.Refusal
    ) async throws {
        let credential = try pki.makeGuestCredential(for: guest)
        try await GuestIdentityHarness.run(guest: guest, state: .issued(credential)) { harness async throws in
            let open = try await harness.connect()
            #expect(try await open.hello(.init(role: .stream, forwarderVersion: nil)) == .ready)
            if reason == .notPlaced {
                harness.source.finish(guest)
            } else {
                harness.source.publish(.withheld(reason), for: guest)
            }
            try await open.waitUntilClosed()

            let late = try await harness.connect()
            #expect(try await late.hello(.init(role: .stream, forwarderVersion: nil)) == .refused(refusal))
            try await late.waitUntilClosed()
        }
    }

    @Test("Identity can be turned back on for a running guest")
    func reenables() async throws {
        let credential = try pki.makeGuestCredential(for: guest)
        try await GuestIdentityHarness.run(guest: guest, state: .withheld(.disabled)) { harness async throws in
            harness.source.publish(.issued(credential), for: guest)
            try await harness.waitForState { $0 == .issued(credential) }
            let answer = try await harness.withClient { try await $0.firstSVID() }
            #expect(answer != nil)
        }
    }

    @Test("Shutdown returns with every connection closed")
    func shutdownDrains() async throws {
        let credential = try pki.makeGuestCredential(for: guest)
        try await GuestIdentityHarness.run(guest: guest, state: .issued(credential)) { harness async throws in
            let admitted = try await harness.connect()
            #expect(try await admitted.hello(.init(role: .stream, forwarderVersion: nil)) == .ready)
            let silent = try await harness.connect()
            await harness.listener.close()
            await harness.api.shutdown()
            try await admitted.waitUntilClosed()
            try await silent.waitUntilClosed()
            await #expect(throws: (any Error).self) { _ = try await harness.connect() }
        }
    }

    @Test("Shutdown returns at any point of the server's life")
    func shutdownIsSafeEarly() async throws {
        func makeAPI() -> GuestWorkloadAPI {
            GuestWorkloadAPI(
                guest: guest, source: DisabledGuestCredentialSource(), meter: GuestIdentityMeter(),
                logger: Logger(label: "test"))
        }
        await makeAPI().shutdown()
        for _ in 0..<20 {
            let api = makeAPI()
            await api.start()
            await api.shutdown()
            await api.shutdown()
        }
    }

    // MARK: - Recording deliveries (STR-382)

    @Test("A sandbox credential is on the ledger before the guest has it")
    func recordsBeforeDelivery() async throws {
        let directory = "/tmp/strato-ledger-\(UUID().uuidString.prefix(8))"
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: directory) }
        let ledger = SandboxCredentialLedger(directory: directory)
        let id = guest.id.uuidString
        try ledger.open(sandboxId: id)

        let credential = try pki.makeGuestCredential(for: guest)
        try await GuestIdentityHarness.run(
            guest: guest, state: .issued(credential),
            beforeDelivery: { try ledger.recordDelivery(sandboxId: id, notAfter: $0.notAfter) }
        ) { harness async throws in
            // Bundles are public, so they do not count.
            _ = try await harness.withClient { try await $0.firstBundles() }
            #expect(try ledger.load(sandboxId: id) == SandboxCredentialLedger.noneHeld)

            try await harness.withClient { client async throws in
                try await client.fetchX509SVID { messages in
                    for try await _ in messages {
                        let recorded = try #require(try ledger.load(sandboxId: id))
                        #expect(recorded >= credential.notAfter)
                        return
                    }
                }
            }
        }
    }

    @Test("A credential that cannot be recorded is not delivered")
    func withholdsUnrecordedCredential() async throws {
        struct DiskFull: Error {}
        let credential = try pki.makeGuestCredential(for: guest)
        try await GuestIdentityHarness.run(
            guest: guest, state: .issued(credential), beforeDelivery: { _ in throw DiskFull() }
        ) { harness async throws in
            let answer = try await harness.withClient { try await $0.refusal() }
            #expect(answer == .unavailable)
            // Clients retry, so a failed stream must leave nothing behind.
            #expect(await harness.api.subscriberCount == 0)
            #expect(harness.health?.undelivered == 1)
        }
    }

    @Test("Open calls are counted while they last")
    func countsStreams() async throws {
        let credential = try pki.makeGuestCredential(for: guest)
        try await GuestIdentityHarness.run(guest: guest, state: .issued(credential)) { harness async throws in
            try await harness.withClient { client async throws in
                try await client.fetchX509SVID { messages in
                    for try await _ in messages {
                        #expect(harness.health?.openStreams == 1)
                        return
                    }
                }
            }
            while harness.health?.openStreams != 0 { try await Task.sleep(for: .milliseconds(10)) }
        }
    }
}
