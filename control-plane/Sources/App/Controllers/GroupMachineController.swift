import Fluent
import Foundation
import Vapor

/// The service accounts, VMs, sandboxes and other workloads in a group (#2007).
/// People stay under `/members`, whose clients expect a username.
struct GroupMachineController: RouteCollection {
    typealias Name = AccessPolicyController.Name

    func boot(routes: any RoutesBuilder) throws {
        let machines = routes.grouped(
            "api", "organizations", ":organizationID", "groups", ":groupID", "machines")
        machines.get(use: list)
        machines.post(use: add)
        machines.delete(":type", ":machineID", use: remove)
    }

    struct AddRequest: Content, ValidatedRequestBody {
        let machines: [Name]

        mutating func validate() throws {
            guard !machines.isEmpty, machines.count <= 100 else {
                throw Abort(.badRequest, reason: "'machines' must name between 1 and 100")
            }
            for machine in machines { try GroupMachineController.requireMachine(machine.type) }
        }
    }

    struct Machine: Content {
        let type: Name.Kind
        let id: UUID
        let name: String?
        /// The name of the project it is in, for what is in one.
        let project: String?
        let joinedAt: Date?
    }

    // MARK: - Routes

    func list(req: Request) async throws -> [Machine] {
        let group = try await Self.group("group:read", on: req)
        let rows = try await GroupMachine.query(on: req.db).filter(\.$group.$id == group.requireID()).all()
        let joined = rows.reduce(into: [IAMPrincipal: Date?]()) { joined, row in
            if let machine = row.machine { joined[machine] = row.createdAt }
        }
        let names = try await AccessPolicyController.named(Set(joined.keys), on: req.db)
        return names.map { machine, name in
            Machine(
                type: name.type, id: name.id, name: name.name, project: name.project,
                joinedAt: joined[machine] ?? nil)
        }
        .sorted { ($0.name ?? "", $0.id.uuidString) < ($1.name ?? "", $1.id.uuidString) }
    }

    func add(req: Request) async throws -> HTTPStatus {
        let payload = try req.content.decodeValidated(AddRequest.self)
        let group = try await Self.group("group:manage", on: req)
        let groupID = try group.requireID()
        let organizationID = group.$organization.id
        let principals = try await AccessPolicyController.principals(payload.machines, on: req.db)

        try await req.db.transaction { db in
            // A provider that starts to manage the group waits for this, and this
            // for it.
            guard try await Group.lockRow(groupID, on: db) else { throw Abort(.notFound, reason: "Group not found") }
            if let manager = try await GroupManager.of([groupID], on: db)[groupID] {
                throw Abort(
                    .conflict, reason: "\(manager.sentence) Only people can be in such a group, not machines")
            }
            for (name, machine) in principals.sorted(by: { $0.key.id.uuidString < $1.key.id.uuidString }) {
                try await Self.keep(machine, named: name, in: organizationID, on: db)
                let row = GroupMachine(machine, groupID: groupID)
                row?.createdAt = Date()
                try await row?.insertUnlessPresent(on: db)
            }
        }
        return .noContent
    }

    func remove(req: Request) async throws -> HTTPStatus {
        guard let type = req.parameters.get("type").flatMap(Name.Kind.init) else {
            throw Abort(.badRequest, reason: "Unknown type of machine")
        }
        try Self.requireMachine(type)
        let name = Name(type: type, id: try req.requireUUIDParameter("machineID", reason: "Invalid machine ID"))
        let group = try await Self.group("group:manage", on: req)
        guard let machine = try await AccessPolicyController.principals([name], on: req.db)[name] else {
            return .noContent
        }
        let rows = GroupMachine.query(on: req.db).filter(\.$group.$id == (try group.requireID()))
        switch machine.type {
        case .serviceAccount: rows.filter(\.$serviceAccount.$id == machine.id)
        default: rows.filter(\.$registration.$id == machine.id)
        }
        try await rows.delete()
        return .noContent
    }

    // MARK: - Checks

    private static func requireMachine(_ type: Name.Kind) throws {
        guard type != .user, type != .group else {
            throw Abort(.badRequest, reason: "A \(type.rawValue) isn't a machine. Add people under 'members'")
        }
    }

    /// The group in the path, when the caller may do this to the groups of its
    /// organization.
    private static func group(_ action: String, on req: Request) async throws -> Group {
        let organizationID = try req.requireUUIDParameter("organizationID", reason: "Invalid organization ID")
        let groupID = try req.requireUUIDParameter("groupID", reason: "Invalid group ID")
        try await GroupController.requireGroupAction(action, organizationID: organizationID, on: req)
        guard let group = try await Group.find(groupID, on: req.db), group.$organization.id == organizationID else {
            throw Abort(.notFound, reason: "Group not found")
        }
        return group
    }

    /// Holds the machine and the place of its project, so that neither a delete
    /// nor a move to another organization passes this unseen.
    private static func keep(
        _ machine: IAMPrincipal, named name: Name, in organizationID: UUID, on db: any Database
    ) async throws {
        let projectID: UUID?
        let exists: Bool
        switch machine.type {
        case .serviceAccount:
            exists = try await ServiceAccount.keepRow(machine.id, on: db)
            projectID = try await ServiceAccount.find(machine.id, on: db)?.$project.id
        default:
            exists = try await WorkloadRegistration.keepRow(machine.id, on: db)
            projectID = try await WorkloadRegistration.find(machine.id, on: db)?.currentProjectID(on: db)
        }
        if let projectID {
            let chain = try await IAMResourceTree.ancestors(of: IAMNode(type: .project, id: projectID), on: db)
            try await ProjectTransferIAM.lockForWrite(chain: chain, on: db)
        }
        // A machine of another organization is told apart from none at all only by
        // who may see it, so the answer doesn't say which it is.
        guard exists,
            try await !CrossOrgBindingGate.isExternal(
                principalType: machine.type, principalID: machine.id, organizationID: organizationID, on: db)
        else {
            throw Abort(
                .badRequest,
                reason:
                    "This organization has no \(name.type.rawValue) with the ID \(name.id). A machine can only be in groups of its own organization"
            )
        }
    }
}

/// What fills a group from outside Strato.
enum GroupManager: Equatable, Sendable {
    case scim
    /// The name of the sign-in provider that maps a claim to the group.
    case signIn(String)

    var sentence: String {
        switch self {
        case .scim: "This group is synced over SCIM."
        case .signIn(let provider): "This group is filled when people sign in with '\(provider)'."
        }
    }

    /// The groups among these that have one.
    static func of(_ groupIDs: Set<UUID>, on db: any Database) async throws -> [UUID: GroupManager] {
        guard !groupIDs.isEmpty else { return [:] }
        let groups = try await Group.query(on: db).filter(\.$id ~~ groupIDs).all()
        var managers: [UUID: GroupManager] = [:]
        let providers = try await OIDCProvider.query(on: db)
            .filter(\.$organization.$id ~~ Set(groups.map(\.$organization.id))).sort(\.$name).all()
        for provider in providers {
            for id in provider.managedGroupIDs.intersection(groupIDs) where managers[id] == nil {
                managers[id] = .signIn(provider.name)
            }
        }
        for group in groups where group.scimProvisioned { managers[try group.requireID()] = .scim }
        return managers
    }

    /// Before a provider starts to fill these groups. Their machines would be out
    /// of its sight.
    static func requirePeopleOnly(in groupIDs: Set<UUID>, on db: any Database) async throws {
        for id in groupIDs.sorted(by: { $0.uuidString < $1.uuidString }) {
            guard try await Group.lockRow(id, on: db) else { continue }
            guard try await GroupMachine.query(on: db).filter(\.$group.$id == id).count() == 0 else {
                let name = try await Group.find(id, on: db)?.name ?? id.uuidString
                throw Abort(
                    .conflict,
                    reason:
                        "The group '\(name)' has machines in it. Only people can be in a group that sign-in fills, so remove the machines first"
                )
            }
        }
    }
}
