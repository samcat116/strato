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

    /// The type of a new VM that names none.
    ///
    /// - Parameter agents: The hosts the VM could be placed on. What any other
    ///   host reports must not count: the VM could then get a type that none of
    ///   its own hosts can run.
    static func defaultType(
        configured: VMCPUType, hypervisor: HypervisorType, architecture: CPUArchitecture, maxMemory: Int64,
        agents: [Agent]
    ) -> VMCPUType {
        let allowed: Void? = try? validate(
            configured, hypervisor: hypervisor, architecture: architecture, maxMemory: maxMemory)
        guard allowed != nil else { return .host }
        return usableDefault(configured, offered: offeredTypes(by: agents))
    }

    /// The hosts that can get a project's VMs: those of the site its networks
    /// are pinned to, or all of its organization's. Hosts that an administrator
    /// took offline are left out.
    static func placementAgents(
        for project: Project, siteID: UUID? = nil, on db: any Database
    ) async throws -> [Agent] {
        let query = Agent.query(on: db).filter(\.$administrativelyOffline == false)
        if let siteID { return try await query.filter(\.$site.$id == siteID).all() }
        guard let organizationID = try await project.getRootOrganizationId(on: db) else { return [] }
        let folders = try await OrganizationalUnit.query(on: db)
            .filter(\.$organization.$id == organizationID).all(\.$id)
        return try await query.group(.or) { owner in
            owner.filter(\.$organization.$id == organizationID)
            owner.filter(\.$organizationalUnit.$id ~~ folders)
        }.all()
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

extension Collection<HypervisorSupport> {
    /// The CPU types QEMU can give a VM here besides `host`. Nil from an agent
    /// that predates them: it would ignore a VM's type.
    var offeredCPUTypes: [String]? {
        first { $0.type == .qemu && $0.available }.flatMap { $0.hasCpuTypes ? $0.cpuTypes.values : nil }
    }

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
        guard try await req.can("project:read", on: IAMNode(type: .project, id: projectID)),
            let project = try await Project.find(projectID, on: req.db)
        else {
            throw Abort(.forbidden, reason: "You don't have access to this project")
        }
        return VMCPUTypesResponse(
            configured: req.application.controlPlaneConfiguration.defaultVMCPUType,
            offered: VMCPUTypePolicy.offeredTypes(
                by: try await VMCPUTypePolicy.placementAgents(for: project, on: req.db)))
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
        guard type != .host, let agentID = vm.hypervisorId.flatMap(UUID.init(uuidString:)),
            let agent = try await Agent.find(agentID, on: db)
        else { return }
        guard agent.hypervisors.offers(type) else {
            let offered = agent.hypervisors.offeredCPUTypes
            throw Abort(
                .conflict,
                reason: "Host '\(agent.name)', which has this VM, can't run CPU type '\(type.rawValue)'. "
                    + (offered.map { "It offers: \((["host"] + $0).joined(separator: ", "))" }
                        ?? "Update its agent to use CPU types"))
        }
    }
}
