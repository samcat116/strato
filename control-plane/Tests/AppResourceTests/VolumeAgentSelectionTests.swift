import AppTestSupport
import Testing
import Foundation
import StratoShared
@testable import App

@Suite("VolumeService agent selection Tests", .postgresFixture)
struct VolumeAgentSelectionTests {

    private func hypervisor(
        _ type: HypervisorType, available: Bool = true,
        supportsVolumeIOLimits: Bool? = nil
    ) -> HypervisorSupport {
        HypervisorSupport(
            type: type,
            available: available,
            accelerated: true,
            supportsVolumeIOLimits: supportsVolumeIOLimits
        )
    }

    private func makeAgent(
        id: String,
        hypervisors: [HypervisorSupport],
        status: AgentStatus = .online,
        availableDisk: Int64 = 50
    ) -> Agent {
        let checkedAt = Date()
        let dependencyObservations =
            hypervisors.contains(where: { $0.type == .qemu })
            ? [
                NodeDependencyObservation(
                    id: .libvirt, role: .compute, desiredState: .required,
                    ownership: .observeOnly, supervisorState: .active,
                    compatibility: .compatible, functionalState: .healthy,
                    checkedAt: checkedAt, affectedCapabilities: [.qemuPlacement])
            ] : []
        let agent = Agent(
            id: UUID(),
            name: id,
            hostname: "host-\(id)",
            version: "1.0",
            siteID: UUID(),
            status: status,
            resources: AgentResources(
                totalCPU: 8,
                availableCPU: 4,
                totalMemory: 16,
                availableMemory: 8,
                totalDisk: 100,
                availableDisk: availableDisk,
                physicalFreeDisk: 75
            ),
            hypervisors: hypervisors,
            dependencyObservations: dependencyObservations,
            dependencyObservationsReceivedAt: dependencyObservations.isEmpty ? nil : checkedAt,
            lastHeartbeat: checkedAt
        )
        return agent
    }

    @Test("Only an online agent with a working QEMU is eligible, whatever else it runs")
    func eligibility() {
        let firecracker = makeAgent(id: "firecracker", hypervisors: [hypervisor(.firecracker)])
        let otherFirecracker = makeAgent(id: "other-firecracker", hypervisors: [hypervisor(.firecracker)])
        let qemu = makeAgent(id: "qemu", hypervisors: [hypervisor(.qemu)])
        let offline = makeAgent(id: "offline", hypervisors: [hypervisor(.qemu)], status: .offline)
        let broken = makeAgent(id: "broken", hypervisors: [hypervisor(.qemu, available: false)])
        let dual = makeAgent(id: "dual", hypervisors: [hypervisor(.firecracker), hypervisor(.qemu)])

        let cases: [(agents: [Agent], selected: String?)] = [
            ([firecracker, qemu], "qemu"),
            ([firecracker, otherFirecracker], nil),
            ([offline, firecracker], nil),
            ([broken, qemu], "qemu"),
            ([dual], "dual"),
        ]
        for (agents, selected) in cases {
            #expect(
                VolumeService.selectVolumeAgent(from: agents, at: .testing(Date()))?.name == selected,
                "\(agents.map(\.name))")
        }
    }

    @Test("restricts selection to pool member agents when a member list is set and isn't empty")
    func testPoolMemberRestriction() throws {
        let member = makeAgent(id: "member", hypervisors: [hypervisor(.qemu)])
        let outsider = makeAgent(id: "outsider", hypervisors: [hypervisor(.qemu)])
        let memberId = try #require(member.id?.uuidString)

        let selected = VolumeService.selectVolumeAgent(
            from: [outsider, member], memberAgentIds: [memberId], at: .testing(Date()))
        #expect(selected?.name == "member")

        // No eligible agent is in the member list.
        let outsiderOnly = VolumeService.selectVolumeAgent(
            from: [outsider], memberAgentIds: [memberId], at: .testing(Date()))
        #expect(outsiderOnly == nil)

        let unrestricted = VolumeService.selectVolumeAgent(
            from: [outsider], memberAgentIds: [], at: .testing(Date()))
        #expect(unrestricted?.name == "outsider")
    }

    @Test("selection filters on committed disk rather than physical free bytes")
    func committedDiskFiltersSelection() throws {
        let committedFull = makeAgent(
            id: "committed-full", hypervisors: [hypervisor(.qemu)], availableDisk: 5)
        let fits = makeAgent(
            id: "fits", hypervisors: [hypervisor(.qemu)], availableDisk: 25)

        let selected = try #require(
            VolumeService.selectVolumeAgent(
                from: [committedFull, fits], sizeBytes: 20, at: .testing(Date())))
        #expect(selected.name == "fits")
        #expect(committedFull.physicalFreeDisk == 75)
    }

    @Test("coordination reservations prevent sparse volumes from stacking past host capacity")
    func volumeReservationsClosePlacementRace() async throws {
        try await withProjectApp(prefix: "volumereserve") { app, _, _ in
            let agent = makeAgent(
                id: "one-host", hypervisors: [hypervisor(.qemu)], availableDisk: 50)
            let coordination = CoordinationService(
                store: InMemoryCoordinationStore(),
                logger: .init(label: "volume-placement-test"))

            _ = try await VolumeService.selectAndReserveVolumeAgent(
                sizeBytes: 30,
                volumeId: UUID(),
                agents: [agent],
                memberAgentIds: [],
                at: .testing(Date()),
                coordination: coordination, on: app.db)

            await #expect(throws: VolumeService.InsufficientHostDisk.self) {
                _ = try await VolumeService.selectAndReserveVolumeAgent(
                    sizeBytes: 30,
                    volumeId: UUID(),
                    agents: [agent],
                    memberAgentIds: [],
                    at: .testing(Date()),
                    coordination: coordination, on: app.db)
            }
        }
    }

    @Test("I/O-limited volumes fail closed to an explicitly capable QEMU agent")
    func testIOLimitsRequireExplicitCapability() throws {
        let agents = [
            makeAgent(id: "legacy-qemu", hypervisors: [hypervisor(.qemu)]),
            makeAgent(
                id: "capable-qemu",
                hypervisors: [hypervisor(.qemu, supportsVolumeIOLimits: true)]),
            makeAgent(
                id: "firecracker-with-bit",
                hypervisors: [hypervisor(.firecracker, supportsVolumeIOLimits: true)]),
        ]

        let selected = try #require(
            VolumeService.selectVolumeAgent(
                from: agents, requiresIOLimits: true, at: .testing(Date())))
        #expect(selected.name == "capable-qemu")
    }

}
