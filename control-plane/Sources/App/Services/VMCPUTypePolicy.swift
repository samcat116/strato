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

    /// The type of a new VM.
    static func resolve(
        requested: VMCPUType?, hypervisor: HypervisorType, architecture: CPUArchitecture, maxMemory: Int64,
        siteDefault: VMCPUType, on db: any Database
    ) async throws -> VMCPUType {
        if let requested {
            try validate(requested, hypervisor: hypervisor, architecture: architecture, maxMemory: maxMemory)
            return requested
        }
        let allowed: Void? = try? validate(
            siteDefault, hypervisor: hypervisor, architecture: architecture, maxMemory: maxMemory)
        guard allowed != nil else { return .host }
        return usableDefault(siteDefault, offered: offeredTypes(by: try await Agent.query(on: db).all()))
    }

    /// The configured default, unless no host can run it. That is so while all
    /// agents predate CPU types, and on hardware older than the default. New
    /// VMs then get the host's CPU, as they did before CPU types existed.
    static func usableDefault(_ configured: VMCPUType, offered: Set<String>) -> VMCPUType {
        offered.contains(configured.rawValue) ? configured : .host
    }

    /// Every type but `host` that some host in the fleet can give a VM. Hosts
    /// that are offline count, because the default must not change with them.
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

/// `GET /api/vms/cpu-types`: what there is to choose from.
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
        _ = try req.requireActingPrincipal()
        // What the fleet can do as a whole, with no row or host named.
        req.markUndecidedRead()
        return VMCPUTypesResponse(
            configured: req.application.controlPlaneConfiguration.defaultVMCPUType,
            offered: VMCPUTypePolicy.offeredTypes(by: try await Agent.query(on: req.db).all()))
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
