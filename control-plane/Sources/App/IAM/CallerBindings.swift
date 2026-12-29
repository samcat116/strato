import Fluent
import Vapor

/// Whose role bindings count as the caller's: a person's own and their groups',
/// or the machine's own.
///
/// Lists use this to narrow a query before the evaluator decides each row, so
/// it only has to find everything the caller could reach. It grants nothing.
struct CallerBindings: Sendable {
    let isSystemAdmin: Bool
    let holders: [IAMPrincipal]

    static func load(on req: Request) async throws -> CallerBindings {
        let principal = try req.requireActingPrincipal()
        guard principal.type == .user else {
            return CallerBindings(isSystemAdmin: false, holders: [principal])
        }
        // Cached for the request (#686): every check this endpoint goes on to
        // make reads the same facts.
        let facts = try await IAMUserFacts.load(userID: principal.id, cache: req.iamCache, on: req.db)
        return CallerBindings(
            isSystemAdmin: facts.isSystemAdmin,
            holders: [principal] + facts.groupIDs.map { IAMPrincipal(type: .group, id: $0) })
    }

    /// The nodes of the given types that the caller's active bindings hang on.
    ///
    /// Deliberately unfiltered by role: which actions a role carries is the
    /// compiled set's business, and a second reading of the role rows here
    /// would be a parallel model. A binding whose role does not grant the
    /// action costs one candidate that the evaluator then denies. Conditioned
    /// bindings are kept for the same reason: the slice loader skips them
    /// (under-granting), and a superset must not anticipate that.
    func nodes(_ types: [IAMNodeType], on db: any Database) async throws -> Set<IAMNode> {
        let bindings = try await RoleBinding.query(on: db)
            .group(.or) { anyHolder in
                for holder in holders {
                    anyHolder.group(.and) { thisHolder in
                        thisHolder.filter(\.$principalType == holder.type.rawValue)
                        thisHolder.filter(\.$principalID == holder.id)
                    }
                }
            }
            .filter(\.$nodeType ~~ types.map(\.rawValue))
            .active()
            .all()
        return Set(
            bindings.compactMap { binding in
                IAMNodeType(rawValue: binding.nodeType).map { IAMNode(type: $0, id: binding.nodeID) }
            })
    }
}

extension Request {
    /// The organizations the caller belongs to. A machine is no member of any,
    /// so for one these are the organizations it has a role on.
    ///
    /// A bound for lists, not a decision: each organization's rows are still
    /// decided one by one.
    func callerOrganizationIDs() async throws -> [UUID] {
        let principal = try requireActingPrincipal()
        if principal.type == .user {
            return try await IAMUserFacts.load(userID: principal.id, cache: iamCache, on: db).organizationIDs
        }
        return try await CallerBindings.load(on: self).nodes([.organization], on: db).map(\.id)
    }
}
