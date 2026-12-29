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
        case .user, .group, .label: return nil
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
    ) async throws -> [IAMPrincipal: [Membership]] {
        let ids = Dictionary(grouping: Set(principals), by: \.type).mapValues { $0.map(\.id) }
        var groups: [IAMPrincipal: [Membership]] = [:]
        if let users = ids[.user] {
            let rows = try await UserGroup.query(on: db).filter(\.$user.$id ~~ users)
                .join(Group.self, on: \UserGroup.$group.$id == \Group.$id).all()
            for row in rows {
                groups[.user(row.$user.id), default: []].append(try Membership(row.joined(Group.self)))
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
            .join(Group.self, on: \GroupMachine.$group.$id == \Group.$id)
            .all()
        for row in rows {
            guard let machine = row.machine else { continue }
            groups[machine, default: []].append(try Membership(row.joined(Group.self)))
        }
        return groups
    }

    /// The labels each of these carries: those of every group it is in (#2003).
    ///
    /// Nobody has labels of their own, or whoever may label a VM could make it a
    /// member of any team. A group's labels take the label permission on its
    /// organization, and count only for what belongs to that organization.
    static func labels(
        of principals: some Collection<IAMPrincipal>, inOrganization organizationID: UUID, on db: any Database
    ) async throws -> [IAMPrincipal: [CarriedLabel]] {
        try await groups(of: principals, on: db).mapValues { groups in
            var sources: [CarriedLabel.Pair: [CarriedLabel.Source]] = [:]
            for group in groups where group.organizationID == organizationID {
                for (key, value) in group.labels {
                    sources[.init(key: key, value: value), default: []].append(.init(id: group.id, name: group.name))
                }
            }
            return sources.map { pair, groups in
                CarriedLabel(key: pair.key, value: pair.value, groups: groups.sorted { $0.name < $1.name })
            }.sorted { ($0.key, $0.value) < ($1.key, $1.value) }
        }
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

    /// The groups of an organization that carry each of these labels. A label that
    /// none carries is left out.
    static func groups(
        carrying labels: some Collection<IAMPrincipal>, inOrganization organizationID: UUID, on db: any Database
    ) async throws -> [IAMPrincipal: [Membership]] {
        let wanted = labels.filter { $0.type == .label }
        guard !wanted.isEmpty else { return [:] }
        return try await Group.query(on: db).filter(\.$organization.$id == organizationID).sort(\.$name).all()
            .map(Membership.init).reduce(into: [:]) { found, group in
                for label in Set(group.carried.principals(in: organizationID)).intersection(wanted) {
                    found[label, default: []].append(group)
                }
            }
    }

    /// Every name under which a policy, a role or a guardrail can mean a
    /// principal: its own, its groups' and the labels it carries.
    static func identities(of principal: IAMPrincipal, on db: any Database) async throws -> Set<IAMPrincipal> {
        Set(identities(of: principal, in: try await groups(of: [principal], on: db)[principal] ?? []))
    }

    static func identities(of principal: IAMPrincipal, in groups: [Membership]) -> [IAMPrincipal] {
        [principal] + groups.map { IAMPrincipal(type: .group, id: $0.id) }
            + carried(in: groups).flatMap { $1.principals(in: $0) }
    }

    /// The labels that whoever is in these groups carries, by organization.
    static func carried(in groups: [Membership]) -> [UUID: CarriedLabels] {
        groups.reduce(into: [:]) { carried, group in
            guard !group.labels.isEmpty else { return }
            carried[group.organizationID, default: [:]].merge(group.carried) { $0.union($1) }
        }
    }

    /// A group that somebody is in, as access needs it.
    struct Membership: Equatable, Sendable {
        let id: UUID
        let organizationID: UUID
        let name: String
        let labels: [String: String]

        init(_ group: Group) throws {
            id = try group.requireID()
            organizationID = group.$organization.id
            name = group.name
            labels = group.labels
        }

        var carried: CarriedLabels { labels.mapValues { [$0] } }
    }
}

/// A label that somebody or something has through its groups. Several groups can
/// give the same one, or different values of one key.
struct CarriedLabel: Content, Equatable {
    let key: String
    let value: String
    let groups: [Source]

    struct Source: Content, Equatable {
        let id: UUID
        let name: String
    }

    fileprivate struct Pair: Hashable {
        let key: String
        let value: String
    }
}
