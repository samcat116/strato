import Foundation
import SPIFFEKit
import StratoAgentSPIFFE
import StratoShared
import Testing

@testable import StratoAgentRuntime

@Suite("Guest certificates in desired state")
struct GuestCertificateAssignmentTests {
    @Test("Every guest in a sync is listed with its generation, and only those with an assignment get a certificate")
    func readsAssignments() {
        let on = UUID(), off = UUID(), deleted = UUID(), gone = UUID(), garbled = UUID()
        func sandbox(
            _ id: UUID, _ status: DesiredSandboxStatus = .running, name: String? = nil
        ) -> DesiredSandboxState {
            DesiredSandboxState(
                sandboxId: id, spec: SandboxSpec(image: "test", cpus: 1, memoryBytes: 1 << 27),
                desiredStatus: status, generation: 1,
                guestCertificate: name.map { GuestCertificateAssignment(spiffeId: $0, placementGeneration: 4) })
        }
        let name = "spiffe://org-1.strato.local/sandbox/\(on.uuidString.lowercased())"
        let guests = Agent.guestCertificates(
            in: DesiredStateMessage(
                vms: [],
                sandboxes: [
                    sandbox(on, name: name), sandbox(off), sandbox(deleted, .absent, name: name),
                    sandbox(garbled, name: "not a name"),
                ],
                tombstones: [DesiredWorkloadTombstone(kind: .sandbox, workloadId: gone, generation: 9)]))

        func key(_ id: UUID) -> GuestWorkload { GuestWorkload(kind: GuestWorkload.Kind.sandbox, id: id) }
        #expect(
            guests == [
                key(on): .init(
                    generation: 1,
                    certificate: .assigned(.init(identity: SPIFFEIdentity(uri: name)!, placementGeneration: 4))),
                key(off): .init(generation: 1, certificate: .off),
                key(deleted): .init(generation: 1, certificate: .guestRemoved),
                key(gone): .init(generation: 9, certificate: .guestRemoved),
                key(garbled): .init(generation: 1, certificate: .off),
            ])
    }
}
