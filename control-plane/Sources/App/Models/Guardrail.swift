import Fluent
import Foundation
import Vapor

/// A tier-2 guardrail: a ceiling on what tier-3 grants can reach beneath a
/// tree node (docs/architecture/iam.md).
///
/// Guardrails attach to containers (org / folder / project), inherit downward,
/// and **intersect** — every ceiling in the ancestry chain applies, and a
/// nearer one never overrides a farther one. There is no "nearest wins" rule
/// because ceilings only subtract: letting a child node relax an ancestor's
/// ceiling would make it a grant, which is exactly what tier 2 must not be.
///
/// **The table stores forbids and nothing else.** `effect` exists so the row
/// says what it is rather than leaving it implied, but it is a constant: see
/// `GuardrailEffect`, which has one case, and the check constraint the
/// migration adds on Postgres.
///
/// As with `RoleBinding`, `node_id` carries no foreign key — it points at
/// several tables, discriminated by `node_type`.
/// Safety: this mutable Fluent model stays inside one logical operation; child tasks
/// receive IDs or immutable snapshots and reload their own instance.
final class Guardrail: Model, @unchecked Sendable {
    static let schema = "iam_guardrails"

    @ID(key: .id)
    var id: UUID?

    /// Slug, unique per attach node. It appears in the write-time ceiling
    /// report a grant comes back with (`folder/engineering/no-prod-for-contractors`)
    /// and in the eval-time denial, so it is user-facing prose, not an
    /// internal handle.
    @Field(key: "name")
    var name: String

    /// Why the ceiling exists. A denial names the guardrail; this is what makes
    /// the name mean something to whoever hits it.
    @OptionalField(key: "description")
    var description: String?

    @Field(key: "node_type")
    var nodeType: String

    @Field(key: "node_id")
    var nodeID: UUID

    /// Always `forbid`. See the type note above.
    @Field(key: "effect")
    var effect: String

    /// The Cedar `forbid` this guardrail compiles to — the compiled source of
    /// truth since #610. For a matcher-built row (`authored == false`) it is
    /// generated from the matchers below and they stay canonical; for an
    /// authored row (`authored == true`) an admin wrote it directly and the
    /// matchers are inert placeholders. The policy-set cache compiles this
    /// verbatim under `guardrail-<id>`, exactly like an authored policy.
    ///
    /// Optional only for rows written before #610's migration: the cache falls
    /// back to regenerating from the matchers for a null, and the boot backfill
    /// populates it. Every write since #610 sets it.
    @OptionalField(key: "cedar_text")
    var cedarText: String?

    /// Whether this row's forbid was hand-authored (`true`) or assembled from
    /// the matcher vocabulary (`false`). Decides whether the matcher columns
    /// describe the row and whether the write-time check reads them or the
    /// stored text.
    @Field(key: "authored")
    var authored: Bool

    /// Canonicalized action patterns: exact actions, `service:*`, or `*`.
    /// Canonical for a matcher-built row; a placeholder (`["*"]`) for an
    /// authored one.
    @Field(key: "actions")
    var actions: [String]

    @Field(key: "principal_match_kind")
    var principalMatchKind: String

    /// The user or group id, for the match kinds that name one.
    @OptionalField(key: "principal_match_id")
    var principalMatchID: UUID?

    @Field(key: "resource_match_kind")
    var resourceMatchKind: String

    /// The environment name, for the match kinds that carry a value.
    @OptionalField(key: "resource_match_value")
    var resourceMatchValue: String?

    /// Disabled guardrails stay in the table but stop applying. Ceilings get
    /// switched off to unblock an incident far more often than they get
    /// deleted, and the row is the audit trail of what was in force.
    @Field(key: "enabled")
    var enabled: Bool

    @OptionalField(key: "created_by")
    var createdBy: UUID?

    /// The policy this row is a copy of, for servers from before policies
    /// (#2002). Only the policy decides here, and only the policy can be changed.
    @OptionalField(key: "policy_id")
    var policyID: UUID?

    @Timestamp(key: "created_at", on: .create)
    var createdAt: Date?

    @Timestamp(key: "updated_at", on: .update)
    var updatedAt: Date?

    init() {}

    init(
        id: UUID? = nil,
        name: String,
        description: String? = nil,
        nodeType: IAMNodeType,
        nodeID: UUID,
        actions: [String],
        principalMatch: GuardrailPrincipalMatch,
        resourceMatch: GuardrailResourceMatch,
        cedarText: String? = nil,
        authored: Bool = false,
        enabled: Bool = true,
        createdBy: UUID? = nil
    ) {
        self.id = id
        self.name = name
        self.description = description
        self.nodeType = nodeType.rawValue
        self.nodeID = nodeID
        self.effect = GuardrailEffect.forbid.rawValue
        self.actions = actions
        self.principalMatchKind = principalMatch.kind.rawValue
        self.principalMatchID = principalMatch.subjectID
        self.resourceMatchKind = resourceMatch.kind.rawValue
        self.resourceMatchValue = resourceMatch.value
        self.cedarText = cedarText
        self.authored = authored
        self.enabled = enabled
        self.createdBy = createdBy
    }
}

extension Guardrail {
    /// The node this ceiling hangs on. Nil only if the stored discriminator is
    /// not a type we know — an unreadable row, which `GuardrailStore` treats as
    /// a hard error rather than an absent ceiling.
    var node: IAMNode? {
        guard let type = IAMNodeType(rawValue: nodeType) else { return nil }
        return IAMNode(type: type, id: nodeID)
    }

    /// The typed principal-side constraint.
    func principalMatch() throws -> GuardrailPrincipalMatch {
        guard let kind = GuardrailPrincipalMatchKind(rawValue: principalMatchKind) else {
            throw GuardrailError.missingSubjectID(principalMatchKind)
        }
        return try GuardrailPrincipalMatch.from(kind: kind, subjectID: principalMatchID)
    }

    /// The typed resource-side constraint.
    func resourceMatch() throws -> GuardrailResourceMatch {
        guard let kind = GuardrailResourceMatchKind(rawValue: resourceMatchKind) else {
            throw GuardrailError.missingMatchValue(resourceMatchKind)
        }
        return try GuardrailResourceMatch.from(kind: kind, value: resourceMatchValue)
    }

    /// Which side of the forbid carries the constraint, for display. Both
    /// sides can be constrained at once ("contractors may not touch prod"),
    /// which is why this is derived rather than a stored discriminator that
    /// could disagree with the matches beside it.
    var shape: String {
        let principalConstrained = principalMatchKind != GuardrailPrincipalMatchKind.any.rawValue
        let resourceConstrained = resourceMatchKind != GuardrailResourceMatchKind.any.rawValue
        switch (principalConstrained, resourceConstrained) {
        case (true, true): return "principal+resource"
        case (true, false): return "principal"
        case (false, true): return "resource"
        case (false, false): return "unconditional"
        }
    }
}
