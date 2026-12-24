import Foundation
import StratoAPIClient
import Testing
@testable import StratoCLICore

@Suite("CLI resource class references")
struct ResourceClassReferenceTests {
    @Test func omittedReferencePreservesDefaultAndPartialReferenceFails() throws {
        #expect(try parseResourceClassReference(site: nil, classID: nil) == nil)
        #expect(throws: CLIError.self) { try parseResourceClassReference(site: UUID().uuidString, classID: nil) }
        #expect(throws: CLIError.self) { try parseResourceClassReference(site: "invalid", classID: UUID().uuidString) }
        let site = UUID().uuidString
        let classID = "00000000-0000-0000-0000-000000000001"
        let parsed = try #require(try parseResourceClassReference(site: site, classID: classID))
        #expect(parsed.siteID == site)
        #expect(parsed.classID == classID)
    }

    @Test func availabilityNamesTheWorkloadsASiteCanRunAsBurstable() {
        #expect(burstableAvailability([]) == "nothing (no capable host online)")
        #expect(burstableAvailability(["qemuVM"]) == "QEMU VMs")
        #expect(burstableAvailability(["jailedFirecrackerSandbox", "qemuVM"]) == "QEMU VMs, sandboxes")
    }

    @Test func summaryShowsTheAdmittedReservation() {
        #expect(resourceClassSummary(kind: nil, reservation: nil, effectiveMemoryBytes: nil) == "guaranteed")
        let reservation = Components.Schemas.WorkloadAdmittedReservation(
            grantedCPUs: 1, guestCommitmentBytes: 2_147_483_648, cpuMicroUnits: 250_000,
            discountedGuestBytes: 2_147_483_648, backendOverheadBytes: 268_435_456)
        #expect(
            resourceClassSummary(kind: "burstable", reservation: reservation, effectiveMemoryBytes: 2_415_919_104)
                == "burstable (0.25 CPU, 2304 MiB)")
    }
}
