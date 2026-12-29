import Fluent
import Foundation
import Vapor

/// A service account, VM, sandbox or other workload in a group (#2007).
///
/// Safety: this mutable Fluent model stays inside one logical operation; child tasks
/// receive IDs or immutable snapshots and reload their own instance.
final class GroupMachine: Model, @unchecked Sendable {
    static let schema = "group_machines"

    @ID(key: .id)
    var id: UUID?

    @Parent(key: "group_id")
    var group: Group

    @OptionalParent(key: "service_account_id")
    var serviceAccount: ServiceAccount?

    /// The registration that a VM, sandbox or other workload acts through.
    @OptionalParent(key: "registration_id")
    var registration: WorkloadRegistration?

    @Timestamp(key: "created_at", on: .create)
    var createdAt: Date?

    init() {}

    /// Nil for a principal that is no machine.
    init?(_ machine: IAMPrincipal, groupID: UUID) {
        $group.id = groupID
        switch machine.type {
        case .serviceAccount: $serviceAccount.id = machine.id
        case .workload: $registration.id = machine.id
        case .user, .group: return nil
        }
    }

    var machine: IAMPrincipal? {
        $serviceAccount.id.map { .serviceAccount($0) } ?? $registration.id.map { .workload($0) }
    }
}

/// Who is in which group, people and machines alike. Every access decision and
/// every report about access asks here, so that they can't disagree.
enum GroupMembers {
    /// The groups each of these is in. One that is in none is left out.
    static func groups(
        of principals: some Collection<IAMPrincipal>, on db: any Database
    ) async throws -> [IAMPrincipal: [UUID]] {
        let ids = Dictionary(grouping: Set(principals), by: \.type).mapValues { $0.map(\.id) }
        var groups: [IAMPrincipal: [UUID]] = [:]
        if let users = ids[.user] {
            for row in try await UserGroup.query(on: db).filter(\.$user.$id ~~ users).all() {
                groups[.user(row.$user.id), default: []].append(row.$group.id)
            }
        }
        let accounts = ids[.serviceAccount] ?? []
        let workloads = ids[.workload] ?? []
        guard !accounts.isEmpty || !workloads.isEmpty else { return groups }
        let rows = try await GroupMachine.query(on: db)
            .group(.or) { any in
                any.filter(\.$serviceAccount.$id ~~ accounts.map(Optional.some))
                any.filter(\.$registration.$id ~~ workloads.map(Optional.some))
            }
            .all()
        for row in rows {
            guard let machine = row.machine else { continue }
            groups[machine, default: []].append(row.$group.id)
        }
        return groups
    }

    /// The members of each of these groups. One without any is left out.
    static func members(
        of groups: some Collection<UUID>, on db: any Database
    ) async throws -> [UUID: Set<IAMPrincipal>] {
        guard !groups.isEmpty else { return [:] }
        let ids = Array(groups)
        var members: [UUID: Set<IAMPrincipal>] = [:]
        for row in try await UserGroup.query(on: db).filter(\.$group.$id ~~ ids).all() {
            members[row.$group.id, default: []].insert(.user(row.$user.id))
        }
        for row in try await GroupMachine.query(on: db).filter(\.$group.$id ~~ ids).all() {
            guard let machine = row.machine else { continue }
            members[row.$group.id, default: []].insert(machine)
        }
        return members
    }

    /// A principal and the groups it is in: every name under which a policy, a
    /// role or a guardrail can mean it.
    static func identities(of principal: IAMPrincipal, on db: any Database) async throws -> Set<IAMPrincipal> {
        let groups = try await groups(of: [principal], on: db)[principal] ?? []
        return Set(groups.map { IAMPrincipal(type: .group, id: $0) }).union([principal])
    }
}
