import Foundation
import Logging
import SPIFFEKit
import Testing

@testable import StratoAgentSPIFFE

/// From the certificate manager to a client in the guest.
@Suite("Guest identity delivery", .timeLimit(.minutes(1)))
struct GuestIdentityDeliveryTests {
    @Test("A sandbox's client gets what was issued to it, each renewal, and nothing once it is withdrawn")
    func deliversIssuedCertificates() async throws {
        let authority = FakeAuthority()
        let clock = ManualSleep()
        var timing = GuestCertificateManager.Timing()
        timing.jitter = 1...1
        timing.sleep = { try await clock.sleep($0) }
        let manager = GuestCertificateManager(
            timing: timing, meter: GuestIdentityMeter(), logger: Logger(label: "test")
        ) {
            try await authority.issue($0, $1)
        }
        let guest = GuestWorkload(kind: GuestWorkload.Kind.sandbox, id: UUID())
        let identity = SPIFFEIdentity(
            trustDomain: "org-0123456789abcdef.strato.local", path: guest.spiffePath)

        let path = "/tmp/strato-gd-\(UUID().uuidString.prefix(8)).sock"
        let channel = SandboxIdentityChannel(
            guest: guest, source: manager, socketPath: path, owner: nil, meter: GuestIdentityMeter(),
            logger: Logger(label: "test"), recordDelivery: { _ in }, setGuestSocket: { _ in })
        await channel.open()
        await manager.reconcile([
            guest: .init(
                generation: 1,
                certificate: .assigned(.init(identity: identity, placementGeneration: 1)))
        ])
        while !FileManager.default.fileExists(atPath: path) { try await Task.sleep(for: .milliseconds(10)) }

        // The certificate may still be on its way, which clients retry.
        var first: Workload_X509SVID?
        while first == nil {
            first = try? await GuestWorkloadAPIClient.firstSVID(path: path)
        }
        #expect(first?.spiffeID == identity.uri)

        _ = try await GuestWorkloadAPIClient.run(path: path) { client in
            await #expect(throws: (any Error).self) {
                try await client.fetchX509SVID { messages in
                    var keys: [Data] = []
                    for try await message in messages {
                        let svid = try #require(message.svids.first)
                        #expect(svid.spiffeID == identity.uri)
                        keys.append(svid.x509SvidKey)
                        if keys.count == 1 {
                            _ = try await clock.next()
                            clock.wake()
                        } else {
                            #expect(Set(keys).count == 2)
                            await manager.reconcile([guest: .init(generation: 2, certificate: .guestRemoved)])
                        }
                    }
                }
            }
        }
        while let connection = try? await GuestSideConnection.open(path: path) {
            await connection.close()
            try await Task.sleep(for: .milliseconds(10))
        }
        try? FileManager.default.removeItem(atPath: path)
        await channel.close(guestIsLive: true)
        await manager.shutdown()
    }
}
