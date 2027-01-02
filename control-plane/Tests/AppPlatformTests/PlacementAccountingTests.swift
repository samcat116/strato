import AppTestSupport
import Fluent
import Foundation
import StratoShared
import Testing
import Vapor
@testable import App

@Suite("Placement handoff", .serialized, .postgresFixture)
struct PlacementAccountingTests {
    @Test("Eight stale selections cannot commit on the last core together")
    func concurrentAssignments() async throws {
        try await withTestApp { app in
            let builder = TestDataBuilder(db: app.db)
            _ = try await builder.createOrganization()
            let agent = try await builder.createAgent(named: "last-core")
            agent.availableCPU = 1
            agent.availableCPUMicroUnits = 1_000_000
            try await agent.save(on: app.db)
            let id = try agent.requireID()
            let winners = try await withThrowingTaskGroup(of: Bool.self) { group in
                for _ in 0..<8 {
                    group.addTask {
                        try await app.db.transaction { tx in
                            try await ResourceAdmissionService.stagePlacement(
                                .init(
                                    kind: .vm, workloadID: UUID(), generation: 1,
                                    amount: .init(cpu: 1, memory: 1, disk: 0)),
                                agentID: id, on: tx)
                        }
                    }
                }
                var count = 0
                for try await committed in group { if committed { count += 1 } }
                return count
            }
            #expect(winners == 1)
            let row = try #require(try await AgentResourceAdmission.find(id, on: app.db))
            #expect(row.state.placements?.count == 1)
            #expect(ResourceAdmissionService.capacity(agent: agent, state: row.state).cpuMicroUnits == 0)
        }
    }

    @Test("Generation zero may gain and lose a provisional charge before settling")
    func provisionalRollbackAndRestart() async throws {
        try await withTestApp { app in
            let builder = TestDataBuilder(db: app.db)
            _ = try await builder.createOrganization()
            let agent = try await builder.createAgent(named: "handoff")
            let host = try agent.requireID()
            let vm = UUID(), volume = UUID(), boot = UUID(), session = UUID()
            let amount = ReservationAmounts(cpu: 1, memory: 1024, disk: 4096)
            try await app.db.transaction { tx in
                try await InventorySessionFence.replace(session, agentID: host, on: tx)
                let placed = try await ResourceAdmissionService.stagePlacement(
                    .init(kind: .vm, workloadID: vm, generation: 1, bootVolumeID: volume, amount: amount),
                    agentID: host, on: tx)
                #expect(placed)
            }
            func send(
                _ sequence: Int64, _ used: ReservationAmounts, generation: Int64 = 0,
                from token: UUID, process: UUID, accepted: Bool = true
            ) async throws -> ResourceAdmissionState {
                var entry = ObservedVMState(
                    vmId: vm, status: generation == 0 ? .unknown : .shutdown, observedGeneration: generation)
                entry.accountedCpuMicroUnits = used.cpuMicroUnits
                entry.accountedMemoryBytes = used.memory
                var disk = ObservedVolumeState(
                    volumeId: volume, present: used.disk > 0, observedGeneration: used.disk > 0 ? 1 : 0)
                disk.accountedDiskBytes = used.disk
                let memory = HostMemoryAccounting(
                    physicalBytes: 8192, hostReservedBytes: 0, workloadEffectiveBytes: used.memory)
                let report = ObservedStateReport(
                    agentId: host.uuidString, vms: [entry],
                    resources: AgentResources(
                        totalCPU: 2, availableCPU: 2 - used.cpu,
                        totalMemory: 8192, availableMemory: memory.remainingAllocatableBytes,
                        totalDisk: 8192, availableDisk: 8192 - used.disk,
                        memoryAccounting: memory, availableCPUMicroUnits: 2_000_000 - used.cpuMicroUnits),
                    resourceEnforcement: .init(
                        agentBootID: process, sequence: sequence, sampledAt: Date(),
                        inventoryComplete: true, acknowledgements: []),
                    volumes: [disk])
                let outcome = try await ResourceAdmissionService.accept(
                    report, agentID: host, sessionID: token, inventoryComplete: true, on: app.db)
                if case .accepted = outcome {
                    #expect(accepted)
                } else {
                    #expect(!accepted)
                }
                let state = try #require(try await AgentResourceAdmission.find(host, on: app.db)).state
                let capacity = ResourceAdmissionService.capacity(agent: agent, state: state)
                #expect(capacity == ReservationAmounts(cpu: 1, memory: 7168, disk: 4096))
                return state
            }
            let unseen = try await send(1, .zero, from: session, process: boot)
            #expect(unseen.amounts == amount)
            let cpu = ReservationAmounts(cpu: 1, memory: 0, disk: 0)
            let partial = try await send(2, cpu, from: session, process: boot)
            #expect(partial.amounts == ReservationAmounts(memory: 1024, disk: 4096))
            _ = try await send(2, amount, generation: 1, from: session, process: boot, accepted: false)
            _ = try await send(1, amount, generation: 1, from: session, process: boot, accepted: false)
            let provisional = try await send(
                3, .init(cpu: 1, memory: 1024, disk: 0), from: session, process: boot)
            #expect(provisional.amounts == ReservationAmounts(memory: 0, disk: 4096))
            let rolledBack = try await send(4, .zero, from: session, process: boot)
            #expect(rolledBack.amounts == amount)
            let successor = UUID(), restarted = UUID()
            try await app.db.transaction { tx in
                try await InventorySessionFence.replace(successor, agentID: host, on: tx)
                try await ResourceAdmissionService.invalidateSession(agentID: host, on: tx)
            }
            let fresh = try await send(0, .zero, from: successor, process: restarted)
            #expect(fresh.amounts == amount)
            _ = try await send(5, amount, generation: 1, from: session, process: boot, accepted: false)
            let diskOnly = try await send(
                1, .init(memory: 0, disk: 4096), from: successor, process: restarted)
            #expect(diskOnly.amounts == ReservationAmounts(cpu: 1, memory: 1024, disk: 0))
            let covered = try await send(2, amount, generation: 1, from: successor, process: restarted)
            #expect(covered.placements?.isEmpty == true)
        }
    }
}

@Suite("Placement evidence")
struct PlacementEvidenceTests {
    @Test("Volumes larger than the host's disk together still prove coverage")
    func overcommittedDisk() throws {
        let id = UUID()
        let charge = PlacementCommitment(
            kind: .sandbox, workloadID: id, generation: 1,
            amount: .init(memory: 1024, disk: 0, cpuMicroUnits: 250_000))
        var entry = ObservedSandboxState(sandboxId: id, status: .running, observedGeneration: 1)
        entry.accountedCpuMicroUnits = 250_000
        entry.accountedMemoryBytes = 1024
        let volumes = (0..<2).map { _ in
            var volume = ObservedVolumeState(volumeId: UUID(), present: true, observedGeneration: 1)
            volume.accountedDiskBytes = 3000
            return volume
        }
        // Thin volumes may promise more than the disk holds. The agent then
        // reports no free disk, which says nothing about how far it is over.
        func capture(availableDisk: Int64) -> PlacementAccounting? {
            let memory = HostMemoryAccounting(physicalBytes: 4096, hostReservedBytes: 0, workloadEffectiveBytes: 1024)
            return PlacementAccounting(
                .init(
                    agentId: UUID().uuidString, vms: [], sandboxes: [entry],
                    resources: .init(
                        totalCPU: 1, availableCPU: 0, totalMemory: 4096, availableMemory: 3072,
                        totalDisk: 4096, availableDisk: availableDisk, memoryAccounting: memory,
                        availableCPUMicroUnits: 750_000),
                    volumes: volumes))
        }
        #expect(try #require(capture(availableDisk: 0)).remaining(charge) == nil)
        #expect(capture(availableDisk: 1) == nil)
    }

    @Test("Sandboxes with more CPU than the host has together still prove coverage")
    func overcommittedCPU() throws {
        let id = UUID()
        let charge = PlacementCommitment(
            kind: .sandbox, workloadID: id, generation: 1,
            amount: .init(memory: 0, disk: 0, cpuMicroUnits: 1_500_000))
        var entry = ObservedSandboxState(sandboxId: id, status: .running, observedGeneration: 1)
        entry.accountedCpuMicroUnits = 1_500_000
        func capture(availableCPU: Int64) -> PlacementAccounting? {
            let memory = HostMemoryAccounting(physicalBytes: 4096, hostReservedBytes: 0, workloadEffectiveBytes: 0)
            return PlacementAccounting(
                .init(
                    agentId: UUID().uuidString, vms: [], sandboxes: [entry],
                    resources: .init(
                        totalCPU: 1, availableCPU: 0, totalMemory: 4096, availableMemory: 4096,
                        totalDisk: 0, availableDisk: 0, memoryAccounting: memory,
                        availableCPUMicroUnits: availableCPU)))
        }
        #expect(try #require(capture(availableCPU: 0)).remaining(charge) == nil)
        #expect(capture(availableCPU: 1) == nil)
    }

    @Test("Missing, duplicate and inconsistent entries cannot prove coverage")
    func evidence() throws {
        let id = UUID()
        let charge = PlacementCommitment(
            kind: .sandbox, workloadID: id, generation: 1,
            amount: .init(memory: 1024, disk: 0, cpuMicroUnits: 250_000))
        func capture(_ entries: [ObservedSandboxState]) -> PlacementAccounting? {
            let memory = HostMemoryAccounting(physicalBytes: 4096, hostReservedBytes: 0, workloadEffectiveBytes: 1024)
            return PlacementAccounting(
                .init(
                    agentId: UUID().uuidString, vms: [], sandboxes: entries,
                    resources: .init(
                        totalCPU: 1, availableCPU: 0, totalMemory: 4096, availableMemory: 3072,
                        totalDisk: 0, availableDisk: 0, memoryAccounting: memory, availableCPUMicroUnits: 750_000)))
        }
        var entry = ObservedSandboxState(sandboxId: id, status: .running, observedGeneration: 1)
        #expect(try #require(capture([entry])).remaining(charge)?.uncovered == charge.promised)
        entry.accountedCpuMicroUnits = 250_000
        entry.accountedMemoryBytes = 1024
        #expect(try #require(capture([entry])).remaining(charge) == nil)
        #expect(capture([entry, entry]) == nil)
        entry.accountedMemoryBytes = 1025
        #expect(capture([entry]) == nil)
        entry.accountedMemoryBytes = 0
        entry.accountedCpuMicroUnits = 250_001
        #expect(capture([entry]) == nil)
    }
}
