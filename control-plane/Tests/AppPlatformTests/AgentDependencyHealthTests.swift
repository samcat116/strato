import Foundation
import Logging
import MetricsTestKit
import StratoShared
import Testing

@testable import App

@Suite("Agent dependency health gates")
struct AgentDependencyHealthTests {
    @Test("Duplicate dependency IDs retain only the freshest observation")
    func duplicateDependencyIDs() throws {
        let older = observation(
            .libvirt, capability: .qemuPlacement, state: .unhealthy,
            checkedAt: Date(timeIntervalSince1970: 100))
        let networking = observation(
            .ovnOvs, capability: .overlayNetworking, state: .healthy,
            checkedAt: Date(timeIntervalSince1970: 150))
        let newer = observation(
            .libvirt, capability: .qemuPlacement, state: .healthy,
            checkedAt: Date(timeIntervalSince1970: 200))

        let normalized = AgentService.normalizedDependencyObservations([older, networking, newer])

        #expect(normalized.map(\.id) == [.libvirt, .ovnOvs])
        #expect(try #require(normalized.first).checkedAt == newer.checkedAt)
        #expect(try #require(normalized.first).functionalState == .healthy)
    }

    @Test("Fresh health gates only the capability it affects")
    func featureScopedGating() {
        let now = Date()
        let agent = makeAgent(
            observations: [
                observation(.libvirt, capability: .qemuPlacement, state: .unhealthy, checkedAt: now),
                observation(.ovnOvs, capability: .overlayNetworking, state: .healthy, checkedAt: now),
            ], receivedAt: now)
        let instant = ClusterInstant.testing(now)

        #expect(!agent.supportedHypervisors(at: instant).contains(.qemu))
        #expect(agent.supportedHypervisors(at: instant).contains(.firecracker))
        #expect(agent.supportsInterVMNetworking(at: instant))
    }

    @Test("Stale observations refuse new placement without changing agent liveness")
    func staleObservation() {
        let now = Date()
        let staleReceipt = now.addingTimeInterval(-61)
        let agent = makeAgent(
            observations: [
                observation(
                    .libvirt, capability: .qemuPlacement, state: .healthy,
                    checkedAt: now.addingTimeInterval(3_600)),
                observation(
                    .ovnOvs, capability: .overlayNetworking, state: .healthy,
                    checkedAt: now.addingTimeInterval(3_600)),
            ], receivedAt: staleReceipt)

        #expect(agent.status == .online)
        #expect(!agent.dependencyAllows(.qemuPlacement, at: .testing(now)))
        #expect(!agent.dependencyAllows(.overlayNetworking, at: .testing(now)))
    }

    @Test("Agent clock skew does not change the freshness window")
    func agentClockSkew() {
        let receivedAt = Date(timeIntervalSince1970: 20_000)
        let agent = makeAgent(
            observations: [
                observation(
                    .libvirt, capability: .qemuPlacement, state: .healthy,
                    checkedAt: receivedAt.addingTimeInterval(-3_600)),
                observation(
                    .ovnOvs, capability: .overlayNetworking, state: .healthy,
                    checkedAt: receivedAt.addingTimeInterval(3_600)),
            ], receivedAt: receivedAt)

        let fresh = receivedAt.addingTimeInterval(59)
        #expect(agent.dependencyAllows(.qemuPlacement, at: .testing(fresh)))
        #expect(agent.dependencyAllows(.overlayNetworking, at: .testing(fresh)))

        let stale = receivedAt.addingTimeInterval(61)
        #expect(!agent.dependencyAllows(.qemuPlacement, at: .testing(stale)))
        #expect(!agent.dependencyAllows(.overlayNetworking, at: .testing(stale)))
    }

    @Test("Dependency freshness is independent of the process wall clock")
    func dependencyFreshnessUsesClusterInstant() {
        let receivedAt = Date(timeIntervalSince1970: 1_000)
        let agent = makeAgent(
            observations: [
                observation(
                    .libvirt, capability: .qemuPlacement, state: .healthy,
                    checkedAt: receivedAt)
            ], receivedAt: receivedAt)

        let instant = ClusterInstant.testing(receivedAt.addingTimeInterval(1))
        #expect(agent.dependencyAllows(.qemuPlacement, at: instant))
        #expect(agent.supportedHypervisors(at: instant).contains(.qemu))
    }

    @Test("A first degraded sample remains eligible for hysteresis")
    func degradedHysteresis() {
        let now = Date()
        let agent = makeAgent(
            observations: [
                observation(.libvirt, capability: .qemuPlacement, state: .degraded, checkedAt: now)
            ], receivedAt: now)
        #expect(agent.supportedHypervisors(at: .testing(now)).contains(.qemu))
    }

    @Test("Supervisor metadata does not override healthy external SPIRE")
    func externallyManagedSPIREGating() {
        let now = Date()
        let spire = NodeDependencyObservation(
            id: .spire,
            role: .identity,
            desiredState: .required,
            ownership: .observeOnly,
            supervisorState: .inactive,
            compatibility: .compatible,
            functionalState: .healthy,
            checkedAt: now,
            affectedCapabilities: [.workloadIdentity])
        let agent = makeAgent(observations: [spire], receivedAt: now)

        #expect(agent.dependencyAllows(.workloadIdentity, at: .testing(now)))
    }

    @Test("Repeated healthy dependency observations keep placement available")
    func repeatedHealthyObservationsKeepPlacementAvailable() throws {
        var logger = Logger(label: "test.dependency-health-placement")
        logger.logLevel = .critical
        let scheduler = SchedulerService(logger: logger)
        let requirements = VMPlacementRequirements(
            cpu: 2, memory: 2_048, disk: 20_000,
            hypervisorType: .qemu,
            requiresInterVMNetworking: true)

        for iteration in 0..<150 {
            let now = Date()
            let agent = makeAgent(
                observations: [
                    observation(
                        .libvirt, capability: .qemuPlacement,
                        state: .healthy, checkedAt: now),
                    observation(
                        .ovnOvs, capability: .overlayNetworking,
                        state: .healthy, checkedAt: now),
                ],
                receivedAt: now)
            let candidate = SchedulableAgent(
                id: "node-1", name: agent.name,
                totalCPU: agent.totalCPU, availableCPU: agent.availableCPU,
                totalMemory: agent.totalMemory, availableMemory: agent.availableMemory,
                totalDisk: agent.totalDisk, availableDisk: agent.availableDisk,
                status: agent.status, runningVMCount: 0,
                supportedHypervisors: agent.supportedHypervisors(at: .testing(now)),
                supportsInterVMNetworking: agent.supportsInterVMNetworking(at: .testing(now)),
                siteID: agent.$site.id)

            try #require(
                candidate.supportedHypervisors.contains(.qemu),
                "QEMU placement became unavailable after observation \(iteration + 1)")
            try #require(
                candidate.supportsInterVMNetworking,
                "OVN placement became unavailable after observation \(iteration + 1)")
            #expect(
                try scheduler.selectAgent(
                    requirements: requirements, from: [candidate], vmName: "stress-vm")
                    == "node-1")
        }
    }

    @Test("Re-registration clears availability only for removed dependencies")
    func removedDependencyMetrics() throws {
        let now = Date()
        let libvirt = observation(
            .libvirt, capability: .qemuPlacement, state: .healthy, checkedAt: now)
        let networking = observation(
            .ovnOvs, capability: .overlayNetworking, state: .healthy, checkedAt: now)
        let metrics = TestMetrics()

        Telemetry.recordDependency(
            agentName: "node-1", observation: libvirt, receivedAt: now,
            at: .testing(now), factory: metrics)
        Telemetry.recordDependency(
            agentName: "node-1", observation: networking, receivedAt: now,
            at: .testing(now), factory: metrics)
        let libvirtAvailability = try metrics.expectGauge(
            "strato_agent_dependency_available",
            [("agent", "node-1"), ("dependency", NodeDependencyID.libvirt.protocolValue)])
        let networkingAvailability = try metrics.expectGauge(
            "strato_agent_dependency_available",
            [("agent", "node-1"), ("dependency", NodeDependencyID.ovnOvs.protocolValue)])

        Telemetry.recordRemovedDependenciesUnavailable(
            agentName: "node-1",
            previousObservations: [libvirt, networking],
            currentObservations: [libvirt],
            factory: metrics)

        #expect(libvirtAvailability.lastValue == 1)
        #expect(networkingAvailability.lastValue == 0)
    }

    @Test("Dependency availability metrics use the cluster clock")
    func dependencyMetricsUseClusterClock() throws {
        let instant = ClusterInstant.testing(Date(timeIntervalSince1970: 1_000))
        let dependency = observation(
            .libvirt, capability: .qemuPlacement, state: .healthy, checkedAt: instant.date)
        let metrics = TestMetrics()

        Telemetry.recordDependency(
            agentName: "clock-node",
            observation: dependency,
            receivedAt: instant.date,
            at: instant,
            factory: metrics)

        let availability = try metrics.expectGauge(
            "strato_agent_dependency_available",
            [("agent", "clock-node"), ("dependency", NodeDependencyID.libvirt.protocolValue)])
        #expect(availability.lastValue == 1)
    }

    @Test("KSM transition fences QEMU, Firecracker, and snapshot placement")
    func memoryProfileFence() {
        let now = Date()
        let agent = makeAgent(
            observations: [
                observation(.libvirt, capability: .qemuPlacement, state: .healthy, checkedAt: now),
                observation(.hostMemoryProfile, capability: .qemuPlacement, state: .unhealthy, checkedAt: now),
            ], receivedAt: now)
        let instant = ClusterInstant.testing(now)
        #expect(agent.supportedHypervisors(at: instant).isEmpty)
        #expect(!agent.supportsSnapshotArtifact(.sandboxSnapshot, at: instant))
        #expect(!agent.hostMemoryProfileAllowsPlacement(at: instant))
    }

    // MARK: - Host runtime health (STR-343)

    private var libvirtHealthy: NodeDependencyObservation {
        observation(.libvirt, capability: .qemuPlacement, state: .healthy, checkedAt: Date())
    }

    @Test("A Firecracker failure withdraws Firecracker and sandbox placement and leaves QEMU in place")
    func firecrackerFailureIsScoped() {
        let now = Date()
        let agent = makeAgent(
            observations: [
                libvirtHealthy,
                hostRuntime(.firecracker, [.firecrackerPlacement, .sandboxPlacement], .unhealthy, now),
            ], receivedAt: now)
        let instant = ClusterInstant.testing(now)
        #expect(agent.supportedHypervisors(at: instant) == [.qemu])
        #expect(!agent.effectiveSandboxCapable(at: instant))
        #expect(!agent.supportsSnapshotArtifact(.sandboxSnapshot, at: instant))
        #expect(!agent.workingUpdateCapabilities(at: instant).contains("sandbox"))
        // The raw registration fact is untouched; only placement is withdrawn.
        #expect(agent.sandboxCapable)
    }

    @Test("A missing sandbox guest image withdraws only sandbox placement")
    func guestImageFailureIsScoped() {
        let now = Date()
        let agent = makeAgent(
            observations: [
                libvirtHealthy,
                hostRuntime(.firecracker, [.firecrackerPlacement, .sandboxPlacement], .healthy, now),
                hostRuntime(.sandboxGuestImage, [.sandboxPlacement], .unhealthy, now),
            ], receivedAt: now)
        let instant = ClusterInstant.testing(now)
        #expect(Set(agent.supportedHypervisors(at: instant)) == [.qemu, .firecracker])
        #expect(!agent.effectiveSandboxCapable(at: instant))
    }

    @Test("qemu-img loss withdraws QEMU placement only")
    func qemuImgFailureIsScoped() {
        let now = Date()
        let agent = makeAgent(
            observations: [
                libvirtHealthy,
                hostRuntime(.qemuImg, [.qemuPlacement], .unhealthy, now),
            ], receivedAt: now)
        let instant = ClusterInstant.testing(now)
        #expect(agent.supportedHypervisors(at: instant) == [.firecracker])
        #expect(agent.effectiveSandboxCapable(at: instant))
    }

    @Test("Lost host storage withdraws every placement backend, and recovery restores them")
    func hostStorageWithdrawsAllAndRecovers() {
        let now = Date()
        let lost = makeAgent(
            observations: [
                libvirtHealthy,
                hostRuntime(.hostStorage, [.qemuPlacement, .firecrackerPlacement, .sandboxPlacement], .unhealthy, now),
            ], receivedAt: now)
        let instant = ClusterInstant.testing(now)
        #expect(lost.supportedHypervisors(at: instant).isEmpty)
        #expect(!lost.effectiveSandboxCapable(at: instant))
        #expect(!lost.supportsSnapshotArtifact(.volumeSnapshot, at: instant))

        let recovered = makeAgent(
            observations: [
                libvirtHealthy,
                hostRuntime(.hostStorage, [.qemuPlacement, .firecrackerPlacement, .sandboxPlacement], .healthy, now),
            ], receivedAt: now)
        #expect(Set(recovered.supportedHypervisors(at: instant)) == [.qemu, .firecracker])
        #expect(recovered.effectiveSandboxCapable(at: instant))
    }

    @Test("Stale host-runtime reports fail closed; an agent that never reports them keeps its registered capabilities")
    func hostRuntimeStaleAndAbsent() {
        let receivedAt = Date(timeIntervalSince1970: 50_000)
        let reporting = makeAgent(
            observations: [
                observation(.libvirt, capability: .qemuPlacement, state: .healthy, checkedAt: receivedAt),
                hostRuntime(.firecracker, [.firecrackerPlacement, .sandboxPlacement], .healthy, receivedAt),
            ], receivedAt: receivedAt)
        let fresh = ClusterInstant.testing(receivedAt.addingTimeInterval(59))
        #expect(Set(reporting.supportedHypervisors(at: fresh)) == [.qemu, .firecracker])
        #expect(reporting.effectiveSandboxCapable(at: fresh))
        let stale = ClusterInstant.testing(receivedAt.addingTimeInterval(61))
        #expect(reporting.supportedHypervisors(at: stale).isEmpty)
        #expect(!reporting.effectiveSandboxCapable(at: stale))

        // An agent that predates STR-343 (or a control plane it did not
        // negotiate the capability with) reports only libvirt. Firecracker
        // and sandbox placement stay with its registration-time probe.
        let legacy = makeAgent(
            observations: [
                observation(.libvirt, capability: .qemuPlacement, state: .healthy, checkedAt: receivedAt)
            ], receivedAt: receivedAt)
        #expect(Set(legacy.supportedHypervisors(at: fresh)) == [.qemu, .firecracker])
        #expect(legacy.effectiveSandboxCapable(at: fresh))
        #expect(legacy.supportedHypervisors(at: stale) == [.firecracker])
        #expect(legacy.effectiveSandboxCapable(at: stale))
    }

    @Test("The agents API reports sandbox capability as placement sees it")
    func apiReportsEffectiveSandboxCapability() throws {
        let now = Date()
        let agent = makeAgent(
            observations: [
                libvirtHealthy,
                hostRuntime(.sandboxGuestImage, [.sandboxPlacement], .unhealthy, now),
            ], receivedAt: now)
        agent.id = UUID()
        #expect(try !AgentResponse(from: agent, targetVersion: nil, at: .testing(now)).sandboxCapable)
    }

    private func hostRuntime(
        _ id: NodeDependencyID, _ capabilities: [NodeCapability],
        _ state: NodeDependencyFunctionalState, _ checkedAt: Date
    ) -> NodeDependencyObservation {
        NodeDependencyObservation(
            id: id,
            role: id == .firecracker || id == .sandboxGuestImage ? .compute : .storage,
            desiredState: .required,
            ownership: .observeOnly,
            supervisorState: .notApplicable,
            compatibility: .compatible,
            functionalState: state,
            checkedAt: checkedAt,
            reason: state == .unhealthy ? .init(code: .functionalProbeFailed, message: "test failure") : nil,
            consecutiveFailures: state == .unhealthy ? 2 : 0,
            affectedCapabilities: capabilities)
    }

    private func makeAgent(
        observations: [NodeDependencyObservation],
        receivedAt: Date = Date()
    ) -> Agent {
        Agent(
            name: "node-1", hostname: "node-1", version: "test", siteID: UUID(), status: .online,
            resources: AgentResources(
                totalCPU: 8, availableCPU: 8,
                totalMemory: 16_000 * 1024 * 1024, availableMemory: 16_000 * 1024 * 1024,
                totalDisk: 100_000, availableDisk: 100_000),
            hypervisors: [
                HypervisorSupport(
                    type: .qemu, available: true, accelerated: true),
                HypervisorSupport(
                    type: .firecracker, available: true, accelerated: true),
            ],
            networkCapability: .overlay,
            sandboxCapable: true,
            sandboxNetworkingCapable: true,
            resolverCapable: true,
            dependencyObservations: observations,
            dependencyObservationsReceivedAt: receivedAt)
    }

    private func observation(
        _ id: NodeDependencyID,
        capability: NodeCapability,
        state: NodeDependencyFunctionalState,
        checkedAt: Date
    ) -> NodeDependencyObservation {
        NodeDependencyObservation(
            id: id,
            role: id == .libvirt ? .compute : .networking,
            desiredState: .required,
            ownership: .observeOnly,
            supervisorState: .active,
            compatibility: .compatible,
            functionalState: state,
            checkedAt: checkedAt,
            lastHealthyAt: state == .unhealthy ? nil : checkedAt,
            reason: state == .unhealthy
                ? .init(code: .functionalProbeFailed, message: "test failure") : nil,
            consecutiveFailures: state == .unhealthy ? 2 : 0,
            affectedCapabilities: [capability])
    }
}
