import Fluent
import Foundation
import Vapor

/// Keeps a copy of each block policy in the guardrail table (#2002).
///
/// A server from before policies doesn't know them. While both kinds run during
/// an upgrade, it enforces the block through this copy. Newer servers skip the
/// copies everywhere: they decide from the policy itself.
///
/// The copy has no end date, because guardrails have none. An older server
/// keeps enforcing it after the policy has ended.
///
/// Nor has it labels (#2010), which an older server can't look up. It blocks at
/// the whole place, and everyone where the policy names people by label: too much
/// until the upgrade is done, and never too little.
enum PolicyBlockMirror {
    /// Writes the copies of a block again, one for each place. The caller bumps
    /// the policy-set version, since an older server compiles guardrails.
    static func write(
        _ policy: AccessPolicy, names: AccessPolicyStore.Names, engine: any CedarEngine, on db: any Database
    ) async throws {
        let policyID = try policy.requireID()
        try await Guardrail.query(on: db).filter(\.$policyID == policyID).delete()

        let chains = try await IAMResourceTree.resolve(Array(names.places), on: db)
        let schemaText = CedarSchemaBuilder.schemaText(roles: try await RoleStore.allDescriptors(on: db))
        for place in names.places {
            // A guardrail hangs on a container and may cover one resource in it.
            guard
                let container = chains[place]?.chain.first(where: {
                    GuardrailStore.attachableNodeTypes.contains($0.type)
                })
            else { continue }
            let id = UUID()
            let source = CedarPolicySource(
                id: GuardrailRendering.policyID(id), text: text(policy, names: names, place: place, guardrailID: id))
            // A copy that doesn't validate would leave older servers without the
            // block and nobody would know.
            if let issue = engine.policyIssue(schemaText: schemaText, policy: source) {
                throw Abort(.badRequest, reason: "The block can't be kept for servers still being upgraded: \(issue)")
            }
            let copy = Guardrail(
                id: id, name: "policy-\(id.uuidString.lowercased())",
                description: "Copy of the policy '\(policy.name)'", nodeType: container.type, nodeID: container.id,
                actions: [GuardrailActions.wildcard], principalMatch: .any, resourceMatch: .any,
                cedarText: source.text, authored: true, createdBy: policy.createdBy)
            copy.policyID = policyID
            try await copy.create(on: db)
        }
    }

    static func text(
        _ policy: AccessPolicy, names: AccessPolicyStore.Names, place: IAMNode, guardrailID: UUID
    ) -> String {
        let everyone = policy.everyone || names.who.contains { $0.type == .label }
        let except = names.except.filter { $0.type != .label }
        let callers = ConditionalPolicyDescriptor.callers(naming: names.who.map(\.type), everyone: everyone)
        let principal = callers.count == 1 ? "principal is \(callers.first!.cedarEntityType.rawValue)" : "principal"
        var text = """
            @id(\(CedarText.stringLiteral(GuardrailRendering.policyID(guardrailID))))
            forbid (\(principal), \(actions(policy.permissions.map(PolicyPermission.init))), resource in \(place.cedarUID.cedarLiteral))
            """
        if !everyone { text += "\nwhen { \(matching(names.who)) }" }
        if !except.isEmpty { text += "\nunless { \(matching(except)) }" }
        if let condition = policy.condition { text += "\nwhen {\n\(condition)\n}" }
        return text + ";"
    }

    /// The type guard makes the comparison valid for every kind of caller.
    private static func matching(_ principals: Set<IAMPrincipal>) -> String {
        Dictionary(grouping: principals) { $0.type == .group ? IAMPrincipalType.user : $0.type }
            .sorted { $0.key.rawValue < $1.key.rawValue }
            .map { caller, members in
                let named = members.map(\.cedarUID.cedarLiteral).sorted()
                    .map { "principal in \($0)" }.joined(separator: " || ")
                return "(principal is \(caller.cedarEntityType.rawValue) && (\(named)))"
            }
            .joined(separator: " || ")
    }

    private static func actions(_ permissions: [PolicyPermission]) -> String {
        if permissions.contains(.everything) { return "action" }
        var names = Set<String>()
        for permission in permissions {
            if case .service(let service) = permission {
                names.insert(CedarSchemaBuilder.serviceGroupName(service))
            } else {
                // An older server drops a text with an action it doesn't know, and
                // asks for the wider permission where this one asks for the job.
                names.formUnion(permission.actions.map { IAMRoleRegistry.splitActions[$0] ?? $0 })
            }
        }
        return "action in ["
            + names.sorted().map { "Action::\(CedarText.stringLiteral($0))" }.joined(separator: ", ") + "]"
    }
}
