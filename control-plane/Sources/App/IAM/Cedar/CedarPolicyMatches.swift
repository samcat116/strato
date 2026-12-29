import Fluent
import Foundation

// How policies (#2002) reach Cedar. A policy is a row, not policy text: the
// loader finds the ones that name the caller at the resource or above it, the
// engine keeps those that cover the action, and two fixed Cedar policies decide
// from who they name. A thousand policies therefore cost the compiled set
// nothing, and a changed one counts with the next request.
//
// Only a policy with a condition has Cedar text of its own. That text says the
// condition and asks the context whether the row matched.

/// The policies that apply to one check, as the request context carries them.
struct CedarPolicyMatches: Equatable, Sendable {
    /// Policies without a condition.
    let allows: [IAMPolicyMatch]
    let blocks: [IAMPolicyMatch]
    /// Policies whose own Cedar text decides the rest.
    let conditional: Set<UUID>

    /// - Parameter compiled: the policies with a condition, as the compiled set
    ///   knows them. One that it doesn't know, or knows from before an edit that
    ///   matters here, can't be evaluated: it was saved a moment ago, or its text
    ///   no longer validates. An allow then gives nothing, and a block blocks as
    ///   if its condition held.
    init(slice: CedarEntitySlice, action: String, compiled: [UUID: ConditionalPolicyDescriptor]) {
        let allows = slice.allows.filter {
            $0.policy.permissions.covers(action) && slice.labelsFit($0, effect: .allow, action: action)
        }
        let blocks = slice.blocks.filter {
            $0.policy.permissions.covers(action) && slice.labelsFit($0, effect: .block, action: action)
        }
        func decidesItself(_ match: IAMPolicyMatch) -> Bool {
            compiled[match.policy.id]?.decides(match.policy, action: action, for: slice.principal.type) == true
        }
        self.allows = allows.filter { $0.policy.condition == nil }
        self.blocks = blocks.filter { !decidesItself($0) }
        self.conditional = Set((allows + blocks).filter(decidesItself).map(\.policy.id))
    }

    var isEmpty: Bool { allows.isEmpty && blocks.isEmpty && conditional.isEmpty }

    var contextValue: CedarValue {
        .record([
            "allow": Self.names(allows),
            "block": Self.names(blocks),
            "blockEveryone": .bool(blocks.contains(where: \.everyone)),
            "conditional": .set(conditional.map(Self.contextID).sorted().map { .string($0) }),
        ])
    }

    private static func names(_ matches: [IAMPolicyMatch]) -> CedarValue {
        let subjects = matches.reduce(into: Set<IAMPrincipal>()) { $0.formUnion($1.subjects) }
        func set(_ type: IAMPrincipalType) -> CedarValue {
            .set(
                subjects.filter { $0.type == type }.map(\.cedarUID).sorted { $0.id < $1.id }.map { .entity($0) })
        }
        return .record([
            "users": set(.user), "groups": set(.group), "serviceAccounts": set(.serviceAccount),
            "workloads": set(.workload),
        ])
    }

    fileprivate static func contextID(_ id: UUID) -> String { id.uuidString.lowercased() }

    // MARK: - The fixed policies

    private static let allowID = "policies-allow"
    private static let blockID = "policies-block"

    static let fixedPolicies = [
        CedarPolicySource(
            id: allowID,
            text: """
                @id("\(allowID)")
                permit (principal, action, resource)
                when { context has policies }
                when {
                \(namesCaller("allow"))
                };
                """),
        CedarPolicySource(
            id: blockID,
            text: """
                @id("\(blockID)")
                forbid (principal, action, resource)
                when { context has policies }
                when {
                    context.policies.blockEveryone ||
                \(namesCaller("block"))
                };
                """),
    ]

    /// The same type guards as `RoleDescriptor.canonicalPermitText`, for the same
    /// reason. A group matches through a person's group edges; a machine in one is
    /// named itself (`EntitySliceLoader`).
    private static func namesCaller(_ side: String) -> String {
        """
            (principal is User &&
             (principal in context.policies.\(side).users ||
              principal in context.policies.\(side).groups)) ||
            (principal is ServiceAccount &&
             principal in context.policies.\(side).serviceAccounts) ||
            (principal is Workload &&
             principal in context.policies.\(side).workloads)
        """
    }

    /// The decision with the policies behind it in place of the fixed ones, so
    /// that a log or a refusal can name what decided.
    func naming(_ verdict: CedarCheckDecision, policiesByRole: [UUID: Set<UUID>]) -> CedarCheckDecision {
        let rolePolicies = Dictionary(
            uniqueKeysWithValues: policiesByRole.map { (RoleDescriptor.policyID($0.key), $0.value) })
        var ids = Set<String>()
        for id in verdict.determiningPolicyIDs {
            switch id {
            case Self.allowID: ids.formUnion(allows.map { PolicyDescriptor.policyID($0.policy.id) })
            case Self.blockID: ids.formUnion(blocks.map { PolicyDescriptor.policyID($0.policy.id) })
            default:
                ids.insert(id)
                ids.formUnion((rolePolicies[id] ?? []).map(PolicyDescriptor.policyID))
            }
        }
        return CedarCheckDecision(
            allowed: verdict.allowed, determiningPolicyIDs: ids.sorted(),
            evaluationErrors: verdict.evaluationErrors)
    }
}

extension CedarEntitySlice {
    /// Whether a policy that is narrowed by labels applies to this action (#2010).
    /// One that isn't always does.
    fileprivate func labelsFit(_ match: IAMPolicyMatch, effect: AccessPolicyEffect, action: String) -> Bool {
        let narrowing = match.policy.narrowing
        guard narrowing.places[match.place] != nil, let node = chain.first else { return true }
        let carried = match.policy.organizationID.flatMap { self.carried[$0] } ?? [:]
        guard IAMRoleRegistry.asksAboutContents(action, of: node.type) else {
            return narrowing.applies(at: match.place, to: labels, carried: carried)
        }
        // The resource doesn't exist yet, or it is one of many. An allow for only
        // some can't answer that. A block waits for the labels of what is created,
        // which are asked about once more (`authorizedInitialLabels`), and a list
        // leaves out each row that a block covers.
        guard effect == .block, let newLabels else { return false }
        return narrowing.applies(at: match.place, to: newLabels, carried: carried)
    }
}

/// A policy with a condition, as the compiled set holds it.
struct ConditionalPolicyDescriptor: Equatable, Sendable {
    let id: UUID
    let name: String
    let effect: AccessPolicyEffect
    let permissions: [PolicyPermission]
    /// The kinds of caller the policy can match. With just one, its condition may
    /// use what only that kind has, such as `principal.memberOfOrgs`.
    let callers: Set<IAMPrincipalType>
    /// As the policy's row has it.
    let condition: String
    /// See `askingOnlyAboutPeople`.
    private(set) var asksOnlyAboutPeople = false

    /// The policy's Cedar text. The row has decided who, where and what already,
    /// so the text only adds the condition. The action list isn't needed for
    /// that: it keeps the validator from asking about resources that none of
    /// the actions apply to. A job that is only included through a wider
    /// permission isn't listed, so that a condition about that permission
    /// is still true for the job (`IAMRoleRegistry.splitActions`).
    var source: CedarPolicySource {
        let policyID = PolicyDescriptor.policyID(id)
        let principal = callers.count == 1 ? "principal is \(callers.first!.cedarEntityType.rawValue)" : "principal"
        let action =
            if permissions.contains(.everything) {
                "action"
            } else {
                "action in ["
                    + IAMRoleRegistry.allActions.filter(permissions.covers)
                    .filter { IAMRoleRegistry.splitActions[$0] == nil || permissions.contains(.action($0)) }.sorted()
                    .map { "Action::\(CedarText.stringLiteral($0))" }.joined(separator: ", ") + "]"
            }
        let asked =
            switch (asksOnlyAboutPeople, effect) {
            case (false, _): condition
            case (true, .allow): "(principal is User) && (\n\(condition)\n)"
            case (true, .block): "!(principal is User) || (\n\(condition)\n)"
            }
        return CedarPolicySource(
            id: policyID,
            text: """
                @id(\(CedarText.stringLiteral(policyID)))
                \(effect == .allow ? "permit" : "forbid") (\(principal), \(action), resource)
                when {
                    context has policies &&
                    context.policies.conditional.contains(\(CedarText.stringLiteral(CedarPolicyMatches.contextID(id))))
                }
                when {
                \(asked)
                };
                """)
    }

    /// The same policy with its condition asked only about people, for one from when
    /// a group held nobody else (#2007). Such a condition may use what only a person
    /// has. A machine then gets nothing from an allow, and a block holds for it
    /// whatever the condition says.
    var askingOnlyAboutPeople: ConditionalPolicyDescriptor {
        var policy = self
        policy.asksOnlyAboutPeople = true
        return policy
    }

    /// Whether this text says what the policy says now, as far as this action and
    /// caller go. An edit counts at once, and the text is only compiled again
    /// afterwards, on every server.
    func decides(_ policy: IAMPolicyFact, action: String, for caller: String) -> Bool {
        condition == policy.condition && permissions.covers(action)
            && callers.contains { $0.cedarEntityType.rawValue == caller }
    }

    /// The callers a policy that names these principals can match. Anyone can be
    /// in a group, and so carry its labels.
    static func callers(naming principals: some Sequence<IAMPrincipalType>, everyone: Bool) -> Set<IAMPrincipalType> {
        let principals = Set(principals)
        return everyone || !principals.isDisjoint(with: [.group, .label])
            ? [.user, .serviceAccount, .workload] : principals
    }

    static func all(on db: any Database) async throws -> [ConditionalPolicyDescriptor] {
        let policies = try await AccessPolicy.query(on: db).filter(\.$condition != nil).all()
        guard !policies.isEmpty else { return [] }
        let ids = try policies.map { try $0.requireID() }
        var named: [UUID: Set<IAMPrincipalType>] = [:]
        for binding in try await RoleBinding.query(on: db).filter(\.$policyID ~~ ids).all() {
            guard let policyID = binding.policyID, let type = IAMPrincipalType(rawValue: binding.principalType)
            else { continue }
            named[policyID, default: []].insert(type)
        }
        for entry in try await AccessPolicyEntry.query(on: db)
            .filter(\.$policyID ~~ ids).filter(\.$kind == .who).all()
        {
            guard let type = IAMPrincipalType(rawValue: entry.entityType) else { continue }
            named[entry.policyID, default: []].insert(type)
        }
        return try policies.compactMap { policy in
            guard let condition = policy.condition else { return nil }
            let id = try policy.requireID()
            return ConditionalPolicyDescriptor(
                id: id, name: policy.name, effect: policy.effect,
                permissions: policy.permissions.map(PolicyPermission.init),
                callers: callers(naming: named[id] ?? [], everyone: policy.everyone), condition: condition)
        }.sorted { $0.id.uuidString < $1.id.uuidString }
    }
}
