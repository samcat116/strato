import Testing
import Vapor
import StratoShared
@testable import App

@Suite("SchedulerService Tests", .serialized)
struct SchedulerServiceTests {

    // MARK: - Test Data Helpers

    func createTestVM(
        cpu: Int = 2,
        memory: Int64 = 2048 * 1024 * 1024,
        disk: Int64 = 20000,
        hypervisorType: HypervisorType = .qemu
    ) -> VM {
        return VM(
            name: "test-vm",
            description: "Test VM",
            image: "test-image",
            projectID: UUID(),
            environment: "test",
            cpu: cpu,
            memory: memory,
            disk: disk,
            hypervisorType: hypervisorType
        )
    }

    func createTestAgent(
        id: String = "test-agent",
        name: String = "test-agent",
        totalCPU: Int = 8,
        availableCPU: Int = 6,
        totalMemory: Int64 = 16000 * 1024 * 1024,
        availableMemory: Int64 = 12000 * 1024 * 1024,
        totalDisk: Int64 = 100000,
        availableDisk: Int64 = 80000,
        physicalFreeDisk: Int64? = nil,
        status: AgentStatus = .online,
        runningVMCount: Int = 0,
        supportedHypervisors: [HypervisorType] = [.qemu],
        hypervisors: [HypervisorSupport] = [],
        architecture: CPUArchitecture? = nil,
        supportsInterVMNetworking: Bool = false,
        supportsMetadataService: Bool = false,
        siteID: UUID = UUID(),
        supportsSandboxWorkloads: Bool = false,
        supportsSandboxNetworking: Bool = false,
        supportsVTPM: Bool = false,
        supportsVsock: Bool = false,
        supportsVMGuestIdentity: Bool = false,
        supportsSandboxDiskSize: Bool = false,
        burstableEvidence: BurstableHostEvidence? = nil
    ) -> SchedulableAgent {
        return SchedulableAgent(
            id: id,
            name: name,
            totalCPU: totalCPU,
            availableCPU: availableCPU,
            totalMemory: totalMemory,
            availableMemory: availableMemory,
            totalDisk: totalDisk,
            availableDisk: availableDisk,
            physicalFreeDisk: physicalFreeDisk,
            status: status,
            runningVMCount: runningVMCount,
            supportedHypervisors: supportedHypervisors,
            hypervisors: hypervisors,
            architecture: architecture,
            supportsInterVMNetworking: supportsInterVMNetworking,
            supportsMetadataService: supportsMetadataService,
            siteID: siteID,
            supportsSandboxWorkloads: supportsSandboxWorkloads,
            supportsSandboxNetworking: supportsSandboxNetworking,
            supportsVTPM: supportsVTPM,
            supportsVsock: supportsVsock,
            supportsVMGuestIdentity: supportsVMGuestIdentity,
            supportsSandboxDiskSize: supportsSandboxDiskSize,
            burstableEvidence: burstableEvidence
        )
    }

    /// Placement requirements for a sandbox workload: Firecracker plus the
    /// explicit sandbox-runtime capability, no disk.
    func sandboxRequirements(
        cpu: Int = 1, memory: Int64 = 1000 * 1024 * 1024, requiresSandboxNetworking: Bool = false,
        requiresSandboxDiskSize: Bool = false
    ) -> VMPlacementRequirements {
        VMPlacementRequirements(
            cpu: cpu,
            memory: memory,
            disk: 0,
            hypervisorType: .firecracker,
            requiresSandboxRuntime: true,
            requiresSandboxNetworking: requiresSandboxNetworking,
            requiresSandboxDiskSize: requiresSandboxDiskSize
        )
    }

    @Test("Apple placement excludes unknown or incompatible host memory bounds")
    func appleMemoryPlacement() throws {
        let scheduler = SchedulerService(logger: Logger(label: "apple-memory"))
        let support = HypervisorSupport(
            type: .appleVirtualization, available: true, accelerated: true,
            minimumMemoryBytes: 512 << 20, maximumMemoryBytes: 2048 << 20)
        let unknown = createTestAgent(id: "unknown", supportedHypervisors: [.appleVirtualization])
        let compatible = createTestAgent(
            id: "compatible", supportedHypervisors: [.appleVirtualization],
            hypervisors: [support])
        let tooSmall = createTestAgent(
            id: "too-small", supportedHypervisors: [.appleVirtualization],
            hypervisors: [
                HypervisorSupport(
                    type: .appleVirtualization, available: true, accelerated: true,
                    minimumMemoryBytes: 512 << 20, maximumMemoryBytes: 1024 << 20)
            ])
        let vm = createTestVM(memory: 2048 << 20, hypervisorType: .appleVirtualization)
        #expect(try scheduler.selectAgent(for: vm, from: [unknown, tooSmall, compatible]) == "compatible")
        #expect(throws: SchedulerError.self) { try scheduler.selectAgent(for: vm, from: [unknown, tooSmall]) }
        let reserved = compatible.subtractingReservations(.zero)
        #expect(try scheduler.selectAgent(for: vm, from: [reserved]) == "compatible")
    }

    @Test("Site-pinned Apple placement permits NAT while retaining site and overlay constraints")
    func appleSitePlacement() throws {
        let scheduler = SchedulerService(logger: Logger(label: "apple-site"))
        let siteID = UUID()
        let support = HypervisorSupport(
            type: .appleVirtualization, available: true, accelerated: true,
            minimumMemoryBytes: 512 << 20, maximumMemoryBytes: 2048 << 20)
        let sameSite = createTestAgent(
            id: "same-site", supportedHypervisors: [.appleVirtualization],
            hypervisors: [support], siteID: siteID)
        let otherSite = createTestAgent(
            id: "other-site", supportedHypervisors: [.appleVirtualization],
            hypervisors: [support], siteID: UUID())
        func requirements(backend: HypervisorType = .appleVirtualization, overlay: Bool = false)
            -> VMPlacementRequirements
        {
            VMPlacementRequirements(
                cpu: 1, memory: 1 << 30, disk: 1,
                hypervisorType: backend, requiresInterVMNetworking: overlay, siteID: siteID)
        }
        #expect(
            try scheduler.selectAgent(requirements: requirements(), from: [otherSite, sameSite]) == "same-site")
        #expect(throws: SchedulerError.self) {
            try scheduler.selectAgent(requirements: requirements(), from: [otherSite])
        }
        #expect(throws: SchedulerError.self) {
            try scheduler.selectAgent(requirements: requirements(overlay: true), from: [sameSite])
        }
        let linuxNAT = createTestAgent(id: "linux-nat", siteID: siteID)
        #expect(throws: SchedulerError.self) {
            try scheduler.selectAgent(requirements: requirements(backend: .qemu), from: [linuxNAT])
        }
    }

    // MARK: - Resource Utilization Tests

    @Test("SchedulableAgent calculates CPU utilization correctly")
    func testCPUUtilization() throws {
        let agent = createTestAgent(totalCPU: 8, availableCPU: 6)
        #expect(agent.cpuUtilization == 0.25)  // (8-6)/8 = 0.25

        let fullyUtilized = createTestAgent(totalCPU: 8, availableCPU: 0)
        #expect(fullyUtilized.cpuUtilization == 1.0)

        let unused = createTestAgent(totalCPU: 8, availableCPU: 8)
        #expect(unused.cpuUtilization == 0.0)
    }

    @Test("SchedulableAgent calculates memory utilization correctly")
    func testMemoryUtilization() throws {
        let agent = createTestAgent(totalMemory: 16000 * 1024 * 1024, availableMemory: 12000 * 1024 * 1024)
        #expect(agent.memoryUtilization == 0.25)  // (16000-12000)/16000 = 0.25

        let fullyUtilized = createTestAgent(totalMemory: 16000 * 1024 * 1024, availableMemory: 0 * 1024 * 1024)
        #expect(fullyUtilized.memoryUtilization == 1.0)
    }

    @Test("SchedulableAgent ranks disk by commitments, not sparse physical usage")
    func testDiskUtilization() throws {
        let agent = createTestAgent(
            totalDisk: 100000,
            availableDisk: 20000,
            physicalFreeDisk: 80000)
        #expect(agent.diskUtilization == 0.8)
    }

    @Test("SchedulableAgent calculates overall utilization correctly")
    func testOverallUtilization() throws {
        let agent = createTestAgent(
            totalCPU: 8, availableCPU: 6,  // 25% utilization
            totalMemory: 16000 * 1024 * 1024, availableMemory: 12000 * 1024 * 1024,  // 25% utilization
            totalDisk: 100000, availableDisk: 80000  // 20% utilization
        )
        // Overall = (0.25 * 0.4) + (0.25 * 0.4) + (0.2 * 0.2) = 0.1 + 0.1 + 0.04 = 0.24
        let expected = 0.24
        #expect(abs(agent.overallUtilization - expected) < 0.001)
    }

    // MARK: - Least Loaded Strategy Tests

    @Test("Least loaded strategy selects agent with lowest utilization")
    func testLeastLoadedStrategy() throws {
        let logger = Logger(label: "test")
        let scheduler = SchedulerService(logger: logger, defaultStrategy: .leastLoaded)

        let agents = [
            createTestAgent(id: "agent1", name: "agent1", availableCPU: 2),  // 75% CPU util
            createTestAgent(id: "agent2", name: "agent2", availableCPU: 6),  // 25% CPU util - should be selected
            createTestAgent(id: "agent3", name: "agent3", availableCPU: 4),  // 50% CPU util
        ]

        let vm = createTestVM(cpu: 2, memory: 2000 * 1024 * 1024, disk: 10000)
        let selectedId = try scheduler.selectAgent(for: vm, from: agents)

        #expect(selectedId == "agent2")
    }

    @Test("Least loaded strategy with default strategy")
    func testLeastLoadedDefaultStrategy() throws {
        let logger = Logger(label: "test")
        let scheduler = SchedulerService(logger: logger)  // defaults to leastLoaded

        let agents = [
            // 75% memory utilization.
            createTestAgent(
                id: "agent1", name: "agent1", totalMemory: 16000 * 1024 * 1024, availableMemory: 4000 * 1024 * 1024),
            // 12.5% memory utilization.
            createTestAgent(
                id: "agent2", name: "agent2", totalMemory: 16000 * 1024 * 1024, availableMemory: 14000 * 1024 * 1024),
        ]

        let vm = createTestVM(cpu: 1, memory: 2000 * 1024 * 1024, disk: 10000)
        let selectedId = try scheduler.selectAgent(for: vm, from: agents)

        #expect(selectedId == "agent2")
    }

    // MARK: - Best Fit Strategy Tests

    @Test("Best fit strategy selects agent with least remaining capacity")
    func testBestFitStrategy() throws {
        let logger = Logger(label: "test")
        let scheduler = SchedulerService(logger: logger, defaultStrategy: .bestFit)

        let agents = [
            createTestAgent(
                id: "agent1", name: "agent1", availableCPU: 6, availableMemory: 12000 * 1024 * 1024,
                availableDisk: 80000),
            // Least capacity - should be selected
            createTestAgent(
                id: "agent2", name: "agent2", availableCPU: 2, availableMemory: 4000 * 1024 * 1024, availableDisk: 20000
            ),
            createTestAgent(
                id: "agent3", name: "agent3", availableCPU: 4, availableMemory: 8000 * 1024 * 1024, availableDisk: 50000
            ),
        ]

        let vm = createTestVM(cpu: 1, memory: 2000 * 1024 * 1024, disk: 10000)
        let selectedId = try scheduler.selectAgent(for: vm, from: agents, strategy: .bestFit)

        #expect(selectedId == "agent2")
    }

    // MARK: - Round Robin Strategy Tests

    @Test("Round robin strategy distributes VMs evenly")
    func testRoundRobinStrategy() throws {
        let logger = Logger(label: "test")
        let scheduler = SchedulerService(logger: logger, defaultStrategy: .roundRobin)

        let agents = [
            createTestAgent(id: "agent1", name: "agent1"),
            createTestAgent(id: "agent2", name: "agent2"),
            createTestAgent(id: "agent3", name: "agent3"),
        ]

        let vm = createTestVM(cpu: 1, memory: 1000 * 1024 * 1024, disk: 10000)

        // Should cycle through agents
        let first = try scheduler.selectAgent(for: vm, from: agents)
        let second = try scheduler.selectAgent(for: vm, from: agents)
        let third = try scheduler.selectAgent(for: vm, from: agents)
        let fourth = try scheduler.selectAgent(for: vm, from: agents)

        #expect(first == "agent1")
        #expect(second == "agent2")
        #expect(third == "agent3")
        #expect(fourth == "agent1")  // Wraps around
    }

    // MARK: - Random Strategy Tests

    @Test("Random strategy selects from eligible agents")
    func testRandomStrategy() throws {
        let logger = Logger(label: "test")
        let scheduler = SchedulerService(logger: logger, defaultStrategy: .random)

        let agents = [
            createTestAgent(id: "agent1", name: "agent1"),
            createTestAgent(id: "agent2", name: "agent2"),
        ]

        let vm = createTestVM(cpu: 1, memory: 1000 * 1024 * 1024, disk: 10000)
        let selectedId = try scheduler.selectAgent(for: vm, from: agents, strategy: .random)

        // Should select one of the agents
        #expect(selectedId == "agent1" || selectedId == "agent2")
    }

    // MARK: - Resource Filtering Tests

    @Test("Scheduler filters out offline agents")
    func testFiltersOfflineAgents() throws {
        let logger = Logger(label: "test")
        let scheduler = SchedulerService(logger: logger)

        let agents = [
            createTestAgent(id: "agent1", name: "agent1", status: .offline),
            createTestAgent(id: "agent2", name: "agent2", status: .online),
        ]

        let vm = createTestVM(cpu: 1, memory: 1000 * 1024 * 1024, disk: 10000)
        let selectedId = try scheduler.selectAgent(for: vm, from: agents)

        #expect(selectedId == "agent2")
    }

    @Test("Scheduler filters out agents with insufficient CPU")
    func testFiltersInsufficientCPU() throws {
        let logger = Logger(label: "test")
        let scheduler = SchedulerService(logger: logger)

        let agents = [
            createTestAgent(id: "agent1", name: "agent1", availableCPU: 1),  // Not enough
            createTestAgent(id: "agent2", name: "agent2", availableCPU: 4),  // Enough
        ]

        let vm = createTestVM(cpu: 2, memory: 1000 * 1024 * 1024, disk: 10000)
        let selectedId = try scheduler.selectAgent(for: vm, from: agents)

        #expect(selectedId == "agent2")
    }

    @Test("Scheduler filters out agents with insufficient memory")
    func testFiltersInsufficientMemory() throws {
        let logger = Logger(label: "test")
        let scheduler = SchedulerService(logger: logger)

        let agents = [
            createTestAgent(id: "agent1", name: "agent1", availableMemory: 1000 * 1024 * 1024),  // Not enough
            createTestAgent(id: "agent2", name: "agent2", availableMemory: 10000 * 1024 * 1024),  // Enough
        ]

        let vm = createTestVM(cpu: 1, memory: 5000 * 1024 * 1024, disk: 10000)
        let selectedId = try scheduler.selectAgent(for: vm, from: agents)

        #expect(selectedId == "agent2")
    }

    @Test("Scheduler filters out agents with insufficient disk")
    func testFiltersInsufficientDisk() throws {
        let logger = Logger(label: "test")
        let scheduler = SchedulerService(logger: logger)

        let agents = [
            createTestAgent(id: "agent1", name: "agent1", availableDisk: 5000),  // Not enough
            createTestAgent(id: "agent2", name: "agent2", availableDisk: 50000),  // Enough
        ]

        let vm = createTestVM(cpu: 1, memory: 1000 * 1024 * 1024, disk: 20000)
        let selectedId = try scheduler.selectAgent(for: vm, from: agents)

        #expect(selectedId == "agent2")
    }

    // MARK: - Error Handling Tests

    @Test("Scheduler throws error when no agents available")
    func testNoAgentsAvailable() throws {
        let logger = Logger(label: "test")
        let scheduler = SchedulerService(logger: logger)

        let agents: [SchedulableAgent] = []
        let vm = createTestVM()

        #expect(throws: SchedulerError.self) {
            try scheduler.selectAgent(for: vm, from: agents)
        }
    }

    @Test("Scheduler throws error when no agents have sufficient resources")
    func testInsufficientResources() throws {
        let logger = Logger(label: "test")
        let scheduler = SchedulerService(logger: logger)

        let agents = [
            createTestAgent(
                id: "agent1", name: "agent1", availableCPU: 1, availableMemory: 500 * 1024 * 1024, availableDisk: 5000)
        ]

        let vm = createTestVM(cpu: 4, memory: 8000 * 1024 * 1024, disk: 50000)  // Requires more than available

        #expect(throws: SchedulerError.self) {
            try scheduler.selectAgent(for: vm, from: agents)
        }
    }

    @Test("Scheduler throws error when all agents are offline")
    func testAllAgentsOffline() throws {
        let logger = Logger(label: "test")
        let scheduler = SchedulerService(logger: logger)

        let agents = [
            createTestAgent(id: "agent1", name: "agent1", status: .offline),
            createTestAgent(id: "agent2", name: "agent2", status: .offline),
        ]

        let vm = createTestVM()

        #expect(throws: SchedulerError.self) {
            try scheduler.selectAgent(for: vm, from: agents)
        }
    }

    // MARK: - Strategy Override Tests

    @Test("Strategy can be overridden per request")
    func testStrategyOverride() throws {
        let logger = Logger(label: "test")
        let scheduler = SchedulerService(logger: logger, defaultStrategy: .leastLoaded)

        let agents = [
            createTestAgent(id: "agent1", name: "agent1", availableCPU: 2),  // Higher utilization
            createTestAgent(id: "agent2", name: "agent2", availableCPU: 6),  // Lower utilization
        ]

        let vm = createTestVM(cpu: 1, memory: 1000 * 1024 * 1024, disk: 10000)

        // Default strategy (least loaded) should select agent2
        let defaultSelection = try scheduler.selectAgent(for: vm, from: agents)
        #expect(defaultSelection == "agent2")

        // Override with best fit (should select agent with least capacity = agent1)
        let overrideSelection = try scheduler.selectAgent(for: vm, from: agents, strategy: .bestFit)
        #expect(overrideSelection == "agent1")
    }

    // MARK: - Edge Cases

    @Test("Scheduler handles agent with zero total resources")
    func testZeroTotalResources() throws {
        let logger = Logger(label: "test")
        let scheduler = SchedulerService(logger: logger)

        let agents = [
            createTestAgent(id: "agent1", name: "agent1", totalCPU: 0, availableCPU: 0),
            createTestAgent(id: "agent2", name: "agent2", totalCPU: 8, availableCPU: 6),
        ]

        let vm = createTestVM(cpu: 1, memory: 1000 * 1024 * 1024, disk: 10000)
        let selectedId = try scheduler.selectAgent(for: vm, from: agents)

        // Should select agent2 since agent1 has no resources
        #expect(selectedId == "agent2")
    }

    @Test("Scheduler handles exact resource match")
    func testExactResourceMatch() throws {
        let logger = Logger(label: "test")
        let scheduler = SchedulerService(logger: logger)

        let agents = [
            createTestAgent(
                id: "agent1", name: "agent1", availableCPU: 2, availableMemory: 2560 * 1024 * 1024, availableDisk: 20000
            )
        ]

        let vm = createTestVM(cpu: 2, memory: 2048 * 1024 * 1024, disk: 20000)
        let selectedId = try scheduler.selectAgent(for: vm, from: agents)

        #expect(selectedId == "agent1")
    }

    // MARK: - Hard Placement Constraint Tests

    @Test("Firecracker VM only lands on a Firecracker-capable agent")
    func testHypervisorConstraintSelectsCapableAgent() throws {
        let logger = Logger(label: "test")
        let scheduler = SchedulerService(logger: logger)

        let agents = [
            // More attractive by utilization, but QEMU-only (e.g. a macOS agent)
            createTestAgent(id: "qemu-only", name: "qemu-only", availableCPU: 8, supportedHypervisors: [.qemu]),
            createTestAgent(
                id: "linux-agent", name: "linux-agent", availableCPU: 2, supportedHypervisors: [.qemu, .firecracker]),
        ]

        let vm = createTestVM(cpu: 1, memory: 1000 * 1024 * 1024, disk: 10000, hypervisorType: .firecracker)
        let selectedId = try scheduler.selectAgent(for: vm, from: agents)

        #expect(selectedId == "linux-agent")
    }

    @Test("Firecracker VM fails placement when no agent supports it")
    func testHypervisorConstraintFailsWithoutCapableAgent() throws {
        let logger = Logger(label: "test")
        let scheduler = SchedulerService(logger: logger)

        let agents = [
            createTestAgent(id: "mac1", name: "mac1", supportedHypervisors: [.qemu]),
            createTestAgent(id: "mac2", name: "mac2", supportedHypervisors: [.qemu]),
        ]

        let vm = createTestVM(hypervisorType: .firecracker)

        do {
            _ = try scheduler.selectAgent(for: vm, from: agents)
            Issue.record("Expected unsupportedHypervisor error")
        } catch let error as SchedulerError {
            guard case .unsupportedHypervisor(let required, let onlineAgents, let agentsWithoutHypervisors) = error
            else {
                Issue.record("Expected unsupportedHypervisor, got \(error)")
                return
            }
            #expect(required == .firecracker)
            #expect(onlineAgents == 2)
            #expect(agentsWithoutHypervisors == 0)
        }
    }

    @Test("Agents advertising no hypervisors are counted in the mismatch error")
    func testUnsupportedHypervisorCountsBrokenAgents() throws {
        let logger = Logger(label: "test")
        let scheduler = SchedulerService(logger: logger)

        let agents = [
            createTestAgent(id: "healthy", name: "healthy", supportedHypervisors: [.qemu]),
            createTestAgent(id: "broken", name: "broken", supportedHypervisors: []),
        ]

        let vm = createTestVM(hypervisorType: .firecracker)

        do {
            _ = try scheduler.selectAgent(for: vm, from: agents)
            Issue.record("Expected unsupportedHypervisor error")
        } catch let error as SchedulerError {
            guard case .unsupportedHypervisor(_, _, let agentsWithoutHypervisors) = error else {
                Issue.record("Expected unsupportedHypervisor, got \(error)")
                return
            }
            #expect(agentsWithoutHypervisors == 1)
            #expect(error.description.contains("advertise no usable hypervisor backend"))
        }
    }

    @Test("Fleet with no usable hypervisors fails with a configuration-pointing error")
    func testNoUsableHypervisors() throws {
        let logger = Logger(label: "test")
        let scheduler = SchedulerService(logger: logger)

        // e.g. agents whose QEMU binary probe failed at registration
        let agents = [
            createTestAgent(id: "broken1", name: "broken1", supportedHypervisors: []),
            createTestAgent(id: "broken2", name: "broken2", supportedHypervisors: []),
        ]

        let vm = createTestVM(hypervisorType: .qemu)

        do {
            _ = try scheduler.selectAgent(for: vm, from: agents)
            Issue.record("Expected noUsableHypervisors error")
        } catch let error as SchedulerError {
            guard case .noUsableHypervisors(let onlineAgents) = error else {
                Issue.record("Expected noUsableHypervisors, got \(error)")
                return
            }
            #expect(onlineAgents == 2)
            #expect(error.description.contains("binary path"))
        }
    }

    @Test("Architecture requirement excludes mismatched and unknown-arch agents")
    func testArchitectureConstraint() throws {
        let logger = Logger(label: "test")
        let scheduler = SchedulerService(logger: logger)

        let agents = [
            createTestAgent(id: "intel", name: "intel", availableCPU: 8, architecture: .x86_64),
            createTestAgent(id: "unknown-arch", name: "unknown-arch", availableCPU: 8, architecture: nil),
            createTestAgent(id: "arm", name: "arm", availableCPU: 2, architecture: .arm64),
        ]

        let requirements = VMPlacementRequirements(
            cpu: 1, memory: 1000 * 1024 * 1024, disk: 10000, architecture: .arm64)
        let selectedId = try scheduler.selectAgent(requirements: requirements, from: agents)

        #expect(selectedId == "arm")
    }

    @Test("Architecture requirement fails placement when no host matches")
    func testArchitectureConstraintFails() throws {
        let logger = Logger(label: "test")
        let scheduler = SchedulerService(logger: logger)

        let agents = [
            createTestAgent(id: "intel", name: "intel", architecture: .x86_64),
            createTestAgent(id: "unknown-arch", name: "unknown-arch", architecture: nil),
        ]

        let requirements = VMPlacementRequirements(
            cpu: 1, memory: 1000 * 1024 * 1024, disk: 10000, architecture: .arm64)

        do {
            _ = try scheduler.selectAgent(requirements: requirements, from: agents)
            Issue.record("Expected architectureMismatch error")
        } catch let error as SchedulerError {
            guard case .architectureMismatch(let required) = error else {
                Issue.record("Expected architectureMismatch, got \(error)")
                return
            }
            #expect(required == .arm64)
        }
    }

    @Test("A VM only lands on a host that can run its CPU type")
    func cpuTypeConstraint() throws {
        func qemu(_ types: [String]?) -> HypervisorSupport {
            HypervisorSupport(type: .qemu, available: true, accelerated: true, cpuTypes: types)
        }
        let scheduler = SchedulerService(logger: Logger(label: "test"))
        let agents = [
            createTestAgent(id: "outdated", name: "outdated", availableCPU: 8, hypervisors: [qemu(nil)]),
            createTestAgent(id: "old", name: "old", availableCPU: 7, hypervisors: [qemu(["x86-64-v2"])]),
            createTestAgent(
                id: "milan", name: "milan", availableCPU: 2,
                hypervisors: [qemu(["x86-64-v2", "x86-64-v3", "EPYC-Milan"])]),
        ]
        func place(_ type: VMCPUType) throws -> String {
            try scheduler.selectAgent(
                requirements: VMPlacementRequirements(cpu: 1, memory: 1 << 30, disk: 10000, cpuType: type),
                from: agents)
        }

        #expect(try place(.host) == "outdated")
        #expect(try place(.portable(.v2)) == "old")
        #expect(try place(.portable(.v3)) == "milan")
        #expect(try place(.model("EPYC-Milan")) == "milan")

        let error = #expect(throws: SchedulerError.self) { try place(.portable(.v4)) }
        let reason = try #require(error).description
        #expect(reason.contains("'x86-64-v4' (3 checked)"))
        #expect(reason.contains("They offer: host, EPYC-Milan, x86-64-v2, x86-64-v3"))
        #expect(reason.contains("1 of them must update the agent"))
    }

    @Test("Inter-VM networking requirement excludes user-mode-only agents")
    func testNetworkCapabilityConstraint() throws {
        let logger = Logger(label: "test")
        let scheduler = SchedulerService(logger: logger)

        let agents = [
            createTestAgent(id: "slirp", name: "slirp", availableCPU: 8, supportsInterVMNetworking: false),
            createTestAgent(id: "ovn", name: "ovn", availableCPU: 2, supportsInterVMNetworking: true),
        ]

        let requirements = VMPlacementRequirements(
            cpu: 1, memory: 1000 * 1024 * 1024, disk: 10000, requiresInterVMNetworking: true)
        let selectedId = try scheduler.selectAgent(requirements: requirements, from: agents)

        #expect(selectedId == "ovn")
    }

    @Test("IMDS bootstrap derives OVN and metadata-service placement requirements")
    func testIMDSBootstrapRequiresMetadataCapableOVNAgent() throws {
        let logger = Logger(label: "test")
        let scheduler = SchedulerService(logger: logger)
        let isoVM = createTestVM()
        let imdsVM = createTestVM()
        imdsVM.metadataSource = .imds

        #expect(!SchedulerService.placementRequirements(for: isoVM).requiresInterVMNetworking)
        #expect(!SchedulerService.placementRequirements(for: isoVM).requiresMetadataService)
        #expect(SchedulerService.placementRequirements(for: imdsVM).requiresInterVMNetworking)
        #expect(SchedulerService.placementRequirements(for: imdsVM).requiresMetadataService)

        let agents = [
            createTestAgent(
                id: "slirp", name: "slirp", availableCPU: 8,
                supportsInterVMNetworking: false),
            createTestAgent(
                id: "metadata-off", name: "metadata-off", availableCPU: 6,
                supportsInterVMNetworking: true, supportsMetadataService: false),
            createTestAgent(
                id: "metadata-ready", name: "metadata-ready", availableCPU: 2,
                supportsInterVMNetworking: true, supportsMetadataService: true),
        ]

        let selectedId = try scheduler.selectAgent(for: imdsVM, from: agents)

        #expect(selectedId == "metadata-ready")
    }

    @Test("IMDS bootstrap fails closed when no OVN agent advertises metadata serving")
    func testIMDSBootstrapRejectsMetadataDisabledFleet() throws {
        let scheduler = SchedulerService(logger: Logger(label: "test"))
        let imdsVM = createTestVM()
        imdsVM.metadataSource = .imds
        let agents = [
            createTestAgent(
                id: "metadata-off", name: "metadata-off",
                supportsInterVMNetworking: true, supportsMetadataService: false)
        ]

        do {
            _ = try scheduler.selectAgent(for: imdsVM, from: agents)
            Issue.record("Expected metadataServiceUnsatisfied error")
        } catch let error as SchedulerError {
            guard case .metadataServiceUnsatisfied(let eligibleAgents) = error else {
                Issue.record("Expected metadataServiceUnsatisfied, got \(error)")
                return
            }
            #expect(eligibleAgents == 1)
        }
    }

    @Test("Inter-VM networking requirement fails placement on user-mode-only fleet")
    func testNetworkCapabilityConstraintFails() throws {
        let logger = Logger(label: "test")
        let scheduler = SchedulerService(logger: logger)

        let agents = [
            createTestAgent(id: "slirp", name: "slirp", supportsInterVMNetworking: false)
        ]

        let requirements = VMPlacementRequirements(
            cpu: 1, memory: 1000 * 1024 * 1024, disk: 10000, requiresInterVMNetworking: true)

        do {
            _ = try scheduler.selectAgent(requirements: requirements, from: agents)
            Issue.record("Expected networkCapabilityUnsatisfied error")
        } catch let error as SchedulerError {
            guard case .networkCapabilityUnsatisfied = error else {
                Issue.record("Expected networkCapabilityUnsatisfied, got \(error)")
                return
            }
        }
    }

    @Test("Sandbox placement only lands on agents advertising the sandbox runtime")
    func testSandboxRuntimeConstraintSelectsCapableAgent() throws {
        let logger = Logger(label: "test")
        let scheduler = SchedulerService(logger: logger)

        let agents = [
            // Firecracker-capable and more attractive by utilization, but the
            // runtime was never advertised (no guest image, or a pre-runtime
            // build) — hypervisor support alone must not qualify it.
            createTestAgent(
                id: "fc-only", name: "fc-only", availableCPU: 8,
                supportedHypervisors: [.qemu, .firecracker]),
            createTestAgent(
                id: "sandbox-ready", name: "sandbox-ready", availableCPU: 2,
                supportedHypervisors: [.qemu, .firecracker], supportsSandboxWorkloads: true),
        ]

        let selectedId = try scheduler.selectAgent(requirements: sandboxRequirements(), from: agents)

        #expect(selectedId == "sandbox-ready")
    }

    @Test("Sandbox placement fails with its own error when no agent advertises the runtime")
    func testSandboxRuntimeConstraintFails() throws {
        let logger = Logger(label: "test")
        let scheduler = SchedulerService(logger: logger)

        let agents = [
            createTestAgent(id: "fc1", name: "fc1", supportedHypervisors: [.firecracker]),
            createTestAgent(id: "fc2", name: "fc2", supportedHypervisors: [.firecracker]),
        ]

        do {
            _ = try scheduler.selectAgent(requirements: sandboxRequirements(), from: agents)
            Issue.record("Expected sandboxRuntimeUnsatisfied error")
        } catch let error as SchedulerError {
            guard case .sandboxRuntimeUnsatisfied(let eligibleAgents) = error else {
                Issue.record("Expected sandboxRuntimeUnsatisfied, got \(error)")
                return
            }
            #expect(eligibleAgents == 2)
            #expect(error.description.contains("sandbox runtime"))
        }
    }

    @Test("A networked sandbox skips a sandbox-capable agent that cannot realize a NIC")
    func testSandboxNetworkingConstraintNarrowsToCapableAgent() throws {
        let logger = Logger(label: "test")
        let scheduler = SchedulerService(logger: logger)

        let agents = [
            // Runs sandboxes and is far more attractive by utilization, but it
            // is unjailed / user-mode / running an old guest image — the NIC
            // would never exist.
            createTestAgent(
                id: "no-net", name: "no-net", availableCPU: 8,
                supportedHypervisors: [.firecracker], supportsSandboxWorkloads: true),
            createTestAgent(
                id: "net-ready", name: "net-ready", availableCPU: 2,
                supportedHypervisors: [.firecracker], supportsSandboxWorkloads: true,
                supportsSandboxNetworking: true),
        ]

        let selectedId = try scheduler.selectAgent(
            requirements: sandboxRequirements(requiresSandboxNetworking: true), from: agents)

        #expect(selectedId == "net-ready")
        // A network-free sandbox has no such constraint and takes the roomier host.
        #expect(try scheduler.selectAgent(requirements: sandboxRequirements(), from: agents) == "no-net")
    }

    @Test("A networked sandbox fails with its own error when no agent can realize a NIC")
    func testSandboxNetworkingConstraintFails() throws {
        let logger = Logger(label: "test")
        let scheduler = SchedulerService(logger: logger)

        let agents = [
            createTestAgent(
                id: "sb1", name: "sb1", supportedHypervisors: [.firecracker],
                supportsSandboxWorkloads: true),
            createTestAgent(
                id: "sb2", name: "sb2", supportedHypervisors: [.firecracker],
                supportsSandboxWorkloads: true),
        ]

        do {
            _ = try scheduler.selectAgent(
                requirements: sandboxRequirements(requiresSandboxNetworking: true), from: agents)
            Issue.record("Expected sandboxNetworkingUnsatisfied error")
        } catch let error as SchedulerError {
            guard case .sandboxNetworkingUnsatisfied(let eligibleAgents) = error else {
                Issue.record("Expected sandboxNetworkingUnsatisfied, got \(error)")
                return
            }
            // Counted against the sandbox-capable pool, not the whole fleet:
            // that is the set an operator would have to fix.
            #expect(eligibleAgents == 2)
            #expect(error.description.contains("sandbox a NIC"))
        }
    }

    @Test("A chosen sandbox disk size narrows placement to hosts that apply it")
    func testSandboxDiskSizeConstraint() throws {
        let scheduler = SchedulerService(logger: Logger(label: "test"))
        let old = createTestAgent(
            id: "old", name: "old", availableCPU: 8, supportedHypervisors: [.firecracker],
            supportsSandboxWorkloads: true)
        let current = createTestAgent(
            id: "current", name: "current", availableCPU: 2, supportedHypervisors: [.firecracker],
            supportsSandboxWorkloads: true, supportsSandboxDiskSize: true)
        let sized = sandboxRequirements(requiresSandboxDiskSize: true)

        #expect(try scheduler.selectAgent(requirements: sized, from: [old, current]) == "current")
        #expect(try scheduler.selectAgent(requirements: sandboxRequirements(), from: [old, current]) == "old")
        #expect {
            _ = try scheduler.selectAgent(requirements: sized, from: [old])
        } throws: { error in
            guard case .sandboxDiskSizeUnsatisfied(eligibleAgents: 1) = error as? SchedulerError else { return false }
            return true
        }
    }

    @Test("Sandbox placement without Firecracker support fails as unsupported hypervisor")
    func testSandboxRuntimeReportsHypervisorGapFirst() throws {
        let logger = Logger(label: "test")
        let scheduler = SchedulerService(logger: logger)

        // A QEMU-only fleet fails at the more fundamental hypervisor stage,
        // pointing at the actual gap rather than the runtime capability.
        let agents = [
            createTestAgent(id: "qemu", name: "qemu", supportedHypervisors: [.qemu])
        ]

        do {
            _ = try scheduler.selectAgent(requirements: sandboxRequirements(), from: agents)
            Issue.record("Expected unsupportedHypervisor error")
        } catch let error as SchedulerError {
            guard case .unsupportedHypervisor(let required, _, _) = error else {
                Issue.record("Expected unsupportedHypervisor, got \(error)")
                return
            }
            #expect(required == .firecracker)
        }
    }

    @Test("Sandbox-capable but resource-starved fleet fails on resources")
    func testSandboxRuntimeConstraintThenResources() throws {
        let logger = Logger(label: "test")
        let scheduler = SchedulerService(logger: logger)

        let agents = [
            createTestAgent(
                id: "starved", name: "starved", availableCPU: 0,
                supportedHypervisors: [.firecracker], supportsSandboxWorkloads: true)
        ]

        do {
            _ = try scheduler.selectAgent(requirements: sandboxRequirements(cpu: 2), from: agents)
            Issue.record("Expected insufficientResources error")
        } catch let error as SchedulerError {
            guard case .insufficientResources = error else {
                Issue.record("Expected insufficientResources, got \(error)")
                return
            }
        }
    }

    @Test("Hypervisor constraint is checked before resources")
    func testConstraintErrorPrecedence() throws {
        let logger = Logger(label: "test")
        let scheduler = SchedulerService(logger: logger)

        // The only Firecracker-capable agent is also resource-starved: the
        // failure should still be reported as insufficient resources, not as
        // unsupported hypervisor, because a capable agent exists.
        let agents = [
            createTestAgent(
                id: "starved", name: "starved", availableCPU: 0, supportedHypervisors: [.qemu, .firecracker]),
            createTestAgent(id: "qemu-only", name: "qemu-only", availableCPU: 8, supportedHypervisors: [.qemu]),
        ]

        let vm = createTestVM(cpu: 2, hypervisorType: .firecracker)

        do {
            _ = try scheduler.selectAgent(for: vm, from: agents)
            Issue.record("Expected insufficientResources error")
        } catch let error as SchedulerError {
            guard case .insufficientResources = error else {
                Issue.record("Expected insufficientResources, got \(error)")
                return
            }
        }
    }

    // MARK: - Machine profile: Secure Boot and vTPM (issue #565)

    /// Requirements for a Windows-shaped VM: firmware boot with Secure Boot
    /// and a TPM 2.0.
    private func windowsRequirements(cpu: Int = 2, memory: Int64 = 1000 * 1024 * 1024) -> VMPlacementRequirements {
        VMPlacementRequirements(
            cpu: cpu,
            memory: memory,
            disk: 0,
            hypervisorType: .qemu,
            requiresVTPM: true
        )
    }

    @Test("A vTPM VM only places on an agent that advertised swtpm")
    func testVTPMPlacementPrefersCapableAgent() throws {
        let scheduler = SchedulerService(logger: Logger(label: "test"))

        let agents = [
            // New enough to understand the machine profile and far more
            // attractive by utilization — but it never advertised swtpm, so it
            // would boot the guest with no TPM and Windows setup would refuse.
            createTestAgent(id: "no-swtpm", name: "no-swtpm", availableCPU: 8),
            createTestAgent(
                id: "tpm-ready", name: "tpm-ready", availableCPU: 2,
                supportsVTPM: true),
        ]

        let selectedId = try scheduler.selectAgent(requirements: windowsRequirements(), from: agents)

        #expect(selectedId == "tpm-ready")
    }

    @Test("A vTPM VM with no swtpm-capable agent fails at placement, not silently")
    func testVTPMConstraintFails() throws {
        let scheduler = SchedulerService(logger: Logger(label: "test"))

        let agents = [
            createTestAgent(id: "a1", name: "a1"),
            createTestAgent(id: "a2", name: "a2"),
        ]

        do {
            _ = try scheduler.selectAgent(requirements: windowsRequirements(), from: agents)
            Issue.record("Expected vtpmUnsatisfied error")
        } catch let error as SchedulerError {
            guard case .vtpmUnsatisfied(let eligibleAgents) = error else {
                Issue.record("Expected vtpmUnsatisfied, got \(error)")
                return
            }
            #expect(eligibleAgents == 2)
            #expect(error.description.contains("swtpm"))
            // Installing the package is not enough: libvirtd starts and
            // supervises swtpm and caches host capabilities, so a node that
            // does not restart it keeps reporting no TPM however many times
            // its agent re-registers (STR-136).
            #expect(error.description.contains("restart libvirtd"))
        }
    }

    /// The requirements a VM implies must carry its vTPM intent, or the gate
    /// above would never engage on the real create path.
    @Test("Placement requirements carry the VM's TPM intent")
    func testPlacementRequirementsCarryMachineProfile() throws {
        let plain = createTestVM(cpu: 2)
        #expect(!SchedulerService.placementRequirements(for: plain).requiresVTPM)

        let windows = createTestVM(cpu: 2)
        windows.secureBoot = true
        windows.tpmEnabled = true
        #expect(SchedulerService.placementRequirements(for: windows).requiresVTPM)
    }

    // MARK: - Guest agent vsock placement (STR-76)

    @Test("A guest-agent VM only places on an agent that advertised vhost-vsock")
    func testGuestAgentPlacementPrefersVsockCapableAgent() throws {
        let scheduler = SchedulerService(logger: Logger(label: "test"))
        let requirements = VMPlacementRequirements(
            cpu: 2, memory: 1000 * 1024 * 1024, disk: 0, hypervisorType: .qemu, requiresVsock: true)
        let agents = [
            // More attractive to least-loaded placement, but it cannot start
            // a QEMU domain containing the guest agent's vsock device.
            createTestAgent(id: "no-vsock", name: "no-vsock", availableCPU: 8),
            createTestAgent(
                id: "vsock-ready", name: "vsock-ready", availableCPU: 2,
                supportsVsock: true),
        ]

        let selectedId = try scheduler.selectAgent(requirements: requirements, from: agents)

        #expect(selectedId == "vsock-ready")
    }

    @Test("A guest-agent VM fails placement when no agent advertised vhost-vsock")
    func testGuestAgentVsockConstraintFails() throws {
        let scheduler = SchedulerService(logger: Logger(label: "test"))
        let requirements = VMPlacementRequirements(
            cpu: 2, memory: 1000 * 1024 * 1024, disk: 0, hypervisorType: .qemu, requiresVsock: true)
        let agents = [
            createTestAgent(id: "a1", name: "a1"),
            createTestAgent(id: "a2", name: "a2"),
        ]

        do {
            _ = try scheduler.selectAgent(requirements: requirements, from: agents)
            Issue.record("Expected vsockUnsatisfied error")
        } catch let error as SchedulerError {
            guard case .vsockUnsatisfied(let eligibleAgents) = error else {
                Issue.record("Expected vsockUnsatisfied, got \(error)")
                return
            }
            #expect(eligibleAgents == 2)
            #expect(error.description.contains("vhost_vsock"))
            #expect(error.description.contains("/dev/vhost-vsock"))
        }
    }

    @Test("Placement requirements carry the VM's guest-agent intent")
    func testPlacementRequirementsCarryGuestAgentIntent() throws {
        let plain = createTestVM(cpu: 2)
        #expect(!SchedulerService.placementRequirements(for: plain).requiresVsock)

        let managed = createTestVM(cpu: 2)
        managed.guestAgentEnabled = true
        #expect(SchedulerService.placementRequirements(for: managed).requiresVsock)
        #expect(!SchedulerService.placementRequirements(for: managed).requiresVMGuestIdentity)
    }

    // MARK: - Identity daemon placement (STR-172)

    @Test("A VM with the identity daemon only places on an agent that installs it")
    func testGuestIdentityPlacement() throws {
        let vm = createTestVM(cpu: 2)
        vm.guestIdentityEnabled = true
        let requirements = SchedulerService.placementRequirements(for: vm)
        #expect(requirements.requiresVsock)

        let scheduler = SchedulerService(logger: Logger(label: "test"))
        // An older agent has the device, but would start the VM without the daemon.
        let older = createTestAgent(id: "older", name: "older", availableCPU: 8, supportsVsock: true)
        let current = createTestAgent(
            id: "current", name: "current", availableCPU: 2, supportsVsock: true, supportsVMGuestIdentity: true)
        #expect(try scheduler.selectAgent(requirements: requirements, from: [older, current]) == "current")
        do {
            _ = try scheduler.selectAgent(requirements: requirements, from: [older])
            Issue.record("Expected vmGuestIdentityUnsatisfied error")
        } catch SchedulerError.vmGuestIdentityUnsatisfied(let eligibleAgents) {
            #expect(eligibleAgents == 1)
        }
    }

}

@Suite("effective memory placement")
struct EffectiveMemoryPlacementTests {
    private let mib: Int64 = 1024 * 1024

    private func agent(available: Int64, overhead: Int64 = WorkloadMemoryReservation.defaultQEMUOverheadBytes)
        -> SchedulableAgent
    {
        SchedulableAgent(
            id: "host", name: "host", totalCPU: 4, availableCPU: 4,
            totalMemory: 4096 * mib, availableMemory: available, totalDisk: 1024, availableDisk: 1024,
            qemuOverheadBytes: overhead, status: .online, runningVMCount: 0,
            supportedHypervisors: [.qemu, .firecracker], architecture: .arm64, siteID: UUID(),
            supportsSandboxWorkloads: true)
    }

    @Test(arguments: ["qemu", "firecracker", "sandbox"])
    func effectiveBoundary(backend: String) throws {
        let requirements = VMPlacementRequirements(
            cpu: 1, memory: 1024 * mib, disk: 0,
            hypervisorType: backend == "qemu" ? .qemu : .firecracker, architecture: .arm64,
            requiresSandboxRuntime: backend == "sandbox")
        let effective = requirements.effectiveMemory(on: agent(available: 0))
        let scheduler = SchedulerService(logger: Logger(label: "memory-placement-test"))
        for delta in [Int64(-1), 0, 1] {
            let candidate = agent(available: effective + delta)
            if delta < 0 {
                #expect(throws: SchedulerError.self) {
                    try scheduler.selectAgent(requirements: requirements, from: [candidate])
                }
            } else {
                #expect(try scheduler.selectAgent(requirements: requirements, from: [candidate]) == "host")
            }
        }
    }

    @Test func configuredAllowanceAndAlignedHotplug() async throws {
        let requirements = VMPlacementRequirements(
            cpu: 1, memory: 1024 * mib, maxMemory: 1792 * mib,
            disk: 0, architecture: .arm64)
        let host = agent(available: 1792 * mib, overhead: 256 * mib)
        #expect(requirements.effectiveMemory(on: host) == 1792 * mib)
        let scheduler = SchedulerService(logger: Logger(label: "memory-placement-test"))
        let coordination = CoordinationService(
            store: InMemoryCoordinationStore(), logger: Logger(label: "memory-placement-test"))
        #expect(
            try await scheduler.selectAndReserveAgent(
                requirements: requirements, vmId: "vm",
                from: [host], coordination: coordination) == "host")
        let claims = await coordination.activeReservations(agentIds: ["host"])
        #expect(claims["host"]?.memory == 1792 * mib)
        // Reported availability is already net of host reserve. Coordination
        // holds effective bytes only, so no operand is subtracted a second time.
        #expect(host.subtractingReservations(try #require(claims["host"])).availableMemory == 0)
        await #expect(throws: SchedulerError.self) {
            try await scheduler.selectAndReserveAgent(
                requirements: requirements, vmId: "second",
                from: [host], coordination: coordination)
        }
    }
}
