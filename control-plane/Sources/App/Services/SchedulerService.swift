import Foundation
import Vapor
import Fluent
import NIOConcurrencyHelpers
import StratoShared
import Tracing

/// Scheduling strategy for VM placement
enum SchedulingStrategy: String, Codable, Sendable {
    /// Pack VMs onto agents with least remaining capacity (bin-packing)
    case bestFit = "best_fit"

    /// Spread VMs across agents with most available resources (load balancing)
    case leastLoaded = "least_loaded"

    /// Distribute VMs evenly in round-robin fashion
    case roundRobin = "round_robin"

    /// Random selection from available agents
    case random = "random"
}

/// Represents an agent with its current resource availability
struct SchedulableAgent: Sendable {
    let id: String
    let name: String
    let totalCPU: Int
    let availableCPU: Int
    let availableCPUMicroUnits: Int64
    let totalMemory: Int64
    let availableMemory: Int64
    let totalDisk: Int64
    let availableDisk: Int64
    let physicalFreeDisk: Int64
    let qemuOverheadBytes: Int64
    let memoryAccounting: HostMemoryAccounting?
    let status: AgentStatus
    /// Hypervisor backends this agent can actually run, from its structured registration report.
    let supportedHypervisors: [HypervisorType]
    let hypervisors: [HypervisorSupport]
    /// Host CPU architecture; nil for agents that predate architecture reporting
    let architecture: CPUArchitecture?
    /// Whether the agent's networking backend supports VM-to-VM traffic
    /// (OVN/OVS). User-mode (SLIRP) agents cannot satisfy inter-VM networking.
    let supportsInterVMNetworking: Bool
    /// Whether the agent initialized its guest-facing metadata listener
    /// supervisor. Overlay networking alone does not imply this capability.
    let supportsMetadataService: Bool
    let siteID: UUID
    /// Whether this agent can run sandbox workloads (issue #415): it
    /// advertised the sandbox runtime at registration.
    let supportsSandboxWorkloads: Bool
    /// Whether this agent can realize a **sandbox NIC** (STR-103): it
    /// advertised OVN, the jailer barrier, and a guest image that configures
    /// the interface. Strictly stronger than `supportsSandboxWorkloads` — a
    /// host with only that runs network-free sandboxes and nothing else.
    let supportsSandboxNetworking: Bool
    /// Whether this agent can give a guest an emulated TPM 2.0 (issue #565):
    /// it advertised swtpm at registration.
    let supportsVTPM: Bool
    /// Whether this agent's QEMU backend can attach a host-backed
    /// virtio-vsock device for the Strato guest agent.
    let supportsVsock: Bool
    /// Whether this agent installs Strato's identity daemon in a VM that asks
    /// for it (STR-172). An agent that doesn't would start the VM without it.
    let supportsVMGuestIdentity: Bool
    /// Whether this agent gives a sandbox the root disk size it asks for.
    let supportsSandboxDiskSize: Bool
    /// What the host reported about burstable limits and pressure. Nil refuses
    /// burstable work and changes nothing for guaranteed work.
    let burstableEvidence: BurstableHostEvidence?

    init(
        id: String,
        name: String,
        totalCPU: Int,
        availableCPU: Int,
        totalMemory: Int64,
        availableMemory: Int64,
        totalDisk: Int64,
        availableDisk: Int64,
        physicalFreeDisk: Int64? = nil,
        qemuOverheadBytes: Int64 = WorkloadMemoryReservation.defaultQEMUOverheadBytes,
        memoryAccounting: HostMemoryAccounting? = nil,
        status: AgentStatus,
        supportedHypervisors: [HypervisorType] = [.qemu],
        hypervisors: [HypervisorSupport] = [],
        architecture: CPUArchitecture? = nil,
        supportsInterVMNetworking: Bool = false,
        supportsMetadataService: Bool = false,
        siteID: UUID,
        supportsSandboxWorkloads: Bool = false,
        supportsSandboxNetworking: Bool = false,
        supportsVTPM: Bool = false,
        supportsVsock: Bool = false,
        supportsVMGuestIdentity: Bool = false,
        supportsSandboxDiskSize: Bool = false,
        burstableEvidence: BurstableHostEvidence? = nil,
        availableCPUMicroUnits: Int64? = nil
    ) {
        self.id = id
        self.name = name
        self.totalCPU = totalCPU
        self.availableCPUMicroUnits = max(
            0, availableCPUMicroUnits ?? WorkloadResourceClassPolicy.guaranteed.cpuMicroUnits(cpus: availableCPU))
        self.availableCPU = availableCPU
        self.totalMemory = totalMemory
        self.availableMemory = availableMemory
        self.totalDisk = totalDisk
        self.availableDisk = availableDisk
        self.physicalFreeDisk = physicalFreeDisk ?? availableDisk
        self.qemuOverheadBytes = qemuOverheadBytes
        self.memoryAccounting = memoryAccounting
        self.status = status
        self.supportedHypervisors = supportedHypervisors
        self.hypervisors = hypervisors
        self.architecture = architecture
        self.supportsInterVMNetworking = supportsInterVMNetworking
        self.supportsMetadataService = supportsMetadataService
        self.siteID = siteID
        self.supportsSandboxWorkloads = supportsSandboxWorkloads
        self.supportsSandboxNetworking = supportsSandboxNetworking
        self.supportsVTPM = supportsVTPM
        self.supportsVsock = supportsVsock
        self.supportsVMGuestIdentity = supportsVMGuestIdentity
        self.supportsSandboxDiskSize = supportsSandboxDiskSize
        self.burstableEvidence = burstableEvidence
    }

    /// Calculate resource utilization percentage (0.0 to 1.0)
    var cpuUtilization: Double {
        guard totalCPU > 0 else { return 0.0 }
        return Double(totalCPU - availableCPU) / Double(totalCPU)
    }

    var memoryUtilization: Double {
        guard totalMemory > 0 else { return 0.0 }
        return Double(totalMemory - availableMemory) / Double(totalMemory)
    }

    var diskUtilization: Double {
        guard totalDisk > 0 else { return 0.0 }
        return Double(totalDisk - availableDisk) / Double(totalDisk)
    }

    /// Combined utilization score (weighted average)
    var overallUtilization: Double {
        return (cpuUtilization * 0.4) + (memoryUtilization * 0.4) + (diskUtilization * 0.2)
    }

    /// Remaining capacity score (lower means less capacity)
    var remainingCapacity: Int64 {
        // Normalize to common scale and sum
        let cpuScore = Int64(availableCPU) * 1000
        let memoryScore = availableMemory / (1024 * 1024)  // MB
        let diskScore = availableDisk / (1024 * 1024 * 1024)  // GiB
        return cpuScore + memoryScore + diskScore
    }

    /// A copy of this agent with `reserved` subtracted from its available
    /// resources (floored at zero). Used to make selection see capacity net of
    /// placements that are in flight but not yet reflected in the agent's own
    /// resource reports.
    func subtractingReservations(_ reserved: ReservationAmounts) -> SchedulableAgent {
        let remainingCPU =
            reserved.cpuMicroUnits >= availableCPUMicroUnits ? 0 : availableCPUMicroUnits - reserved.cpuMicroUnits
        return SchedulableAgent(
            id: id,
            name: name,
            totalCPU: totalCPU,
            availableCPU: Int(remainingCPU / 1_000_000),
            totalMemory: totalMemory,
            availableMemory: max(0, availableMemory - reserved.memory),
            totalDisk: totalDisk,
            availableDisk: max(0, availableDisk - reserved.disk),
            physicalFreeDisk: physicalFreeDisk,
            qemuOverheadBytes: qemuOverheadBytes,
            memoryAccounting: memoryAccounting,
            status: status,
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
            burstableEvidence: burstableEvidence,
            availableCPUMicroUnits: remainingCPU
        )
    }
}

/// VM placement requirements for scheduling: hard constraints (hypervisor
/// backend, architecture, network capability) plus resource needs.
struct VMPlacementRequirements: Sendable, Equatable {
    let resourceClass: WorkloadResourceClassSnapshot?
    /// What a burstable workload that already runs was admitted with. Growth is
    /// priced by the class as it was at the time, so the current policy cannot
    /// reproduce it, and the host it moves to reserves exactly this. Nil for
    /// everything else, which is priced anew.
    let admittedReservation: WorkloadAdmittedReservation?
    var effectiveCPU: Int64 {
        admittedReservation?.cpuMicroUnits ?? (resourceClass?.policy ?? .guaranteed).cpuMicroUnits(cpus: cpu)
    }
    let cpu: Int
    let memory: Int64
    let maxMemory: Int64

    func memoryReservation(on agent: SchedulableAgent) -> WorkloadMemoryReservation {
        if requiresSandboxRuntime { return WorkloadMemoryReservation.sandbox(memoryBytes: memory) }
        return WorkloadMemoryReservation.vm(
            memoryBytes: memory, maxMemoryBytes: maxMemory,
            hypervisorType: hypervisorType, architecture: architecture ?? agent.architecture ?? .current,
            qemuOverheadBytes: agent.qemuOverheadBytes)
    }

    /// What the workload takes from the host once its class has been applied.
    func effectiveReservation(on agent: SchedulableAgent) -> WorkloadMemoryReservation {
        if let admittedReservation {
            return WorkloadMemoryReservation(
                guestBytes: admittedReservation.discountedGuestBytes,
                backendOverheadBytes: admittedReservation.backendOverheadBytes)
        }
        return (resourceClass?.policy ?? .guaranteed).memoryReservation(memoryReservation(on: agent))
    }

    func effectiveMemory(on agent: SchedulableAgent) -> Int64 { effectiveReservation(on: agent).effectiveBytes }

    /// What the workload takes from every host at least, without the overhead
    /// that depends on the host.
    var minimumMemory: Int64 {
        if let admittedReservation { return admittedReservation.discountedGuestBytes }
        return (resourceClass?.policy ?? .guaranteed).memoryReservation(
            WorkloadMemoryReservation(guestBytes: memory, backendOverheadBytes: 0)
        ).guestBytes
    }

    let disk: Int64
    /// Hypervisor backend the VM must run under. Hard constraint — agents
    /// that don't support it are never eligible.
    let hypervisorType: HypervisorType
    /// Guest CPU architecture, when known. KVM/HVF acceleration is same-arch
    /// only, so when set, only agents with a matching (known) host
    /// architecture are eligible. Nil means unconstrained (no image
    /// architecture metadata yet).
    let architecture: CPUArchitecture?
    /// Whether the VM needs VM-to-VM networking, which user-mode (SLIRP)
    /// agents cannot provide.
    let requiresInterVMNetworking: Bool
    /// Whether the VM's first-boot seed must fetch from the guest-facing
    /// metadata service. Independent from the overlay-networking requirement.
    let requiresMetadataService: Bool
    /// Site the VM must place into, when one of its networks is pinned to a
    /// site. Linux workloads also need that site's OVN fabric; native Apple
    /// NAT uses the site as a locality constraint without overlay guarantees.
    /// Hard constraint; nil means unconstrained.
    let siteID: UUID?
    /// Whether the workload is a sandbox, which only agents advertising the
    /// sandbox runtime can run (issue #415). Hard constraint — hypervisor
    /// support alone is not enough, since a Firecracker-capable agent may
    /// lack the runtime or the guest base image.
    let requiresSandboxRuntime: Bool
    /// Whether the sandbox has a NIC, which only agents advertising sandbox
    /// networking can realize (STR-103). Hard constraint, and refusal is the
    /// deliberate choice over the alternative: an agent without it boots the
    /// sandbox with no interface at all while the API keeps reporting the
    /// address IPAM allocated, and a workload that is silently unreachable is
    /// worse than one that never started.
    let requiresSandboxNetworking: Bool
    /// Whether the sandbox asks for a root disk size. Hard constraint: an older
    /// agent ignores it, and the sandbox would have a small disk for good.
    let requiresSandboxDiskSize: Bool
    /// Whether the VM asks for an emulated TPM 2.0 (issue #565). Hard
    /// constraint: only agents with swtpm can realize one, and a guest that
    /// silently loses its TPM fails Windows setup with nothing in the API
    /// explaining why.
    let requiresVTPM: Bool
    /// Whether the VM enables one of Strato's guest daemons and therefore
    /// requires a host-backed virtio-vsock device. Hard constraint: without it
    /// the VM cannot start.
    let requiresVsock: Bool
    /// Whether the VM enables Strato's identity daemon (STR-172). Hard
    /// constraint: an older agent ignores the setting, and the VM would run
    /// without an identity for good.
    let requiresVMGuestIdentity: Bool
    /// The CPU the guest must see (STR-413). Hard constraint: `host` is met by
    /// every host, anything else only by one that reports the type.
    let cpuType: VMCPUType
    init(
        cpu: Int,
        memory: Int64,
        maxMemory: Int64? = nil,
        disk: Int64,
        hypervisorType: HypervisorType = .qemu,
        architecture: CPUArchitecture? = nil,
        requiresInterVMNetworking: Bool = false,
        requiresMetadataService: Bool = false,
        siteID: UUID? = nil,
        requiresSandboxRuntime: Bool = false,
        requiresSandboxNetworking: Bool = false,
        requiresSandboxDiskSize: Bool = false,
        requiresVTPM: Bool = false,
        requiresVsock: Bool = false,
        requiresVMGuestIdentity: Bool = false,
        cpuType: VMCPUType = .host,
        resourceClass: WorkloadResourceClassSnapshot? = nil,
        admittedReservation: WorkloadAdmittedReservation? = nil
    ) {
        self.resourceClass = resourceClass
        self.admittedReservation = resourceClass?.policy.kind == .burstable ? admittedReservation : nil
        self.cpu = cpu
        self.memory = memory
        self.maxMemory = maxMemory ?? memory
        self.disk = disk
        self.hypervisorType = hypervisorType
        self.architecture = architecture
        self.requiresInterVMNetworking = requiresInterVMNetworking
        self.requiresMetadataService = requiresMetadataService
        self.siteID = siteID
        self.requiresSandboxRuntime = requiresSandboxRuntime
        self.requiresSandboxNetworking = requiresSandboxNetworking
        self.requiresSandboxDiskSize = requiresSandboxDiskSize
        self.requiresVTPM = requiresVTPM
        self.requiresVsock = requiresVsock
        self.requiresVMGuestIdentity = requiresVMGuestIdentity
        self.cpuType = cpuType
    }
}

/// Scheduler service errors
enum SchedulerError: Error, CustomStringConvertible, Sendable {
    case resourceClassAdmissionRefused(String)
    case noAvailableAgents
    case unsupportedHypervisor(required: HypervisorType, onlineAgents: Int, agentsWithoutHypervisors: Int)
    case noUsableHypervisors(onlineAgents: Int)
    case architectureMismatch(required: CPUArchitecture)
    case networkCapabilityUnsatisfied
    case metadataServiceUnsatisfied(eligibleAgents: Int)
    case sandboxRuntimeUnsatisfied(eligibleAgents: Int)
    case sandboxNetworkingUnsatisfied(eligibleAgents: Int)
    case sandboxDiskSizeUnsatisfied(eligibleAgents: Int)
    case vtpmUnsatisfied(eligibleAgents: Int)
    case vsockUnsatisfied(eligibleAgents: Int)
    case vmGuestIdentityUnsatisfied(eligibleAgents: Int)
    case cpuTypeUnsatisfied(required: VMCPUType, hosts: [SchedulableAgent])
    case siteUnsatisfied(requiredSiteID: UUID)
    case insufficientResources(required: VMPlacementRequirements, available: [SchedulableAgent])

    var description: String {
        switch self {
        case .resourceClassAdmissionRefused(let reason): return reason
        case .noAvailableAgents:
            return "No online agent that takes new work serves this project. Agents only take workloads from the "
                + "organization or folder they are enrolled for, and none while they are cordoned"
        case .unsupportedHypervisor(let required, let onlineAgents, let agentsWithoutHypervisors):
            var message =
                "No online agent supports the \(required.displayName) hypervisor (\(onlineAgents) online agent(s) checked)"
            if agentsWithoutHypervisors > 0 {
                message +=
                    "; \(agentsWithoutHypervisors) of them advertise no usable hypervisor backend at all — check their configured binary paths"
            }
            return message
        case .noUsableHypervisors(let onlineAgents):
            return
                "All \(onlineAgents) online agent(s) advertise no usable hypervisor backend — check each agent's QEMU/Firecracker binary path configuration and its logs"
        case .architectureMismatch(let required):
            return
                "No eligible agent has a \(required.displayName) host architecture (required for hardware-accelerated guests)"
        case .networkCapabilityUnsatisfied:
            return "No eligible agent supports VM-to-VM networking required by this VM"
        case .metadataServiceUnsatisfied(let eligibleAgents):
            return
                "No eligible agent advertises the instance metadata service "
                + "(\(eligibleAgents) OVN-capable agent(s) checked) — enable `metadata_service`, "
                + "satisfy its host prerequisites, and let the agent re-register"
        case .sandboxRuntimeUnsatisfied(let eligibleAgents):
            return
                "No eligible agent advertises the sandbox runtime (\(eligibleAgents) Firecracker-capable agent(s) checked) — each needs a working Firecracker/KVM setup and the sandbox guest base image installed"
        case .sandboxNetworkingUnsatisfied(let eligibleAgents):
            return
                "No eligible agent can give a sandbox a NIC (\(eligibleAgents) sandbox-capable agent(s) checked) "
                + "— each needs `network_mode = \"ovn\"` with a connected OVN/OVS, "
                + "`sandbox_jailer_mode = \"required\"` satisfied, and a sandbox guest image new enough to "
                + "configure its interface; create the sandbox without a network to place it anyway"
        case .sandboxDiskSizeUnsatisfied(let eligibleAgents):
            return
                "No eligible agent can give a sandbox a chosen disk size (\(eligibleAgents) agent(s) checked) — "
                + "update the agents, or create a new sandbox without `disk`"
        case .vtpmUnsatisfied(let eligibleAgents):
            return
                "No eligible agent can provide a TPM 2.0 (\(eligibleAgents) agent(s) checked) — install swtpm on a "
                + "hypervisor node (Debian/Ubuntu: `apt install swtpm swtpm-tools`), restart libvirtd there "
                + "(it caches host capabilities, so installing the package alone changes nothing), and let its "
                + "agent re-register"
        case .vsockUnsatisfied(let eligibleAgents):
            return
                "No eligible QEMU agent can provide virtio-vsock (\(eligibleAgents) agent(s) checked) — load the "
                + "vhost_vsock kernel module, ensure /dev/vhost-vsock exists, and let the agent re-register"
        case .vmGuestIdentityUnsatisfied(let eligibleAgents):
            return
                "No eligible agent can install the identity daemon in a VM (\(eligibleAgents) agent(s) checked) — "
                + "update the agents, or create the VM without `guestIdentityEnabled`"
        case .cpuTypeUnsatisfied(let required, let hosts):
            let offers = hosts.map(\.hypervisors.offeredCPUTypes)
            let outdated = offers.count { $0 == nil }
            let types = Set(offers.compactMap(\.self).joined()).sorted()
            return
                "No eligible host can run the CPU type '\(required.rawValue)' (\(hosts.count) checked). "
                + "They offer: \((["host"] + types).joined(separator: ", "))"
                + (outdated > 0 ? ". \(outdated) of them must update the agent to offer more than 'host'" : "")
        case .siteUnsatisfied(let requiredSiteID):
            return
                "No online agent belongs to site \(requiredSiteID) required by the VM's network pinning"
        case .insufficientResources(let required, let available):
            let kind = required.resourceClass?.policy.kind.protocolValue ?? "guaranteed"
            let summary = "No agent has sufficient resources. Resource class=\(kind)."
            return Self.describeShortfalls(summary, required: required, available: available)
        }
    }

    /// Group matching failures so a fleet of full hosts pays for the explanation once.
    /// Keep whole host names and quantities together in the persisted workload error.
    private static func describeShortfalls(
        _ summary: String, required: VMPlacementRequirements, available: [SchedulableAgent]
    ) -> String {
        var groups: [String: [String]] = [:]
        for agent in available {
            var missing: [String] = []
            if agent.availableCPUMicroUnits < required.effectiveCPU {
                let free = Decimal(agent.availableCPUMicroUnits) / 1_000_000
                let needed = Decimal(required.effectiveCPU) / 1_000_000
                missing.append("CPU \(free) vCPU free, needs \(needed) vCPU")
            }
            let memory = required.effectiveMemory(on: agent)
            if agent.availableMemory < memory {
                missing.append("memory " + byteShortfall(free: agent.availableMemory, needed: memory))
            }
            if agent.availableDisk < required.disk {
                missing.append("disk " + byteShortfall(free: agent.availableDisk, needed: required.disk))
            }
            if !missing.isEmpty {
                groups[missing.joined(separator: ", "), default: []].append(agent.name)
            }
        }

        var message = summary
        var omitted = 0
        let budget = 2048 - "; \(Int.max) more hosts".utf8.count
        for (reason, hosts) in groups.sorted(by: { $0.key < $1.key }) {
            var names: [String] = []
            var remaining = budget - message.utf8.count - reason.utf8.count - 4
            for host in hosts.sorted() {
                let cost = host.utf8.count + (names.isEmpty ? 0 : 2)
                guard cost <= remaining else {
                    omitted += 1
                    continue
                }
                names.append(host)
                remaining -= cost
            }
            if !names.isEmpty {
                message += (message == summary ? " " : "; ") + names.joined(separator: ", ") + ": " + reason
            }
        }
        if omitted > 0 { message += "; \(omitted) more hosts" }
        return message
    }

    private static func byteShortfall(free: Int64, needed: Int64) -> String {
        let available = free.formattedByteSize
        let required = needed.formattedByteSize
        // Rounding must not make a near miss look like an exact fit.
        if available == required { return "\(free) B free, needs \(needed) B" }
        return "\(available) free, needs \(required)"
    }
}

/// Service responsible for scheduling VM placement decisions
final class SchedulerService: Sendable {
    private let logger: Logger
    let defaultStrategy: SchedulingStrategy
    private let roundRobinCounter: NIOLockedValueBox<Int>

    init(logger: Logger, defaultStrategy: SchedulingStrategy = .leastLoaded) {
        self.logger = logger
        self.defaultStrategy = defaultStrategy
        self.roundRobinCounter = NIOLockedValueBox(0)
    }

    /// Select an agent for VM placement using the configured strategy
    /// - Parameters:
    ///   - vm: The VM to schedule
    ///   - agents: List of available agents with current resource info
    ///   - strategy: Optional strategy override (defaults to service default)
    /// - Returns: The ID of the selected agent
    /// - Throws: SchedulerError if no suitable agent is found
    func selectAgent(
        for vm: VM,
        from agents: [SchedulableAgent],
        strategy: SchedulingStrategy? = nil
    ) throws -> String {
        return try selectAgent(
            requirements: Self.placementRequirements(for: vm), from: agents, strategy: strategy, vmName: vm.name)
    }

    /// The placement requirements a VM implies.
    ///
    /// Guest architecture comes from the VM's source image (KVM/HVF are
    /// same-arch only). When no image architecture is available it stays nil
    /// (unconstrained) — the arch hard constraint only engages once the image
    /// carries architecture metadata.
    ///
    /// A plain NIC remains satisfiable by user-mode/SLIRP agents (outbound
    /// NAT), so NIC presence alone does not require overlay networking. An
    /// IMDS-backed NoCloud seed is different: the guest fetches its user data
    /// from the per-VM metadata localport, which only an OVN-backed agent can
    /// realize. That bootstrap choice therefore imposes the hard network
    /// capability requirement. It also requires the independent metadata
    /// listener capability because an OVN host can disable that service or
    /// fail one of its startup prerequisites.
    ///
    /// `keepingAdmission` is for a VM that moves: it takes along what it was
    /// admitted with instead of being priced anew.
    static func placementRequirements(
        for vm: VM, architecture: CPUArchitecture? = nil, siteID: UUID? = nil,
        diskBytes: Int64? = nil, keepingAdmission: Bool = false
    ) -> VMPlacementRequirements {
        VMPlacementRequirements(
            cpu: vm.cpu,
            memory: vm.memory,
            maxMemory: vm.maxMemory,
            disk: diskBytes ?? vm.disk,
            hypervisorType: vm.hypervisorType,
            architecture: architecture,
            requiresInterVMNetworking: vm.metadataSource == .imds,
            requiresMetadataService: vm.metadataSource == .imds,
            siteID: siteID,
            requiresVTPM: vm.tpmEnabled,
            requiresVsock: vm.guestAgentEnabled || vm.guestIdentityEnabled,
            requiresVMGuestIdentity: vm.guestIdentityEnabled,
            cpuType: vm.cpuType,
            resourceClass: vm.resourceClass,
            admittedReservation: keepingAdmission ? vm.admittedReservation : nil
        )
    }

    /// Select an agent and atomically reserve the VM's resources on it.
    ///
    /// This closes the read-decide-write placement race (issue #258): plain
    /// `selectAgent` decides on resource numbers that may already be claimed
    /// by a concurrent placement the agent's resource reports don't reflect
    /// yet. Here, hard constraints first narrow the fleet; each attempt then
    /// subtracts a batched read of the coordination store's active reservations
    /// from eligible agents before selection and atomically reserves the
    /// candidate's capacity. If the reservation loses a race (another placement
    /// consumed the capacity between the read and the reserve), selection
    /// re-runs with fresh reservation data — the now-full agent drops out in
    /// the resource filter — until placement succeeds or no agent fits.
    ///
    /// Placement drops this key after committing its durable charge or
    /// rolling back. A migration keeps its key until the move settles.
    func selectAndReserveAgent(
        requirements: VMPlacementRequirements,
        vmId: String,
        from agents: [SchedulableAgent],
        coordination: CoordinationService,
        strategy: SchedulingStrategy? = nil,
        vmName: String = "unnamed",
        reservationTTLSeconds: Int = CoordinationService.reservationTTLSeconds
    ) async throws -> SchedulableAgent {
        guard
            let selected = try await reserveAgent(
                requirements: requirements, vmId: vmId, from: agents, unread: nil, coordination: coordination,
                strategy: strategy, vmName: vmName, reservationTTLSeconds: reservationTTLSeconds)
        else { throw SchedulerError.noAvailableAgents }
        return selected
    }

    /// Hosts that a placement has not read yet.
    struct UnreadHosts: Sendable {
        /// The load of the least loaded of them. Infinite when the strategy
        /// doesn't go by load. Reservations can only add to it.
        let leastUtilization: Double

        /// Two hosts with the same load can differ in the last digit, because
        /// PostgreSQL computes one of the numbers.
        static let rounding = 1e-9
    }

    /// `selectAndReserveAgent` for a placement that reads its hosts step by
    /// step. Returns nil when the right host may still be among the unread ones:
    /// none of these fits, or one of the others could be less loaded.
    func reserveAgent(
        requirements: VMPlacementRequirements,
        vmId: String,
        from agents: [SchedulableAgent],
        unread: UnreadHosts?,
        coordination: CoordinationService,
        strategy: SchedulingStrategy? = nil,
        vmName: String = "unnamed",
        reservationTTLSeconds: Int = CoordinationService.reservationTTLSeconds
    ) async throws -> SchedulableAgent? {
        // Apply categorical and raw-capacity constraints before touching the
        // coordination store. Reservations can only reduce availability, so
        // an agent excluded here can never become viable during this attempt.
        let eligibleAgents: [SchedulableAgent]
        do {
            eligibleAgents = try filterEligibleAgents(agents, for: requirements)
        } catch  where unread != nil {
            return nil
        }

        // Each failed attempt means a concurrent reservation landed; with n
        // agents, capacity can be stolen out from under us at most once per
        // agent before the resource filter excludes them all, so a small
        // margin over n bounds the loop without ever cutting a viable retry.
        let maxAttempts = eligibleAgents.count + 2
        for attempt in 1...max(1, maxAttempts) {
            let reservations = await coordination.activeReservations(
                agentIds: eligibleAgents.map(\.id))
            Telemetry.recordPlacementReservationsRead(eligibleAgents.count)
            let adjusted = eligibleAgents.map {
                $0.subtractingReservations(reservations[$0.id] ?? .zero)
            }

            if let unread {
                guard
                    let best = try? filterEligibleAgents(adjusted, for: requirements)
                        .map(\.overallUtilization).min(),
                    best <= unread.leastUtilization + UnreadHosts.rounding
                else { return nil }
            }
            let selectedId: String
            do {
                selectedId = try selectAgent(
                    requirements: requirements, from: adjusted, strategy: strategy, vmName: vmName)
            } catch SchedulerError.insufficientResources where eligibleAgents.count < agents.count {
                // Selection only saw hosts with enough raw capacity. Include those already
                // short before the reservation read, without disclosing incompatible hosts.
                let compatible = try compatibleAgents(agents, for: requirements)
                let available = compatible.map { agent in
                    reservations[agent.id].map { agent.subtractingReservations($0) } ?? agent
                }
                throw SchedulerError.insufficientResources(required: requirements, available: available)
            }

            // The atomic reserve checks against the agent's *raw* reported
            // availability — the store re-subtracts reservations itself, so
            // passing adjusted numbers would double-count them.
            guard let selectedAgent = eligibleAgents.first(where: { $0.id == selectedId }) else {
                throw SchedulerError.noAvailableAgents
            }
            let capacity = ReservationAmounts(
                cpu: selectedAgent.availableCPU,
                memory: selectedAgent.availableMemory,
                disk: selectedAgent.availableDisk,
                cpuMicroUnits: selectedAgent.availableCPUMicroUnits
            )

            let amounts = ReservationAmounts(
                cpu: requirements.cpu,
                memory: requirements.effectiveMemory(on: selectedAgent), disk: requirements.disk,
                cpuMicroUnits: requirements.effectiveCPU)
            if await coordination.reserveCapacity(
                agentId: selectedId, vmId: vmId, amounts: amounts, capacity: capacity,
                ttlSeconds: reservationTTLSeconds)
            {
                return selectedAgent
            }

            Telemetry.recordPlacementRetry(reason: "reservation_lost")
            logger.info(
                "Placement reservation for VM '\(vmName)' on agent '\(selectedAgent.name)' lost a concurrent race; re-running selection (attempt \(attempt))"
            )
        }

        // Every attempt lost its reservation race and no agent had room left.
        guard unread == nil else { return nil }
        throw SchedulerError.insufficientResources(required: requirements, available: eligibleAgents)
    }

    /// Select an agent for a set of placement requirements. Hard constraints
    /// (hypervisor support, architecture, network capability) are applied
    /// before resource filtering, and each stage that eliminates all
    /// candidates throws its own error so placement failures say why.
    func selectAgent(
        requirements: VMPlacementRequirements,
        from agents: [SchedulableAgent],
        strategy: SchedulingStrategy? = nil,
        vmName: String = "unnamed"
    ) throws -> String {
        let selectedStrategy = strategy ?? defaultStrategy
        let clock = ContinuousClock()
        let start = clock.now

        // One span per placement decision, nesting under the request span when
        // called on a request path. `outcome`/duration are also emitted as
        // metrics so placement is alertable without traces enabled.
        return try withSpan("scheduler.select_agent", ofKind: .internal) { span in
            span.attributes["scheduler.strategy"] = selectedStrategy.rawValue
            span.attributes["scheduler.candidate_count"] = agents.count
            span.attributes["vm.name"] = vmName
            span.attributes["vm.hypervisor"] = requirements.hypervisorType.protocolValue
            do {
                logger.info(
                    "Scheduling VM '\(vmName)' using \(selectedStrategy.rawValue) strategy (hypervisor: \(requirements.hypervisorType.protocolValue), arch: \(requirements.architecture?.protocolValue ?? "any"))"
                )

                let eligibleAgents = try filterEligibleAgents(agents, for: requirements)

                // Apply scheduling strategy
                let selectedAgent: SchedulableAgent
                switch selectedStrategy {
                case .bestFit:
                    selectedAgent = try selectBestFit(from: eligibleAgents)
                case .leastLoaded:
                    selectedAgent = try selectLeastLoaded(from: eligibleAgents)
                case .roundRobin:
                    selectedAgent = try selectRoundRobin(from: eligibleAgents)
                case .random:
                    selectedAgent = try selectRandom(from: eligibleAgents)
                }

                logger.info(
                    "Selected agent '\(selectedAgent.name)' for VM '\(vmName)' - CPU: \(selectedAgent.availableCPU)/\(selectedAgent.totalCPU), Memory: \(selectedAgent.availableMemory)/\(selectedAgent.totalMemory), Disk: \(selectedAgent.availableDisk)/\(selectedAgent.totalDisk)"
                )

                span.attributes["scheduler.selected_agent"] = selectedAgent.name
                Telemetry.recordPlacement(
                    strategy: selectedStrategy.rawValue, outcome: "success",
                    durationSeconds: (clock.now - start).asSeconds)
                return selectedAgent.id
            } catch {
                let outcome = Self.placementOutcome(for: error)
                span.attributes["scheduler.outcome"] = outcome
                span.recordError(error)
                Telemetry.recordPlacement(
                    strategy: selectedStrategy.rawValue, outcome: outcome,
                    durationSeconds: (clock.now - start).asSeconds)
                throw error
            }
        }
    }

    /// Classifies a placement failure for the `outcome` metric label and span
    /// attribute. Every `SchedulerError` is a "no eligible agent" outcome (a
    /// constraint or capacity shortfall); anything else is an unexpected fault.
    /// Factored out so the classification is unit-testable.
    static func placementOutcome(for error: any Error) -> String {
        error is SchedulerError ? "no_candidate" : "error"
    }

    // MARK: - Private Scheduling Algorithms

    /// Filter agents through the placement constraints, most fundamental
    /// first. Throws a stage-specific error when a stage leaves no candidates,
    /// so a Firecracker VM on a QEMU-only fleet fails with "unsupported
    /// hypervisor" rather than a generic resource error.
    func filterEligibleAgents(
        _ agents: [SchedulableAgent],
        for requirements: VMPlacementRequirements
    ) throws -> [SchedulableAgent] {
        let classCapable = try compatibleAgents(agents, for: requirements)

        let eligible = classCapable.filter { agent in
            agent.availableCPUMicroUnits >= requirements.effectiveCPU
                && agent.availableMemory >= requirements.effectiveMemory(on: agent)
                && agent.availableDisk >= requirements.disk
        }
        guard !eligible.isEmpty else {
            throw SchedulerError.insufficientResources(required: requirements, available: classCapable)
        }

        return eligible
    }

    /// Apply every eligibility constraint except the capacity check.
    private func compatibleAgents(
        _ agents: [SchedulableAgent], for requirements: VMPlacementRequirements
    ) throws -> [SchedulableAgent] {
        if let snapshot = requirements.resourceClass {
            if let siteID = requirements.siteID, siteID != UUID(uuidString: snapshot.siteID) {
                throw SchedulerError.resourceClassAdmissionRefused(
                    "Resource class site conflicts with network site pinning")
            }
        }
        let classScoped =
            requirements.resourceClass.map { snapshot in
                agents.filter { $0.siteID == UUID(uuidString: snapshot.siteID) }
            } ?? agents
        let online = classScoped.filter { $0.status == AgentStatus.online }
        guard !online.isEmpty else {
            throw SchedulerError.noAvailableAgents
        }

        // Linux workloads need the pinned site's OVN fabric. Native Apple
        // workloads use NAT instead, but must still remain in the pinned site.
        // Explicit overlay requirements are enforced independently below.
        let siteMatched: [SchedulableAgent]
        if let requiredSiteID = requirements.siteID {
            siteMatched = online.filter {
                $0.siteID == requiredSiteID
                    && (requirements.hypervisorType == .appleVirtualization || $0.supportsInterVMNetworking)
            }
            guard !siteMatched.isEmpty else {
                throw SchedulerError.siteUnsatisfied(requiredSiteID: requiredSiteID)
            }
        } else {
            siteMatched = online
        }

        let hypervisorCapable = siteMatched.filter { agent in
            agent.supportedHypervisors.contains(requirements.hypervisorType)
                && (requirements.hypervisorType != .appleVirtualization
                    || agent.hypervisors.contains {
                        $0.type == .appleVirtualization && $0.available && $0.supportsMemorySize(requirements.memory)
                    })
        }
        guard !hypervisorCapable.isEmpty else {
            // Distinguish a genuine backend mismatch from agents that
            // advertise no hypervisor at all (failed binary probes at
            // registration) so the operator is pointed at the agent's
            // configuration rather than the VM's hypervisor type.
            let agentsWithoutHypervisors = siteMatched.count(where: { $0.supportedHypervisors.isEmpty })
            if agentsWithoutHypervisors == siteMatched.count {
                throw SchedulerError.noUsableHypervisors(onlineAgents: siteMatched.count)
            }
            throw SchedulerError.unsupportedHypervisor(
                required: requirements.hypervisorType,
                onlineAgents: siteMatched.count,
                agentsWithoutHypervisors: agentsWithoutHypervisors
            )
        }

        // Sandboxes additionally need the sandbox runtime, which is advertised
        // explicitly at registration (Firecracker/KVM usable plus the guest
        // base image on disk) — hypervisor support alone doesn't prove it,
        // and neither does the wire protocol version (issue #415).
        let runtimeCapable: [SchedulableAgent]
        if requirements.requiresSandboxRuntime {
            runtimeCapable = hypervisorCapable.filter { $0.supportsSandboxWorkloads }
            guard !runtimeCapable.isEmpty else {
                throw SchedulerError.sandboxRuntimeUnsatisfied(eligibleAgents: hypervisorCapable.count)
            }
        } else {
            runtimeCapable = hypervisorCapable
        }

        // A sandbox with a NIC needs more than the runtime (STR-103): OVN, the
        // jailer barrier the NIC's namespace belongs to, and a guest image that
        // configures the interface. Categorical and refused rather than
        // degraded, unlike every other network constraint here — a sandbox
        // placed without its NIC boots unreachable while the API still shows
        // the address IPAM allocated, and nothing later notices.
        let sandboxNetworkCapable: [SchedulableAgent]
        if requirements.requiresSandboxNetworking {
            sandboxNetworkCapable = runtimeCapable.filter { $0.supportsSandboxNetworking }
            guard !sandboxNetworkCapable.isEmpty else {
                throw SchedulerError.sandboxNetworkingUnsatisfied(eligibleAgents: runtimeCapable.count)
            }
        } else {
            sandboxNetworkCapable = runtimeCapable
        }

        let sandboxDiskCapable: [SchedulableAgent]
        if requirements.requiresSandboxDiskSize {
            sandboxDiskCapable = sandboxNetworkCapable.filter { $0.supportsSandboxDiskSize }
            guard !sandboxDiskCapable.isEmpty else {
                throw SchedulerError.sandboxDiskSizeUnsatisfied(eligibleAgents: sandboxNetworkCapable.count)
            }
        } else {
            sandboxDiskCapable = sandboxNetworkCapable
        }

        // A vTPM needs swtpm on the host; the failure is categorical and
        // *silent* on a host that can't serve it — the guest simply boots
        // without the device — so placement is refused rather than degraded
        // (issue #565). Secure Boot and the graphics console need no host
        // capability: firmware is resolved on the agent, and a QEMU built
        // without VNC fails the create loudly.
        var machineCapable = sandboxDiskCapable
        if requirements.requiresVTPM {
            let tpmCapable = machineCapable.filter { $0.supportsVTPM }
            guard !tpmCapable.isEmpty else {
                throw SchedulerError.vtpmUnsatisfied(eligibleAgents: machineCapable.count)
            }
            machineCapable = tpmCapable
        }

        // Strato's guest daemons communicate over virtio-vsock. QEMU cannot
        // start a domain containing that device unless the host exposes the
        // vhost-vsock backend, so this is a placement constraint rather than
        // merely an agent-side warning.
        if requirements.requiresVsock {
            let vsockCapable = machineCapable.filter { $0.supportsVsock }
            guard !vsockCapable.isEmpty else {
                throw SchedulerError.vsockUnsatisfied(eligibleAgents: machineCapable.count)
            }
            machineCapable = vsockCapable
        }

        if requirements.requiresVMGuestIdentity {
            let identityCapable = machineCapable.filter { $0.supportsVMGuestIdentity }
            guard !identityCapable.isEmpty else {
                throw SchedulerError.vmGuestIdentityUnsatisfied(eligibleAgents: machineCapable.count)
            }
            machineCapable = identityCapable
        }

        // An agent with unknown architecture cannot prove it satisfies an
        // explicit architecture requirement, so it is excluded.
        let architectureMatched: [SchedulableAgent]
        if let requiredArchitecture = requirements.architecture {
            architectureMatched = machineCapable.filter { $0.architecture == requiredArchitecture }
            guard !architectureMatched.isEmpty else {
                throw SchedulerError.architectureMismatch(required: requiredArchitecture)
            }
        } else {
            architectureMatched = machineCapable
        }

        let cpuCapable = architectureMatched.filter { $0.hypervisors.offers(requirements.cpuType) }
        guard !cpuCapable.isEmpty else {
            throw SchedulerError.cpuTypeUnsatisfied(required: requirements.cpuType, hosts: architectureMatched)
        }

        let networkCapable =
            requirements.requiresInterVMNetworking
            ? cpuCapable.filter { $0.supportsInterVMNetworking }
            : cpuCapable
        guard !networkCapable.isEmpty else {
            throw SchedulerError.networkCapabilityUnsatisfied
        }

        let metadataCapable =
            requirements.requiresMetadataService
            ? networkCapable.filter { $0.supportsMetadataService }
            : networkCapable
        guard !metadataCapable.isEmpty else {
            throw SchedulerError.metadataServiceUnsatisfied(eligibleAgents: networkCapable.count)
        }

        return try admitting(requirements, among: metadataCapable)
    }

    /// The hosts that take this workload's resource class right now. Guaranteed
    /// work passes untouched. Burstable work needs a host that proved it can
    /// enforce the limits and is not under pressure; when none is left, the error
    /// says for each host why.
    private func admitting(
        _ requirements: VMPlacementRequirements, among agents: [SchedulableAgent]
    ) throws -> [SchedulableAgent] {
        guard let snapshot = requirements.resourceClass, snapshot.policy.kind == .burstable else { return agents }
        let backend: WorkloadResourceClassBackend? =
            requirements.requiresSandboxRuntime
            ? .jailedFirecrackerSandbox : requirements.hypervisorType.resourceClassBackend
        guard let backend else {
            throw SchedulerError.resourceClassAdmissionRefused(
                "The burstable class needs a QEMU VM or a sandbox; this hypervisor cannot enforce its limits")
        }
        var admitted: [SchedulableAgent] = []
        var refusals: [String] = []
        for agent in agents {
            let refusal =
                agent.burstableEvidence?.refusal(of: snapshot.policy, backend: backend)
                ?? (agent.burstableEvidence == nil ? "it reports no support for burstable limits" : nil)
            if let refusal { refusals.append("\(agent.name): \(refusal)") } else { admitted.append(agent) }
        }
        guard !admitted.isEmpty else {
            throw SchedulerError.resourceClassAdmissionRefused(
                "No host can take burstable work right now (class revision \(snapshot.revision)). "
                    + refusals.joined(separator: "; ") + ". Try again later, or use the guaranteed class")
        }
        return admitted
    }

    /// Best-fit strategy: Pack VMs onto agents with least remaining capacity
    /// This minimizes fragmentation and maximizes resource utilization
    private func selectBestFit(from agents: [SchedulableAgent]) throws -> SchedulableAgent {
        guard let selected = agents.min(by: { $0.remainingCapacity < $1.remainingCapacity }) else {
            throw SchedulerError.noAvailableAgents
        }
        logger.debug(
            "BestFit selected agent '\(selected.name)' with remaining capacity score: \(selected.remainingCapacity)")
        return selected
    }

    /// Least-loaded strategy: Spread VMs across agents with most available resources
    /// This balances load and provides better performance isolation
    private func selectLeastLoaded(from agents: [SchedulableAgent]) throws -> SchedulableAgent {
        guard let selected = agents.min(by: { $0.overallUtilization < $1.overallUtilization }) else {
            throw SchedulerError.noAvailableAgents
        }
        logger.debug(
            "LeastLoaded selected agent '\(selected.name)' with utilization: \(String(format: "%.2f%%", selected.overallUtilization * 100))"
        )
        return selected
    }

    /// Round-robin strategy: Distribute VMs evenly across agents
    /// Simple and fair distribution
    private func selectRoundRobin(from agents: [SchedulableAgent]) throws -> SchedulableAgent {
        guard !agents.isEmpty else {
            throw SchedulerError.noAvailableAgents
        }

        // Thread-safe increment and wrap
        let index = roundRobinCounter.withLockedValue { counter in
            let index = counter % agents.count
            counter += 1
            return index
        }

        let selected = agents[index]
        logger.debug("RoundRobin selected agent '\(selected.name)' (index: \(index)/\(agents.count))")
        return selected
    }

    /// Random strategy: Randomly select from available agents
    /// Useful for testing or when no specific policy is needed
    private func selectRandom(from agents: [SchedulableAgent]) throws -> SchedulableAgent {
        guard let selected = agents.randomElement() else {
            throw SchedulerError.noAvailableAgents
        }
        logger.debug("Random selected agent '\(selected.name)'")
        return selected
    }
}

// MARK: - Application Extension

extension Application {
    struct SchedulerServiceKey: StorageKey {
        typealias Value = SchedulerService
    }

    /// The configured scheduler service.
    ///
    /// Throws rather than calling `fatalError` if accessed before `configure`
    /// installed it: this getter is reachable from request handling, so a missing
    /// service should surface as a request error, not crash the process. Install
    /// it with `useScheduler(_:)` during boot.
    var scheduler: SchedulerService {
        get throws {
            guard let scheduler = self.storage[SchedulerServiceKey.self] else {
                throw Abort(
                    .internalServerError,
                    reason: "SchedulerService not configured. Call app.useScheduler(...) in configure.swift"
                )
            }
            return scheduler
        }
    }

    /// Install the scheduler service during application configuration.
    func useScheduler(_ scheduler: SchedulerService) {
        self.setStorageValue(SchedulerServiceKey.self, to: scheduler)
    }
}
