import Fluent
import Foundation
import Vapor

/// What a policy does next to the ones that exist: which blocks take from an
/// allow, and which allows a block takes from (#2002).
///
/// It compares names, places and permissions, and doesn't evaluate conditions or
/// the labels that narrow a place.
/// Cedar decides each request.
struct AccessPolicyReport: Sendable {
    struct Related: Sendable {
        let id: UUID
        let name: String
        /// The permissions that both name.
        let actions: [String]
        /// Whether the other policy has a condition or is narrowed by labels, which
        /// decides whether it counts.
        let conditional: Bool
        /// Where the other policy applies, for deciding whether the reader may see it.
        let places: Set<IAMNode>
    }

    /// How many people the policy names, directly or through a group or label. Nil when it
    /// is for everyone.
    let people: Int?
    let machines: Int?
    let related: [Related]

    static func make(
        for draft: AccessPolicyDraft, id: UUID?, organizationID: UUID?, on db: any Database
    ) async throws -> AccessPolicyReport {
        // Every block in the installation takes from a system admin. Listing them
        // all would say nothing.
        guard let organizationID else {
            let people = draft.names.who.count { $0.type == .user }
            return AccessPolicyReport(people: people, machines: draft.names.who.count - people, related: [])
        }
        let actions = Self.actions(of: draft.permissions)
        var others = try await AccessPolicy.query(on: db)
            .filter(\.$organizationID == organizationID)
            .filter(\.$effect == (draft.effect == .allow ? .block : .allow))
            .group(.or) { active in
                active.filter(\.$endsAt == nil)
                active.filter(\.$endsAt > Date())
            }
            .all()
        others.removeAll { $0.id == id }

        var shared: [UUID: Set<String>] = [:]
        for policy in others {
            shared[try policy.requireID()] = Self.actions(of: policy.permissions).intersection(actions)
        }
        others.removeAll { $0.id.map { shared[$0]?.isEmpty != false } ?? true }
        let names = try await AccessPolicyStore.names(of: others.compactMap(\.id), on: db)
        let chains = try await IAMResourceTree.resolve(
            Array(names.values.reduce(into: draft.names.places) { $0.formUnion($1.places) }), on: db
        ).mapValues { Set($0.chain) }
        let callers = try await Callers(
            naming: names.values.reduce(into: draft.names.who.union(draft.names.except)) {
                $0.formUnion($1.who)
                $0.formUnion($1.except)
            }, organizationID: organizationID, on: db)
        let own = callers.reached(by: draft.names, everyone: draft.everyone)

        var related: [Related] = []
        for policy in others {
            guard let policyID = policy.id, let theirs = names[policyID],
                Self.meet(draft.names.places, theirs.places, chains: chains),
                own.meets(callers.reached(by: theirs, everyone: policy.everyone))
            else { continue }
            related.append(
                Related(
                    id: policyID, name: policy.name, actions: (shared[policyID] ?? []).sorted(),
                    conditional: policy.condition != nil || !theirs.narrowing.places.isEmpty,
                    places: theirs.places))
        }
        let named = callers.members(of: draft.names.who)
        return AccessPolicyReport(
            people: draft.everyone ? nil : named.count { $0.type == .user },
            machines: draft.everyone ? nil : named.count { $0.type != .user && $0.type != .group && $0.type != .label },
            related: related.sorted { ($0.name, $0.id.uuidString) < ($1.name, $1.id.uuidString) })
    }

    /// Every action a policy covers.
    static func actions(of permissions: [String]) -> Set<String> {
        if permissions.contains(SystemAdmins.permission) { return IAMRoleRegistry.allActions }
        return IAMRoleRegistry.allActions.filter(permissions.map(PolicyPermission.init).covers)
    }

    /// One of the places is in one of the others, or the other way round.
    private static func meet(_ a: Set<IAMNode>, _ b: Set<IAMNode>, chains: [IAMNode: Set<IAMNode>]) -> Bool {
        a.contains { chains[$0]?.isDisjoint(with: b) == false }
            || b.contains { chains[$0]?.isDisjoint(with: a) == false }
    }

    /// Who is behind the names: the members of groups and of the groups that carry a
    /// label, and the rest as themselves.
    private struct Callers {
        private let membersByGroup: [UUID: Set<IAMPrincipal>]
        private let groupsByLabel: [IAMPrincipal: Set<IAMPrincipal>]

        init(naming principals: Set<IAMPrincipal>, organizationID: UUID, on db: any Database) async throws {
            groupsByLabel = try await GroupMembers.groups(
                carrying: principals, inOrganization: organizationID, on: db
            ).mapValues { Set($0.map { IAMPrincipal(type: .group, id: $0.id) }) }
            membersByGroup = try await GroupMembers.members(
                of: groupsByLabel.values.reduce(into: principals) { $0.formUnion($1) }
                    .filter { $0.type == .group }.map(\.id), on: db)
        }

        /// A group counts as itself too, so that two policies for one empty group
        /// still meet. So does a label.
        func members(of names: Set<IAMPrincipal>) -> Set<IAMPrincipal> {
            let named = names.reduce(into: names) { $0.formUnion(groupsByLabel[$1] ?? []) }
            return named.reduce(into: named) { $0.formUnion($1.type == .group ? membersByGroup[$1.id] ?? [] : []) }
        }

        func reached(by names: AccessPolicyStore.Names, everyone: Bool) -> Reached {
            let except = members(of: names.except)
            return everyone
                ? .everyone(except: except) : .only(members(of: names.who).subtracting(except))
        }
    }

    private enum Reached {
        case only(Set<IAMPrincipal>)
        case everyone(except: Set<IAMPrincipal>)

        func meets(_ other: Reached) -> Bool {
            switch (self, other) {
            case (.only(let a), .only(let b)): !a.isDisjoint(with: b)
            case (.only(let a), .everyone(let except)), (.everyone(let except), .only(let a)):
                !a.isSubset(of: except)
            case (.everyone, .everyone): true
            }
        }
    }
}
