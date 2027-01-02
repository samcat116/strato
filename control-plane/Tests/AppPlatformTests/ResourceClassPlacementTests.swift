import Foundation
import Testing
import Vapor
import StratoShared
@testable import App

@Suite("Resource class placement")
struct ResourceClassPlacementTests {
    @Test func fractionalClaimsAreAtomic() async throws {
        let store = InMemoryCoordinationStore()
        let capacity = ReservationAmounts(cpu: 1, memory: 0, disk: 0)
        for index in 0..<4 {
            #expect(
                await store.tryReserve(
                    agentKey: "host", vmId: "w\(index)",
                    amounts: ReservationAmounts(memory: 0, disk: 0, cpuMicroUnits: 250_000), capacity: capacity,
                    ttlSeconds: 60))
        }
        #expect(await store.reservedTotal(agentKey: "host").cpuMicroUnits == 1_000_000)
        #expect(
            await store.tryReserve(
                agentKey: "host", vmId: "extra",
                amounts: ReservationAmounts(memory: 0, disk: 0, cpuMicroUnits: 1), capacity: capacity, ttlSeconds: 60)
                == false)
        #expect(
            await store.tryReserve(
                agentKey: "host", vmId: "w0",
                amounts: ReservationAmounts(memory: 0, disk: 0, cpuMicroUnits: 250_000), capacity: capacity,
                ttlSeconds: 60))
    }

    @Test func saturatedCapacityCannotWrapAndAdmitAnotherClaim() async {
        let store = InMemoryCoordinationStore()
        let capacity = ReservationAmounts(memory: .max, disk: .max, cpuMicroUnits: .max)
        #expect(
            await store.tryReserve(
                agentKey: "overflow", vmId: "full", amounts: capacity, capacity: capacity, ttlSeconds: 60))
        #expect(
            await store.tryReserve(
                agentKey: "overflow", vmId: "extra", amounts: ReservationAmounts(memory: 1, disk: 1, cpuMicroUnits: 1),
                capacity: capacity, ttlSeconds: 60) == false)
        #expect(await store.reservedTotal(agentKey: "overflow") == capacity)
    }

    @Test func guaranteedReferencePinsItsSiteWithoutRequiringOverlayNetworking() throws {
        let fixture = SchedulerServiceTests()
        let siteID = UUID()
        let snapshot = try WorkloadResourceClassSnapshot(
            classID: WorkloadResourceClassSnapshot.guaranteedID, siteID: siteID, revision: 1, policy: .guaranteed)
        let requirements = VMPlacementRequirements(cpu: 1, memory: 1024, disk: 0, resourceClass: snapshot)
        let selected = try SchedulerService(logger: Logger(label: "class-test")).selectAgent(
            requirements: requirements,
            from: [fixture.createTestAgent(id: "other"), fixture.createTestAgent(id: "scoped", siteID: siteID)],
            vmName: "guaranteed")
        #expect(selected == "scoped")
    }

    @Test func outstandingFractionalClaimsPreserveSubCPUCapacity() {
        let agent = SchedulerServiceTests().createTestAgent(availableCPU: 1)
        let net = agent.subtractingReservations(ReservationAmounts(memory: 0, disk: 0, cpuMicroUnits: 250_000))
        #expect(net.availableCPUMicroUnits == 750_000)
        #expect(net.availableCPU == 0)
        let second = net.subtractingReservations(ReservationAmounts(memory: 0, disk: 0, cpuMicroUnits: 250_000))
        #expect(second.availableCPUMicroUnits == 500_000)
    }

    @Test func generationClaimsReplaceRetriesButRollbackOnlyTheirOwnDelta() async throws {
        let store = InMemoryCoordinationStore()
        let id = UUID()
        let first = CoordinationService.growthReservationID(workloadID: id, generation: 1, mutationID: UUID())
        // An aborted transaction's generation may be reused by another writer.
        let second = CoordinationService.growthReservationID(workloadID: id, generation: 1, mutationID: UUID())
        #expect(first != second)
        let capacity = ReservationAmounts(memory: 4096, disk: 0, cpuMicroUnits: 500_000)
        let quarter = ReservationAmounts(memory: 1024, disk: 0, cpuMicroUnits: 250_000)
        #expect(
            await store.tryReserve(agentKey: "host", vmId: first, amounts: quarter, capacity: capacity, ttlSeconds: 60))
        #expect(
            await store.tryReserve(agentKey: "host", vmId: first, amounts: quarter, capacity: capacity, ttlSeconds: 60))
        #expect(
            await store.tryReserve(agentKey: "host", vmId: second, amounts: quarter, capacity: capacity, ttlSeconds: 60)
        )
        #expect(await store.reservedTotal(agentKey: "host").cpuMicroUnits == 500_000)
        await store.releaseReservation(agentKey: "host", vmId: second)
        #expect(await store.reservedVMIds(agentKey: "host") == [first])
        #expect(await store.reservedTotal(agentKey: "host") == quarter)
    }

    @Test func hostCriteriaRequireCompleteBackendEvidenceAndReceiptFreshness() throws {
        let now = Date(timeIntervalSince1970: 1000)
        let siteID = UUID()
        let snapshot = try WorkloadResourceClassSnapshot(
            classID: WorkloadResourceClassSnapshot.burstableID, siteID: siteID, revision: 1, policy: .burstable)
        let signal = PressureStallTelemetry.available(
            some: .init(average10: 0, average60: 0, average300: 0, totalMicroseconds: 0), full: nil)
        let telemetry = HostResourceTelemetry(
            sampledAt: now.addingTimeInterval(9999), health: .healthy,
            cpuPressure: signal, memoryPressure: signal, ioPressure: .unavailable, swapTotalBytes: .unavailable,
            swapUsedBytes: .unavailable, zswapStoredBytes: .unavailable, zswapPoolBytes: .unavailable,
            zramUsedBytes: .unavailable, majorFaultsTotal: .unavailable, reclaimScannedPagesTotal: .unavailable,
            reclaimReclaimedPagesTotal: .unavailable, oomKillsTotal: .unavailable, mglruEnabled: .unavailable)
        let agent = Agent(
            name: "host", hostname: "host.test", version: "test", siteID: siteID,
            resources: .init(
                totalCPU: 1, availableCPU: 1, totalMemory: 4096, availableMemory: 4096, totalDisk: 4096,
                availableDisk: 4096),
            resourceTelemetry: telemetry, resourceTelemetryReceivedAt: now)
        for mask in 0..<16 {
            agent.resourceClassEnforcement = [
                .init(
                    backend: .qemuVM, controllersDelegated: mask & 1 != 0,
                    stableOwnership: mask & 2 != 0, preExecutionEnforcement: mask & 4 != 0,
                    effectiveReadback: mask & 8 != 0)
            ]
            let refusal = WorkloadResourceClassService.hostRefusal(snapshot, backend: .qemuVM, agent: agent, now: now)
            #expect((refusal == nil) == (mask == 15))
        }
        #expect(
            WorkloadResourceClassService.hostRefusal(
                snapshot, backend: .jailedFirecrackerSandbox, agent: agent, now: now) != nil)
        agent.resourceTelemetryReceivedAt = now.addingTimeInterval(-61)
        #expect(WorkloadResourceClassService.hostRefusal(snapshot, backend: .qemuVM, agent: agent, now: now) != nil)
        agent.resourceTelemetryReceivedAt = nil
        #expect(WorkloadResourceClassService.hostRefusal(snapshot, backend: .qemuVM, agent: agent, now: now) != nil)
        agent.resourceTelemetryReceivedAt = now
        agent.resourceClassEnforcement = (agent.resourceClassEnforcement ?? []) + (agent.resourceClassEnforcement ?? [])
        #expect(WorkloadResourceClassService.hostRefusal(snapshot, backend: .qemuVM, agent: agent, now: now) != nil)
    }

    // MARK: - Burstable placement

    private static let burstableSite = UUID()

    private func requirements(
        _ policy: WorkloadResourceClassPolicy = .burstable, cpu: Int = 1, memory: Int64 = 1024,
        hypervisorType: HypervisorType = .qemu, sandbox: Bool = false
    ) throws -> VMPlacementRequirements {
        VMPlacementRequirements(
            cpu: cpu, memory: memory, disk: 0, hypervisorType: hypervisorType, requiresSandboxRuntime: sandbox,
            resourceClass: try WorkloadResourceClassSnapshot(
                classID: policy.kind == .burstable
                    ? WorkloadResourceClassSnapshot.burstableID : WorkloadResourceClassSnapshot.guaranteedID,
                siteID: Self.burstableSite, revision: policy.kind == .burstable ? 3 : 1, policy: policy))
    }

    private func host(
        _ name: String, availableCPU: Int = 1, cpuPressure: Double = 0, memoryPressure: Double = 0,
        supported: Bool = true, backend: WorkloadResourceClassBackend = .qemuVM
    ) -> SchedulableAgent {
        func signal(_ average10: Double) -> PressureStallTelemetry {
            .available(
                some: .init(average10: average10, average60: 0, average300: 0, totalMicroseconds: 0), full: nil)
        }
        let now = Date(timeIntervalSince1970: 1000)
        let agent = Agent(
            name: name, hostname: "\(name).test", version: "test", siteID: Self.burstableSite,
            resources: .init(
                totalCPU: 1, availableCPU: 1, totalMemory: 4096, availableMemory: 4096, totalDisk: 4096,
                availableDisk: 4096),
            resourceTelemetry: HostResourceTelemetry(
                sampledAt: now, health: .healthy, cpuPressure: signal(cpuPressure),
                memoryPressure: signal(memoryPressure), ioPressure: .unavailable, swapTotalBytes: .unavailable,
                swapUsedBytes: .unavailable, zswapStoredBytes: .unavailable, zswapPoolBytes: .unavailable,
                zramUsedBytes: .unavailable, majorFaultsTotal: .unavailable, reclaimScannedPagesTotal: .unavailable,
                reclaimReclaimedPagesTotal: .unavailable, oomKillsTotal: .unavailable, mglruEnabled: .unavailable),
            resourceTelemetryReceivedAt: now)
        agent.resourceClassEnforcement = [
            .init(
                backend: backend, controllersDelegated: true, stableOwnership: supported,
                preExecutionEnforcement: true, effectiveReadback: true)
        ]
        return SchedulerServiceTests().createTestAgent(
            id: name, name: name, availableCPU: availableCPU, supportedHypervisors: [.qemu, .firecracker],
            siteID: Self.burstableSite, supportsSandboxWorkloads: true,
            burstableEvidence: BurstableHostEvidence(agent: agent, evaluatedAt: now))
    }

    private func select(_ requirements: VMPlacementRequirements, from agents: [SchedulableAgent]) throws -> String {
        try SchedulerService(logger: Logger(label: "class-test")).selectAgent(
            requirements: requirements, from: agents, vmName: "workload")
    }

    private func refusal(_ requirements: VMPlacementRequirements, from agents: [SchedulableAgent]) throws -> String {
        try #require(throws: SchedulerError.self) { _ = try select(requirements, from: agents) }.description
    }

    @Test("Each eligible host reports only the resources it lacks, including QEMU overhead")
    func placementShortfalls() throws {
        let gib: Int64 = 1 << 30
        let wanted = VMPlacementRequirements(cpu: 1, memory: gib, disk: 4 * gib)
        func candidate(_ name: String, cpu: Int = 1, memory: Int64 = 2 << 30, disk: Int64 = 4 << 30)
            -> SchedulableAgent
        {
            SchedulerServiceTests().createTestAgent(
                id: name, name: name, availableCPU: cpu, availableMemory: memory,
                totalDisk: 8 * gib, availableDisk: disk, physicalFreeDisk: 8 * gib)
        }

        let full = candidate("thin", disk: 0)
        let reason = try refusal(
            wanted,
            from: [
                candidate("cores", cpu: 0), candidate("ram", memory: gib), full,
                candidate("small", cpu: 0, memory: gib, disk: gib),
                SchedulerServiceTests().createTestAgent(name: "excluded", availableCPU: 0, status: .offline),
            ])
        let cpu = "CPU 0 vCPU free, needs 1 vCPU"
        let memory = "memory 1 GiB free, needs 1.5 GiB"
        let details = reason.replacingOccurrences(
            of: "No agent has sufficient resources. Resource class=guaranteed. ", with: "")
        #expect(
            details.components(separatedBy: "; ").sorted() == [
                "cores: \(cpu)",
                "ram: \(memory)",
                "small: \(cpu), \(memory), disk 1 GiB free, needs 4 GiB",
                "thin: disk 0 B free, needs 4 GiB",
            ])
        // Overcommitted thin volumes leave zero allocatable disk even if physical
        // space remains. A workload without a local disk can still use the host.
        #expect(try select(VMPlacementRequirements(cpu: 1, memory: gib, disk: 0), from: [full]) == "thin")
        let fits = candidate("fits", memory: 1536 << 20)
        #expect(try select(wanted, from: [fits]) == "fits")
        let race = SchedulerError.insufficientResources(required: wanted, available: [fits])
        #expect(race.description == "No agent has sufficient resources. Resource class=guaranteed.")
    }

    @Test("A fractional CPU claim and a one-byte disk shortage stay visible")
    func smallShortfalls() throws {
        let agent = host("fractional").subtractingReservations(
            ReservationAmounts(memory: 0, disk: 0, cpuMicroUnits: 875_000))
        let reason = try refusal(requirements(), from: [host("unsupported", supported: false), agent])
        #expect(reason.hasSuffix("fractional: CPU 0.125 vCPU free, needs 0.25 vCPU"))
        #expect(!reason.contains("unsupported"))
        let disk = SchedulerServiceTests().createTestAgent(totalDisk: 1 << 30, availableDisk: (1 << 30) - 1)
        let diskReason = try refusal(VMPlacementRequirements(cpu: 1, memory: 1024, disk: 1 << 30), from: [disk])
        #expect(diskReason.contains("disk 1073741823 B free, needs 1073741824 B"))
    }

    @Test("Capacity failures include both raw shortages and hosts exhausted by reservations")
    func mixedReservationShortfalls() async throws {
        let logger = Logger(label: "mixed-shortfalls")
        let scheduler = SchedulerService(logger: logger)
        let coordination = CoordinationService(store: InMemoryCoordinationStore(), logger: logger)
        let wanted = try requirements(.guaranteed)
        let reserved = host("reserved")
        _ = try await scheduler.selectAndReserveAgent(
            requirements: wanted, vmId: "first", from: [reserved], coordination: coordination)
        let outside = SchedulerServiceTests().createTestAgent(name: "outside", availableCPU: 0)
        do {
            _ = try await scheduler.selectAndReserveAgent(
                requirements: wanted, vmId: "second", from: [host("full", availableCPU: 0), reserved, outside],
                coordination: coordination)
            Issue.record("Both eligible hosts lack CPU")
        } catch let error as SchedulerError {
            #expect(error.description.hasSuffix("full, reserved: CPU 0 vCPU free, needs 1 vCPU"))
            #expect(!error.description.contains("outside"))
        }
    }

    @Test("Repeated shortfalls share a description and large fleets have bounded output")
    func boundedShortfalls() throws {
        let hosts = (0..<500).map { host("host-\($0)", availableCPU: 0) }
        let reason = try refusal(requirements(.guaranteed), from: hosts)
        #expect(reason.utf8.count <= 2048)
        #expect(reason.contains("more hosts"))
        #expect(reason.components(separatedBy: "CPU 0 vCPU").count == 2)
    }

    @Test func fourBurstableWorkloadsShareOneCPUAndGuaranteedStaysOneToOne() throws {
        for (policy, fits) in [(WorkloadResourceClassPolicy.burstable, 4), (.guaranteed, 1)] {
            let wanted = try requirements(policy)
            var agent = host("host")
            for _ in 0..<fits {
                #expect(try select(wanted, from: [agent]) == "host")
                agent = agent.subtractingReservations(
                    ReservationAmounts(memory: 0, disk: 0, cpuMicroUnits: wanted.effectiveCPU))
            }
            #expect(agent.availableCPUMicroUnits == 0)
            let reason = try refusal(wanted, from: [agent])
            #expect(reason.contains("Resource class=\(policy.kind.protocolValue)"))
            let needed = fits == 4 ? "0.25" : "1"
            #expect(reason.hasSuffix("host: CPU 0 vCPU free, needs \(needed) vCPU"))
        }
    }

    @Test func pressureRefusesBurstableWithItsReasonButNotGuaranteed() throws {
        let busy = host("busy", cpuPressure: 42.5)
        let starved = host("starved", memoryPressure: 9)
        let reason = try refusal(requirements(), from: [busy, starved])
        #expect(reason.contains("busy: CPU pressure is 42.5%, above this class's limit of 10.0%"))
        #expect(reason.contains("starved: memory pressure is 9.0%, above this class's limit of 5.0%"))
        #expect(reason.contains("use the guaranteed class"))
        #expect(try select(requirements(.guaranteed), from: [busy]) == "busy")
        // One calm host is enough.
        #expect(try select(requirements(), from: [busy, starved, host("calm")]) == "calm")
    }

    @Test func burstableNeedsAHostThatProvedItsBackend() throws {
        let unsupported = host("old", supported: false)
        #expect(try refusal(requirements(), from: [unsupported]).contains("old: its agent has not confirmed"))
        #expect(try select(requirements(.guaranteed), from: [unsupported]) == "old")
        // Evidence for one backend says nothing about the other.
        let jailed = host("jailed", backend: .jailedFirecrackerSandbox)
        let sandbox = try requirements(hypervisorType: .firecracker, sandbox: true)
        #expect(try select(sandbox, from: [jailed, host("qemu-only")]) == "jailed")
        #expect(throws: SchedulerError.self) { try select(requirements(), from: [jailed]) }
        #expect(throws: SchedulerError.self) { try select(sandbox, from: [host("qemu-only")]) }
        // An agent from before this contract reports nothing at all.
        let silent = SchedulerServiceTests().createTestAgent(id: "silent", siteID: Self.burstableSite)
        #expect(throws: SchedulerError.self) { try select(requirements(), from: [silent]) }
    }

    @Test func ordinaryFirecrackerAndAppleVMsCannotBeBurstable() throws {
        let policy = try requirements().resourceClass
        for hypervisor in [HypervisorType.firecracker, .appleVirtualization] {
            #expect(throws: Abort.self) {
                try WorkloadResourceClassService.requireEnforceable(policy, hypervisorType: hypervisor)
            }
            try WorkloadResourceClassService.requireEnforceable(nil, hypervisorType: hypervisor)
        }
        try WorkloadResourceClassService.requireEnforceable(policy, hypervisorType: .qemu)
        let ordinary = try requirements(hypervisorType: .firecracker)
        #expect(try refusal(ordinary, from: [host("host")]).contains("needs a QEMU VM or a sandbox"))
    }

    @Test func aMovingVMKeepsWhatItWasAdmittedWith() throws {
        let gibibyte: Int64 = 1 << 30
        let early = try WorkloadResourceClassPolicy(
            kind: .burstable, cpuAllocationRatio: 2, memoryAllocationRatio: 1, memoryHighPercent: 99)
        let memory = WorkloadMemoryReservation(guestBytes: gibibyte, backendOverheadBytes: gibibyte / 4)
        // One CPU at 2:1, then one more after the site went to 4:1.
        let admitted = WorkloadAdmittedReservation(cpus: 1, memory: memory, policy: early)
            .growing(cpus: 2, memory: memory, policy: .burstable)
        #expect(admitted.cpuMicroUnits == 750_000)

        let vm = VM(
            name: "moving", description: "", image: "test", projectID: UUID(), environment: "test", cpu: 2,
            memory: gibibyte, disk: 0)
        vm.resourceClass = try requirements().resourceClass
        vm.admittedReservation = admitted
        let agent = host("target")
        let moving = SchedulerService.placementRequirements(for: vm, keepingAdmission: true)
        #expect(moving.effectiveCPU == 750_000)
        #expect(moving.effectiveMemory(on: agent) == admitted.effectiveMemoryBytes)
        // A fresh placement is priced by the class as it is now.
        let fresh = SchedulerService.placementRequirements(for: vm)
        #expect(fresh.effectiveCPU == 500_000)
        #expect(fresh.effectiveMemory(on: agent) != admitted.effectiveMemoryBytes)
        // Guaranteed work always reserves its full size on the host it moves to.
        vm.resourceClass = try requirements(.guaranteed).resourceClass
        #expect(SchedulerService.placementRequirements(for: vm, keepingAdmission: true).effectiveCPU == 2_000_000)
    }

    @Test func memoryRatioDiscountsGuestMemoryButNeverOverhead() throws {
        let policy = try WorkloadResourceClassPolicy(
            kind: .burstable, cpuAllocationRatio: 4, memoryAllocationRatio: 2, memoryHighPercent: 80)
        let wanted = try requirements(policy, memory: 1 << 30)
        let agent = host("host")
        let undiscounted = wanted.memoryReservation(on: agent)
        let effective = wanted.effectiveReservation(on: agent)
        #expect(effective.guestBytes == undiscounted.guestBytes / 2)
        #expect(effective.backendOverheadBytes == undiscounted.backendOverheadBytes)
        #expect(wanted.effectiveMemory(on: agent) == effective.effectiveBytes)
    }
}
