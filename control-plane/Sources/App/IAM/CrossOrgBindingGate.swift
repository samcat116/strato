import Fluent
import Foundation
import Vapor

// IAM issue #485: cross-org bindings — the write-time gate and the loud audit.
//
// Cross-org access is allowed via explicit bindings only, and because `forbid`
// always wins in Cedar there is deliberately NO blanket platform forbid on it
// (docs/architecture/iam.md, "Cross-org access"). The controls live here
// instead: writing a binding whose principal is outside the resource's
// organization requires `iam:grantExternal` on the resource side — evaluated
// like every other action, guardrails included, so an org can ceiling it away
// — and the write is loud: a distinct audit event type, plus the `external`
// markers the members and who-can APIs carry.

enum CrossOrgBindingGate {

    /// The root organization of a tree node, from the same ancestor walk the
    /// evaluator's entity slice uses. Nil when the chain does not reach an org
    /// (a global network, or a dangling parent edge) — with no org there is
    /// nothing for a principal to be external *to*, so the gate does not
    /// apply.
    static func rootOrganizationID(of node: IAMNode, on db: any Database) async throws -> UUID? {
        let chain = try await IAMResourceTree.ancestors(of: node, on: db)
        guard let root = chain.last, root.type == .organization else { return nil }
        return root.id
    }

    /// Whether the principal lives outside `organizationID`: a user with no
    /// membership row there, or a group owned by another org. An unresolvable
    /// principal id counts as external — granting to a principal we cannot
    /// place must not slip past the gate.
    static func isExternal(
        principalType: IAMPrincipalType, principalID: UUID, organizationID: UUID, on db: any Database
    ) async throws -> Bool {
        switch principalType {
        case .user:
            let memberships = try await UserOrganization.query(on: db)
                .filter(\.$user.$id == principalID)
                .filter(\.$organization.$id == organizationID)
                .count()
            return memberships == 0
        case .group:
            guard let group = try await Group.find(principalID, on: db) else { return true }
            return group.$organization.id != organizationID
        case .serviceAccount:
            // A service account lives where its project lives (issue #491) —
            // unlike users, it has a home org derived from the tree rather
            // than memberships.
            guard let account = try await ServiceAccount.find(principalID, on: db) else { return true }
            let root = try await rootOrganizationID(
                of: IAMNode(type: .project, id: account.$project.id), on: db)
            return root != organizationID
        case .workload:
            // A VM or sandbox is in its project's org, any other registered
            // workload in the one named on its row; anything unresolvable is
            // external.
            guard let registration = try await WorkloadRegistration.find(principalID, on: db),
                registration.kind == .workload,
                let registrationOrgID = try await registration.currentOrganizationID(on: db)
            else { return true }
            return registrationOrgID != organizationID
        case .label:
            // Which organization a label is in can't be read from its ID. A policy's
            // own are always in it, and `AccessPolicyWriter` doesn't ask.
            return true
        }
    }

    /// Whether a binding for this principal on this node crosses an org
    /// boundary — the question both the write-time gate and the loud-revoke
    /// paths start from.
    static func isCrossOrg(
        principalType: IAMPrincipalType, principalID: UUID, node: IAMNode, on db: any Database
    ) async throws -> Bool {
        guard let organizationID = try await rootOrganizationID(of: node, on: db) else { return false }
        return try await isExternal(
            principalType: principalType, principalID: principalID,
            organizationID: organizationID, on: db)
    }

    /// Gate a proposed grant. When the principal is external to the node's
    /// root org, the actor needs `iam:grantExternal` on the node — through the
    /// evaluator like everything else, so guardrails and custom roles apply.
    ///
    /// Returns whether the grant crosses an org boundary, so the caller can
    /// make the successful write loud with `recordCrossOrgEvent` after its
    /// transaction commits. Call before opening that transaction.
    static func requireGrantPermitted(
        principalType: IAMPrincipalType, principalID: UUID, node: IAMNode, req: Request
    ) async throws -> Bool {
        guard
            try await isCrossOrg(
                principalType: principalType, principalID: principalID, node: node, on: req.db)
        else { return false }
        try await req.authorize(
            "iam:grantExternal", on: node,
            "The principal is outside this resource's organization; granting it a role requires the iam:grantExternal permission on the resource",
            hint: "Whom you named is from outside the organization."
        )
        return true
    }

    /// Record the distinct audit event that makes a cross-org grant (or the
    /// revoke that ends one) visible in the trail. Call after the binding
    /// write commits; audit backends never fail the request.
    static func recordCrossOrgEvent(
        _ type: AuditEventType,
        principalType: IAMPrincipalType,
        principalID: UUID,
        role: String?,
        node: IAMNode,
        req: Request
    ) async {
        var metadata: [String: String] = [
            "principalType": principalType.rawValue,
            "principalId": principalID.uuidString,
        ]
        if let role {
            metadata["role"] = role
        }
        await req.audit.record(
            AuditRecord(
                eventType: type.rawValue,
                userID: req.actingUserID,
                username: req.auditUsername,
                apiKeyID: req.apiKey?.id,
                organizationID: try? await rootOrganizationID(of: node, on: req.db),
                method: req.method.rawValue,
                path: req.url.path,
                resourceType: node.type.rawValue,
                resourceID: node.id.uuidString,
                action: type == .crossOrgGrant ? "iam:grantExternal" : nil,
                sourceIP: req.auditClientIP,
                metadata: metadata.merging(await req.auditActorMetadata()) { $1 }
            ))
    }
}
