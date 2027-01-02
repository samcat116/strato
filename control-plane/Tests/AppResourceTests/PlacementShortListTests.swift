import AppTestSupport
import Fluent
import Foundation
import SQLKit
import StratoShared
import Testing
import Vapor

@testable import App

/// A placement reads the hosts its strategy prefers first, and only as many as
/// it needs (#2270). The choice has to be the one that reading all would give.
@Suite("Placement from a short list", .serialized, .postgresFixture)
struct PlacementShortListTests {

    /// Organization with a project and hosts of 100 CPUs, 100 GiB of memory and
    /// 100 GiB of disk.
    private struct Fleet {
        let app: Application
        let builder: TestDataBuilder
        let fixture: ProjectFixture
        let store: CoordinationFixtureStore
        /// The first host, which the others are copies of.
        let template: UUID

        /// Adds hosts with this many free CPUs, which alone decides their load.
        func add(_ freeCPUs: [Int], change: @Sendable (Agent) -> Void = { _ in }) async throws -> [Agent] {
            var hosts: [Agent] = []
            for cpus in freeCPUs {
                let host = try await builder.copyAgent(template, named: "host-\(UUID())")
                host.availableCPU = cpus
                host.status = .online
                change(host)
                try await host.save(on: app.db)
                await app.agentService.refreshAgentPresenceIfNeeded(agentKey: host.identity.key, force: true)
                hosts.append(host)
            }
            return hosts
        }

        func vm(cpu: Int = 1) async throws -> VM {
            let vm = try await builder.createVM(name: "vm-\(UUID())", project: fixture.project)
            vm.cpu = cpu
            try await vm.save(on: app.db)
            _ = try await attachBootVolume(to: vm, on: nil, using: app.db)
            return vm
        }

        /// Places a new VM and returns its host.
        func place(cpu: Int = 1, strategy: SchedulingStrategy? = nil) async throws -> String? {
            let vm = try await vm(cpu: cpu)
            try await app.workloadPlacement.createVM(vm: vm, db: app.db, strategy: strategy)
            return try await VM.find(vm.id, on: app.db)?.hypervisorId
        }

        /// How many hosts each step since the last call considered.
        func steps() async -> [Int] {
            await store.takeReservationReads().map(\.count)
        }
    }

    private func withFleet(_ test: (Fleet) async throws -> Void) async throws {
        try await withProjectApp(prefix: "shortlist") { app, builder, fixture in
            let store = CoordinationFixtureStore()
            app.coordination = CoordinationService(store: store, logger: app.logger)
            let size: Int64 = 100 << 30
            let id = try await builder.registerAgent(
                on: app, named: "template",
                resources: AgentResources(
                    totalCPU: 100, availableCPU: 0, totalMemory: size, availableMemory: size, totalDisk: size,
                    availableDisk: size),
                networkCapability: .userMode)
            let template = try #require(await Agent.find(UUID(uuidString: id), on: app.db))
            template.status = .offline
            try await template.save(on: app.db)
            try await test(
                Fleet(
                    app: app, builder: builder, fixture: fixture, store: store, template: try template.requireID()))
        }
    }

    @Test("The least loaded of many hosts gets the VM, and only the first ones are read")
    func readsAFew() async throws {
        try await withFleet { fleet in
            let hosts = try await fleet.add((1...70).map { $0 })
            #expect(try await fleet.place() == hosts.last?.id?.uuidString)
            #expect(await fleet.steps() == [32])
        }
    }

    @Test("Reservations on the first hosts send the VM further down the list")
    func readsOn() async throws {
        try await withFleet { fleet in
            // The first 32 are less loaded than the rest, until their reservations count.
            let hosts = try await fleet.add(Array(repeating: 90, count: 32) + Array(repeating: 80, count: 40))
            let capacity = ReservationAmounts(cpu: 100, memory: 100 << 30, disk: 100 << 30)
            for host in hosts.prefix(32) {
                #expect(
                    await fleet.app.coordination.reserveCapacity(
                        agentId: try host.requireID().uuidString, vmId: UUID().uuidString,
                        amounts: ReservationAmounts(cpu: 20, memory: 0, disk: 0), capacity: capacity))
            }
            let placed = try await fleet.place()
            #expect(hosts.suffix(40).contains { $0.id?.uuidString == placed })
            #expect(await fleet.steps() == [32, 72])
        }
    }

    @Test("A host further down gets the VM when the first ones can't run it")
    func passesUnsuitableHosts() async throws {
        try await withFleet { fleet in
            // The database doesn't look at this observation; the scheduler refuses the hosts for it.
            _ = try await fleet.add(Array(repeating: 90, count: 35)) { $0.dependencyObservationsReceivedAt = nil }
            let usable = try await fleet.add([50])
            #expect(try await fleet.place() == usable[0].id?.uuidString)
            #expect(await fleet.steps() == [1])
        }
    }

    @Test("A resource class of a site leaves out the hosts of other sites")
    func resourceClassSite() async throws {
        try await withFleet { fleet in
            let site = Site(
                name: "class-site", organizationScope: .organization(try fleet.fixture.organization.requireID()))
            try await site.save(on: fleet.app.db)
            let siteID = try site.requireID()
            _ = try await fleet.add(Array(repeating: 90, count: 35))
            let usable = try await fleet.add([50]) { $0.$site.id = siteID }
            let vm = try await fleet.vm()
            vm.resourceClass = try site.resourceClasses()[0]
            try await vm.save(on: fleet.app.db)
            try await fleet.app.workloadPlacement.createVM(vm: vm, db: fleet.app.db)
            #expect(try await VM.find(vm.id, on: fleet.app.db)?.hypervisorId == usable[0].id?.uuidString)
            #expect(await fleet.steps() == [1])
        }
    }

    @Test("A host that lost its connection, or takes no new work, is passed over")
    func passesAbsentHosts() async throws {
        try await withFleet { fleet in
            let gone = try await fleet.add([99])[0]
            await fleet.app.coordination.clearAgentPresence(agentKey: gone.identity.key)
            _ = try await fleet.add([98]) { $0.cordoned = true }
            _ = try await fleet.add([97]) { $0.organizationScope = nil }
            let usable = try await fleet.add([10])[0]
            #expect(try await fleet.place() == usable.id?.uuidString)
        }
    }

    @Test("Without a host that fits, the failure names every host")
    func failureReason() async throws {
        try await withFleet { fleet in
            let hosts = try await fleet.add(Array(repeating: 2, count: 40))
            do {
                _ = try await fleet.place(cpu: 3)
                Issue.record("The VM needs more CPUs than any host has")
            } catch let AgentServiceError.schedulingFailed(reason) {
                #expect(reason.contains("No agent has sufficient resources"))
                #expect(hosts.allSatisfy { reason.contains($0.name) })
            }
            #expect(await fleet.steps().isEmpty)
        }
    }

    @Test("Other strategies keep choosing among all hosts that fit")
    func otherStrategies() async throws {
        try await withFleet { fleet in
            let hosts = try await fleet.add(Array(1...40))
            // The fullest host that has room.
            #expect(try await fleet.place(cpu: 5, strategy: .bestFit) == hosts[4].id?.uuidString)
            var seen: Set<String?> = []
            for _ in 1...6 { seen.insert(try await fleet.place(strategy: .roundRobin)) }
            #expect(seen.count == 6)
            let big = Set(hosts.suffix(2).map { $0.id?.uuidString })
            for _ in 1...4 {
                let placed = try await fleet.place(cpu: 1, strategy: .random)
                #expect(hosts.contains { $0.id?.uuidString == placed })
            }
            #expect(big.contains(try await fleet.place(cpu: 39, strategy: .random)))
        }
    }

    @Test("Concurrent creates spread over equal hosts without taking too much of one")
    func burst() async throws {
        try await withFleet { fleet in
            // Room for one VM each.
            let hosts = try await fleet.add(Array(repeating: 1, count: 40))
            var vms: [VM] = []
            for _ in hosts { vms.append(try await fleet.vm()) }
            try await withThrowingTaskGroup(of: Void.self) { group in
                for vm in vms {
                    group.addTask { try await fleet.app.workloadPlacement.createVM(vm: vm, db: fleet.app.db) }
                }
                try await group.waitForAll()
            }
            let used = try await VM.query(on: fleet.app.db).all().compactMap(\.hypervisorId)
            #expect(Set(used).count == hosts.count)
        }
    }

    /// The load is computed twice, in the database for the order and in
    /// `SchedulableAgent` for the choice. Every source of a host's capacity has
    /// to count the same in both.
    @Test("The database ranks hosts by the same load as the scheduler")
    func sameLoad() async throws {
        try await withFleet { fleet in
            let gib: Int64 = 1 << 30
            func claim(cpu: Int64, memory: Int64) throws -> PendingResourceCommitment {
                let snapshot = try WorkloadResourceClassSnapshot(
                    classID: WorkloadResourceClassSnapshot.burstableID, siteID: UUID(), revision: 1,
                    policy: .burstable)
                let reservation = WorkloadAdmittedReservation(
                    cpus: 1, memory: .sandbox(memoryBytes: gib), policy: .burstable)
                return PendingResourceCommitment(
                    reservationID: UUID().uuidString, kind: .vm, workloadID: UUID(), generation: 1,
                    resourceClass: snapshot, previousReservation: reservation, reservation: reservation,
                    backend: .qemuVM, cpuMicroUnits: cpu, memoryBytes: memory)
            }
            func resources(cpu: Int, memory: Int64, microUnits: Int64? = nil) -> AgentResources {
                AgentResources(
                    totalCPU: 100, availableCPU: cpu, totalMemory: 100 * gib, availableMemory: memory,
                    totalDisk: 100 * gib, availableDisk: 30 * gib, availableCPUMicroUnits: microUnits)
            }

            var hosts = try await fleet.add([70, 0, 100])
            hosts += try await fleet.add([60]) { $0.availableCPUMicroUnits = 41_700_000 }
            hosts += try await fleet.add([60]) { $0.availableMemory = 7 * gib + 5 }
            hosts += try await fleet.add([60]) { $0.manifestInventoryComplete = false }
            hosts += try await fleet.add([60]) {
                $0.totalCPU = 0
                $0.totalDisk = 0
            }
            var states: [ResourceAdmissionState] = Array(repeating: .init(), count: 6)
            states[0].inventoryComplete = true
            states[1].inventoryComplete = false
            states[2].resources = resources(cpu: 20, memory: 50 * gib)
            states[3].resources = resources(cpu: 20, memory: 50 * gib, microUnits: 33_250_000)
            states[3].pending = [try claim(cpu: 1_500_000, memory: gib), try claim(cpu: 250_000, memory: 3 * gib)]
            states[3].placements = [
                .init(
                    kind: .vm, workloadID: UUID(), generation: 1, bootVolumeID: UUID(),
                    amount: .init(cpu: 1, memory: gib, disk: 5 * gib))
            ]
            states[4].pending = [try claim(cpu: 500_000_000, memory: 2 * gib)]
            states[5].pending = [try claim(cpu: 1, memory: 500 * gib)]
            for state in states {
                let host = try await fleet.add([80])[0]
                try await AgentResourceAdmission(agentID: host.requireID(), state: state).save(on: fleet.app.db)
                hosts.append(host)
            }

            func ranked(_ requirements: VMPlacementRequirements) async throws -> [HostRanking.Host] {
                try await HostRanking(
                    order: .leastLoaded, requirements: requirements,
                    scopes: [.organization(try fleet.fixture.organization.requireID())], storageHosts: nil
                ).next(100, after: [], on: fleet.app.db)
            }
            let all = await fleet.app.workloadPlacement.schedulableAgentsFromDatabase(
                serving: try fleet.fixture.project.requireID())
            #expect(all.count == hosts.count)

            // With nothing asked for, every host is ranked.
            let ranking = try await ranked(VMPlacementRequirements(cpu: 0, memory: 0, disk: 0))
            #expect(ranking.count == hosts.count)
            #expect(ranking.map(\.utilization) == ranking.map(\.utilization).sorted())
            for host in ranking {
                let agent = try #require(all.first { $0.id == host.id.uuidString })
                #expect(abs(agent.overallUtilization - host.utilization) < SchedulerService.UnreadHosts.rounding)
            }

            // A host that the scheduler would take is never left out.
            for (cpu, memory, disk) in [
                (1, gib, gib), (31, gib, gib), (32, gib, gib), (1, 46 * gib, 0), (1, 0, 31 * gib),
            ] {
                let requirements = VMPlacementRequirements(
                    cpu: cpu, memory: memory, disk: disk, hypervisorType: .firecracker)
                let fitting = all.filter {
                    $0.availableCPUMicroUnits >= requirements.effectiveCPU && $0.availableMemory >= memory
                        && $0.availableDisk >= disk
                }
                let qemu = VMPlacementRequirements(cpu: cpu, memory: memory, disk: disk)
                #expect(try await Set(ranked(qemu).map(\.id.uuidString)) == Set(fitting.map(\.id)))
                // No host here runs Firecracker.
                #expect(try await ranked(requirements).isEmpty)
            }
        }
    }
}
