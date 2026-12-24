import Foundation
import StratoAgentSPIFFE
import StratoShared
import Testing

@testable import StratoAgentRuntime

@Suite("Identity daemon observation")
struct GuestIdentityObservationTests {
    @Test("A report tells a missing daemon from an incompatible one, and gives a connected one's version")
    func presenceMapping() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        #expect(
            GuestIdentityObservation(.connected(forwarderVersion: "0.4.1"), checkedAt: now)
                == GuestIdentityObservation(daemon: .connected, daemonVersion: "0.4.1", checkedAt: now))
        #expect(GuestIdentityObservation(.absent, checkedAt: now).daemon == .absent)
        let incompatible = GuestIdentityObservation(.incompatible(protocolVersion: 2), checkedAt: now)
        #expect(incompatible.daemon == .incompatible)
        #expect(!incompatible.hasDaemonVersion)
        #expect(incompatible.checkedAt.date == now)
    }
}
