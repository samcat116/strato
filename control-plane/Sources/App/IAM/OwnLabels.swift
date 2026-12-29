import Fluent
import Vapor

/// The labels that somebody carries through their groups, which they may also give
/// to what they create (#2012).
///
/// Creating something gives no access to it, and changing labels takes a permission
/// that only admins have. Without this, somebody in the Payments team could create
/// a VM that their own team's policy doesn't cover.
enum OwnLabels {
    /// What `principal` carries in the organization that `node` belongs to.
    static func carried(
        by principal: IAMPrincipal, for node: IAMNode, cache: IAMRequestCache? = nil, on db: any Database
    ) async throws -> CarriedLabels {
        let chain = try await IAMResourceTree.resolve(node, cache: cache, on: db).chain
        guard let organization = chain.first(where: { $0.type == .organization }) else { return [:] }
        let groups = try await GroupMembers.groups(of: [principal], on: db)[principal] ?? []
        return GroupMembers.carried(in: groups)[organization.id] ?? [:]
    }

    /// The keys that give access to something new in `node`: those of policies that
    /// allow something there and are narrowed by one of these labels. A block only
    /// takes away from what has the label.
    static func keys(of carried: CarriedLabels, matchedIn node: IAMNode, on db: any Database) async throws -> Set<
        String
    > {
        let chain = try await IAMResourceTree.resolve(node, on: db).chain
        guard !carried.isEmpty, let organization = chain.first(where: { $0.type == .organization }) else { return [] }
        let policies = try await AccessPolicy.query(on: db)
            .filter(\.$organizationID == organization.id).filter(\.$effect == .allow).filter(\.$labels != nil).all()
        return policies.reduce(into: []) { keys, policy in
            guard policy.endsAt.map({ $0 > Date() }) ?? true else { return }
            for place in policy.labels?.places ?? [] where chain.contains(IAMNode(type: place.type, id: place.id)) {
                keys.formUnion(place.same.filter { carried[$0] != nil })
                keys.formUnion(
                    place.labels.filter { label in
                        carried[label.key].map { label.value.map($0.contains) ?? true } ?? false
                    }.map(\.key))
            }
        }
    }
}

extension Request {
    /// Which of `labels` the caller may give to something new in `container` without
    /// the label permission: those they carry with the same value.
    func ownLabels(among labels: [String: String], in container: IAMNode) async throws -> Set<String> {
        let carried = try await OwnLabels.carried(
            by: requireActingPrincipal(), for: container, cache: iamCache, on: db)
        return Set(labels.filter { carried[$0.key]?.contains($0.value) == true }.keys)
    }
}
