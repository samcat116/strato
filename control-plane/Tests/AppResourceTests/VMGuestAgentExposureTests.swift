import AppTestSupport
import Fluent
import Foundation
import SQLKit
import StratoShared
import Testing
import Vapor
@testable import App

@Suite("VM guest-agent opt-in exposure", .postgresFixture)
struct VMGuestAgentExposureTests {
    private func vm() -> VM {
        VM(
            id: UUID(), name: "agent", description: "", image: "linux", projectID: UUID(),
            environment: "", cpu: 1, memory: 1_073_741_824, disk: 1_073_741_824)
    }

    @Test("Metadata offers the guest agent only to a VM that opted in")
    func metadataOnlyInstallsForExplicitOptIn() {
        let vm = vm()
        func metadata() -> InstanceMetadata {
            InstanceMetadata.build(
                vm: vm, vmId: vm.id!, resolvedInterfaces: [], region: nil,
                availabilityZone: nil, instanceSPIFFEID: nil)
        }
        #expect(!metadata().hasGuestAgentRelease)
        vm.guestAgentEnabled = true
        vm.userData = "#!/bin/sh\necho tenant"
        #expect(metadata().guestAgentRelease == GuestAgentBootstrap.defaultRelease)
        #expect(metadata().userData == vm.userData)
    }

    @Test("Enabling the agent does not make it reachable, and a stopped or disabled VM hides the last probe")
    func enabledDoesNotImplyReachableAndStoppedDoesNotExposeOldProbe() {
        let vm = vm()
        vm.guestAgentEnabled = true
        vm.status = .running
        vm.qgaAvailable = true
        #expect(VMDetailResponse(from: vm).guestAgentEnabled)
        #expect(VMDetailResponse(from: vm).guestAgentObservation == nil)
        vm.guestAgentObservation = GuestAgentObservation(reachable: true, checkedAt: Date())
        #expect(VMDetailResponse(from: vm).guestAgentObservation?.reachable == true)
        vm.status = .shutdown
        #expect(VMDetailResponse(from: vm).guestAgentObservation == nil)
        vm.status = .running
        vm.guestAgentEnabled = false
        #expect(VMDetailResponse(from: vm).guestAgentObservation == nil)
    }

    @Test("The identity daemon's setting, installer and observation do not depend on the guest agent's")
    func identityDaemonExposure() {
        let vm = vm()
        func metadata() -> InstanceMetadata {
            InstanceMetadata.build(
                vm: vm, vmId: vm.id!, resolvedInterfaces: [], region: nil,
                availabilityZone: nil, instanceSPIFFEID: nil)
        }
        #expect(!metadata().hasGuestIdentityRelease)
        vm.guestIdentityEnabled = true
        #expect(metadata().guestIdentityRelease == GuestIdentityBootstrap.defaultRelease)
        #expect(!metadata().hasGuestAgentRelease)

        vm.status = .running
        vm.guestIdentityObservation = GuestIdentityObservation(daemon: .absent, checkedAt: Date())
        #expect(VMDetailResponse(from: vm).guestIdentityEnabled)
        #expect(VMDetailResponse(from: vm).guestIdentityObservation?.daemon == .absent)
        vm.status = .shutdown
        #expect(VMDetailResponse(from: vm).guestIdentityObservation == nil)
    }

    @Test("The observation column is added to existing VMs as NULL, and a revert keeps their rows")
    func observationMigrationPreservesExistingVMsAndReverts() async throws {
        let app = try await Application.makeForBareDatabaseTesting()
        do {
            let sql = try #require(app.db as? any SQLDatabase)
            func rows(where condition: String = "true") async throws -> Int? {
                try await sql.raw("SELECT count(*)::bigint AS count FROM vms WHERE \(unsafeRaw: condition)")
                    .first(decodingColumn: "count", as: Int.self)
            }
            try await app.db.schema("vms").field("id", .uuid, .identifier(auto: false)).create()
            try await sql.raw("INSERT INTO vms (id) VALUES (gen_random_uuid())").run()

            try await AddGuestAgentObservationToVM().prepare(on: app.db)
            #expect(try await rows(where: "guest_agent_observation IS NULL") == 1)

            try await AddGuestAgentObservationToVM().revert(on: app.db)
            #expect(try await rows() == 1)
            await #expect(throws: (any Error).self) {
                try await rows(where: "guest_agent_observation IS NULL")
            }
        } catch {
            try await app.shutdownForTesting()
            throw error
        }
        try await app.shutdownForTesting()
    }
}
