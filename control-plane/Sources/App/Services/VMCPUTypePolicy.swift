import Fluent
import StratoShared
import Vapor

/// Which CPU type a VM may have, and which one it gets when nobody chose
/// (STR-413). Whether a given host can run it is the scheduler's question.
enum VMCPUTypePolicy {
    /// QEMU gives every type but `host` 40 bits of guest addresses. That is
    /// 1 TiB, and devices take part of it.
    static let maximumGuestMemoryBytes: Int64 = 960 << 30

    /// - Parameter architecture: The guest's, or nil when it isn't known.
    static func validate(
        _ type: VMCPUType, hypervisor: HypervisorType, architecture: CPUArchitecture?, maxMemory: Int64
    ) throws {
        guard type != .host else { return }
        guard hypervisor == .qemu else {
            throw Abort(
                .badRequest,
                reason: "'cpuType' must be 'host' for \(hypervisor.protocolValue) VMs, which always use the host's CPU")
        }
        guard architecture == nil || architecture == .x86_64 else {
            throw Abort(.badRequest, reason: "'cpuType' must be 'host' for arm64 VMs")
        }
        guard maxMemory <= maximumGuestMemoryBytes else {
            throw Abort(
                .badRequest,
                reason: "VMs that can grow beyond \(maximumGuestMemoryBytes >> 30) GiB of memory need "
                    + "the CPU type 'host'")
        }
    }

    /// How many hosts `defaultType` reads at a time.
    private static let hostsPerRead = 32

    /// The type of a new VM that names none.
    ///
    /// Only a host that the VM could be placed on counts. The VM could
    /// otherwise get a type that none of its own hosts can run. The first host
    /// that can run the configured type decides, so most creates read a few
    /// hosts rather than all.
    static func defaultType(
        configured: VMCPUType, for requirements: VMPlacementRequirements, hosts: PlacementHosts,
        on db: any Database
    ) async throws -> VMCPUType {
        do {
            try validate(
                configured, hypervisor: requirements.hypervisorType, architecture: requirements.architecture,
                maxMemory: requirements.maxMemory)
        } catch {
            return .host
        }
        var last: UUID?
        while true {
            let next = hosts.query(on: db).sort(\.$id).limit(hostsPerRead)
            if let last { next.filter(\.$id > last) }
            let agents = try await next.all()
            var equipped = agents.filter { $0.isEquipped(for: requirements) }
            if requirements.requiresVMGuestIdentity {
                let capable = try await WorkloadPlacementService.vmGuestIdentityAgents(
                    among: equipped.compactMap(\.id), on: db)
                equipped.removeAll { $0.id.map(capable.contains) != true }
            }
            let type = usableDefault(configured, offered: offeredTypes(by: equipped))
            if type == configured || agents.count < hostsPerRead { return type }
            last = agents.last?.id
        }
    }

    /// Hosts that can get a project's VMs. Hosts that an administrator took
    /// offline are left out.
    struct PlacementHosts: Sendable {
        fileprivate enum Place: Sendable {
            case site(UUID)
            case owners(Set<OrganizationScope>)
        }

        fileprivate let place: Place
        /// The only hosts that have the VM's storage. Nil for any.
        var storageHosts: [UUID]?

        func query(on db: any Database) -> QueryBuilder<Agent> {
            let query = Agent.query(on: db).filter(\.$administrativelyOffline == false)
            if let storageHosts { query.filter(\.$id ~~ storageHosts) }
            switch place {
            case .site(let id): return query.filter(\.$site.$id == id)
            case .owners(let scopes): return query.owned(by: scopes)
            }
        }
    }

    /// The hosts of the site that a project's networks are pinned to, or all of
    /// its organization's.
    static func placementHosts(
        for project: Project, siteID: UUID? = nil, on db: any Database
    ) async throws -> PlacementHosts {
        if let siteID { return PlacementHosts(place: .site(siteID)) }
        guard let organizationID = try await project.getRootOrganizationId(on: db) else {
            return PlacementHosts(place: .owners([]))
        }
        let folders = try await OrganizationalUnit.query(on: db)
            .filter(\.$organization.$id == organizationID).all(\.$id)
        return PlacementHosts(
            place: .owners(Set([.organization(organizationID)] + folders.map { .organizationalUnit($0) })))
    }

    /// The configured default, unless no host can run it. That is so while all
    /// agents predate CPU types, and on hardware older than the default. New
    /// VMs then get the host's CPU, as they did before CPU types existed.
    static func usableDefault(_ configured: VMCPUType, offered: Set<String>) -> VMCPUType {
        offered.contains(configured.rawValue) ? configured : .host
    }

    /// Every type but `host` that one of these hosts can give a VM. Hosts that
    /// lost their connection count, because the default must not change with it.
    static func offeredTypes(by agents: [Agent]) -> Set<String> {
        agents.reduce(into: []) { $0.formUnion($1.hypervisors.offeredCPUTypes ?? []) }
    }
}

extension Agent {
    /// Whether the host has the equipment a QEMU VM needs, by the scheduler's
    /// rules. Leaves out what comes and goes, such as free capacity and a
    /// connection. The identity daemon isn't part of the agent's model.
    fileprivate func isEquipped(for requirements: VMPlacementRequirements) -> Bool {
        let burstable = requirements.resourceClass?.policy.kind == .burstable
        return (requirements.architecture == nil || cpuArchitecture == requirements.architecture)
            && (!requirements.requiresVTPM || tpmCapable)
            && (!requirements.requiresVsock || supportsVsock)
            && (!requirements.requiresMetadataService || metadataServiceCapable)
            && (!requirements.requiresInterVMNetworking && requirements.siteID == nil
                || networkCapability == NetworkCapability.overlay.protocolValue)
            && (!burstable || BurstableHostEvidence.supports(.qemuVM, enforcement: resourceClassEnforcement ?? []))
    }
}

extension Collection<HypervisorSupport> {
    /// The CPU types QEMU can give a VM here besides `host`. Nil from an agent
    /// that predates them: it would ignore a VM's type.
    var offeredCPUTypes: [String]? {
        first { $0.type == .qemu && $0.available }.flatMap { $0.hasCpuTypes ? $0.cpuTypes.values : nil }
    }

    var acceleratesQEMU: Bool { contains { $0.type == .qemu && $0.accelerated } }

    func offers(_ type: VMCPUType) -> Bool {
        type == .host || offeredCPUTypes?.contains(type.rawValue) == true
    }
}

/// `GET /api/vm-cpu-types?project_id=...`: what a project's VMs can have.
struct VMCPUTypesResponse: Content {
    /// What an x86 QEMU VM gets when it names no type.
    let defaultType: String
    /// `host` first, then the portable levels, then QEMU's models by name.
    let types: [String]

    enum CodingKeys: String, CodingKey {
        case defaultType = "default"
        case types
    }

    init(configured: VMCPUType, offered: Set<String>) {
        let levels = VMCPUType.PortableLevel.allCases.map(\.rawValue)
        defaultType = VMCPUTypePolicy.usableDefault(configured, offered: offered).rawValue
        types =
            [VMCPUType.host.rawValue] + levels.filter(offered.contains)
            + offered.subtracting(levels).sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }
}

extension VMController {
    func cpuTypes(req: Request) async throws -> VMCPUTypesResponse {
        guard let projectID = req.query[UUID.self, at: "project_id"] else {
            throw Abort(.badRequest, reason: "'project_id' is required")
        }
        try await req.authorize(
            "project:read", on: IAMNode(type: .project, id: projectID), "You don't have access to this project")
        guard let project = try await Project.find(projectID, on: req.db) else {
            throw Abort(.forbidden, reason: "You don't have access to this project")
        }
        return VMCPUTypesResponse(
            configured: req.application.controlPlaneConfiguration.defaultVMCPUType,
            offered: VMCPUTypePolicy.offeredTypes(
                by: try await VMCPUTypePolicy.placementHosts(for: project, on: req.db).query(on: req.db).all()))
    }

    /// Refuses a change that the VM could not be started with on its host.
    static func validateCPUTypeChange(of vm: VM, to type: VMCPUType, on db: any Database) async throws {
        guard vm.status != .running, vm.desiredStatus == .shutdown else {
            throw Abort(.conflict, reason: "Stop the VM first: its CPU type can only change while it is stopped")
        }
        let checkpoints = try await VMSnapshot.query(on: db).filter(\.$vm.$id == vm.requireID()).count()
        guard checkpoints == 0 else {
            throw Abort(
                .conflict,
                reason: "This VM has checkpoints, which only resume on the CPU they were taken with. Delete them first")
        }
        guard let agentID = vm.hypervisorId.flatMap(UUID.init(uuidString:)),
            let agent = try await Agent.find(agentID, on: db)
        else { return }
        // An agent that predates CPU types would keep the CPU that the VM has,
        // even when the new type is `host`.
        let offered = agent.hypervisors.offeredCPUTypes
        guard offered != nil, agent.hypervisors.offers(type) else {
            throw Abort(
                .conflict,
                reason: "Host '\(agent.name)', which has this VM, can't run CPU type '\(type.rawValue)'. "
                    + (offered.map { "It offers: \((["host"] + $0).joined(separator: ", "))" }
                        ?? "Update its agent to use CPU types"))
        }
    }
}
