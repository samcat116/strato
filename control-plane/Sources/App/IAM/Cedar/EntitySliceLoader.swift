import Fluent
import Foundation
import SQLKit
import Vapor

// IAM phase 3 (issue #480): the entity-slice loader.
//
// **This is the security-critical component of the Cedar integration.** Cedar
// only knows what it is given: a missing edge here is an authorization bug —
// a false deny for permits, or worse, a false ALLOW where a guardrail's
// evidence (a group parent edge, an org membership, an environment attribute)
// failed to load. It gets the heaviest test investment in the system
// (`EntitySliceLoaderTests`, including the cross-check of slice-derived
// decisions against an independent hand-simulation of the static policies).

/// The flattened role grants for one check: which users and groups hold each
/// role (by role-definition row id) on the target resource or anything above
/// it, from the active, unconditioned `role_bindings` along the ancestor
/// chain.
struct CedarRoleGrants: Equatable, Sendable {
    private(set) var users: [UUID: Set<UUID>] = [:]
    private(set) var groups: [UUID: Set<UUID>] = [:]
    private(set) var serviceAccounts: [UUID: Set<UUID>] = [:]
    private(set) var workloads: [UUID: Set<UUID>] = [:]

    mutating func addUser(_ id: UUID, roleID: UUID) {
        users[roleID, default: []].insert(id)
    }

    mutating func addGroup(_ id: UUID, roleID: UUID) {
        groups[roleID, default: []].insert(id)
    }

    mutating func addServiceAccount(_ id: UUID, roleID: UUID) {
        serviceAccounts[roleID, default: []].insert(id)
    }

    mutating func addWorkload(_ id: UUID, roleID: UUID) {
        workloads[roleID, default: []].insert(id)
    }

    func users(for roleID: UUID) -> Set<UUID> { users[roleID] ?? [] }
    func groups(for roleID: UUID) -> Set<UUID> { groups[roleID] ?? [] }
    func serviceAccounts(for roleID: UUID) -> Set<UUID> { serviceAccounts[roleID] ?? [] }
    func workloads(for roleID: UUID) -> Set<UUID> { workloads[roleID] ?? [] }

    /// The role ids the chain's bindings named — for logging what a stale
    /// schema dropped.
    var roleIDs: Set<UUID> {
        Set(users.keys).union(groups.keys).union(serviceAccounts.keys).union(workloads.keys)
    }

    /// The `Grants` record for `context.grants`: one field pair for **every**
    /// role the compiled schema declares (they are required fields — empty
    /// sets when no binding matched), and nothing else — a field the schema
    /// doesn't know fails strict validation for the whole request. Grants for
    /// a role id outside `roleIDs` (a role created seconds ago that this
    /// replica hasn't recompiled for, or deleted out from under a binding)
    /// are dropped: under-grant, never over-grant, converging on the next
    /// version nudge or 30s re-read.
    func contextValue(roleIDs: Set<UUID>) -> CedarValue {
        func set(_ ids: Set<UUID>, type: CedarEntityType) -> CedarValue {
            .set(
                ids
                    .map { CedarEntityUID(type: type, id: $0) }
                    .sorted { $0.id < $1.id }
                    .map { .entity($0) })
        }
        var fields: [String: CedarValue] = [:]
        for roleID in roleIDs {
            fields[RoleDescriptor.grantsUsersField(roleID)] = set(users(for: roleID), type: .user)
            fields[RoleDescriptor.grantsGroupsField(roleID)] = set(groups(for: roleID), type: .group)
            fields[RoleDescriptor.grantsServiceAccountsField(roleID)] = set(
                serviceAccounts(for: roleID), type: .serviceAccount)
            fields[RoleDescriptor.grantsWorkloadsField(roleID)] = set(workloads(for: roleID), type: .workload)
        }
        return .record(fields)
    }
}

/// One applicable role binding as slice assembly consumes it: the subject it
/// grants to (the checked principal itself, or one of its groups), the role it
/// names, and whether a `condition` document restricts it. A value snapshot of
/// the row — not the model — so the request cache (#735) can hold a
/// principal's bindings at a node across the several distinct authorizations
/// one request makes.
struct IAMBindingFact: Equatable, Sendable {
    let subject: IAMPrincipal
    /// What the row gives by itself, or through its policy's custom role.
    let roleID: UUID
    let conditioned: Bool
    /// The policy the row belongs to, which decides what it gives.
    let policy: IAMPolicyFact?
}

/// What a check needs from a policy row (#2002).
struct IAMPolicyFact: Equatable, Sendable {
    let id: UUID
    let permissions: [PolicyPermission]
    /// Whether a Cedar condition must hold too. The condition itself is in the
    /// compiled set.
    let conditional: Bool
    /// Whether a custom role decides the permissions.
    let usesCustomRole: Bool
    /// Whose groups' labels count for it.
    let organizationID: UUID?
    let narrowing: PolicyNarrowing

    init(
        id: UUID, permissions: [PolicyPermission], conditional: Bool = false, usesCustomRole: Bool = false,
        organizationID: UUID? = nil, narrowing: PolicyNarrowing = PolicyNarrowing()
    ) {
        self.id = id
        self.permissions = permissions
        self.conditional = conditional
        self.usesCustomRole = usesCustomRole
        self.organizationID = organizationID
        self.narrowing = narrowing
    }

    init(_ policy: AccessPolicy) throws {
        self.init(
            id: try policy.requireID(), permissions: policy.permissions.map(PolicyPermission.init),
            conditional: policy.condition != nil, usesCustomRole: policy.customRoleID != nil,
            organizationID: policy.organizationID, narrowing: policy.labels?.narrowing ?? PolicyNarrowing())
    }
}

/// A block set at one place. Of the names in it, only those of the callers that it
/// was read for.
struct IAMBlockFact: Equatable, Sendable {
    let policy: IAMPolicyFact
    let everyone: Bool
    let who: Set<IAMPrincipal>
    let except: Set<IAMPrincipal>

    /// Which of a caller's identities (itself, its groups and its labels) this
    /// blocks, or nil when it leaves the caller alone.
    func match(_ subjects: [IAMPrincipal], at place: IAMNode) -> IAMPolicyMatch? {
        guard except.isDisjoint(with: subjects) else { return nil }
        let named = who.intersection(subjects)
        guard everyone || !named.isEmpty else { return nil }
        return IAMPolicyMatch(policy: policy, place: place, everyone: everyone, subjects: named)
    }
}

/// A policy that names the caller, on the resource or above it. Whether it is
/// about the action being checked, and whether the labels fit, is decided per
/// action (`CedarPolicyMatches`).
struct IAMPolicyMatch: Equatable, Sendable {
    let policy: IAMPolicyFact
    let place: IAMNode
    let everyone: Bool
    /// The caller's own identity or its groups, as the policy names them.
    let subjects: Set<IAMPrincipal>
}

/// Everything one authorization check hands to Cedar: the principal and
/// resource entities (with hierarchy and attributes) and the flattened grants
/// destined for the request context.
struct CedarEntitySlice: Equatable, Sendable {
    let principal: CedarEntityUID
    let resource: CedarEntityUID
    /// The resource's ancestor chain, leaf first — the same walk the entity
    /// parent edges encode, kept in tree vocabulary so callers (the decision
    /// log) can name the containing organization without re-walking the tree.
    let chain: [IAMNode]
    /// The entity store for this check, sorted by (type, id).
    var entities: [CedarEntity]
    let grants: CedarRoleGrants
    /// Bindings along the chain that carried a `condition` document. The
    /// condition vocabulary is not compiled, and flattening a conditioned
    /// binding as if it were unconditional would turn a restricted grant into
    /// an open one — so they are skipped, which can only under-grant, and
    /// counted so the caller can log them.
    ///
    /// Since STR-108 the database constraint refuses to store one, so this
    /// stays zero; the skip remains
    /// as defence in depth for a row written against an older schema, and as
    /// the reason a future condition implementation cannot stop at the writer.
    let skippedConditionedBindings: Int
    /// The policies that name the caller at this resource or above it (#2002).
    var allows: [IAMPolicyMatch] = []
    var blocks: [IAMPolicyMatch] = []
    /// The policies behind the grants of each custom role, so that a decision
    /// can name them.
    var policiesByRole: [UUID: Set<UUID>] = [:]
    /// Whether the ancestor chain reached its root. A truncated chain (an
    /// orphaned intermediate node, a scopeless legacy site) under-grants
    /// harmlessly for tier 3 — but it is fail-*open* for tier-2 guardrails: a
    /// `forbid (… resource in Organization::"X")` silently stops matching the
    /// moment the parent edges no longer reach X, while an in-chain binding
    /// still fires its permit. The authorizer denies outright when this is
    /// false; a ceiling that "usually" applies is not a ceiling.
    let chainComplete: Bool
    /// The resource's own labels.
    let labels: [String: String]
    /// What the caller carries, by organization.
    let carried: [UUID: CarriedLabels]
    /// The labels that the request asks for, if it says any.
    private(set) var newLabels: [String: String]?

    init(
        principal: CedarEntityUID, resource: CedarEntityUID, chain: [IAMNode], entities: [CedarEntity],
        grants: CedarRoleGrants, skippedConditionedBindings: Int, allows: [IAMPolicyMatch] = [],
        blocks: [IAMPolicyMatch] = [], policiesByRole: [UUID: Set<UUID>] = [:], chainComplete: Bool,
        labels: [String: String] = [:], carried: [UUID: CarriedLabels] = [:]
    ) {
        self.principal = principal
        self.resource = resource
        self.chain = chain
        self.entities = entities
        self.grants = grants
        self.skippedConditionedBindings = skippedConditionedBindings
        self.allows = allows
        self.blocks = blocks
        self.policiesByRole = policiesByRole
        self.chainComplete = chainComplete
        self.labels = labels
        self.carried = carried
    }

    /// The slice for a request that creates something with these labels, or
    /// gives the resource these. An empty set is told too, so that a policy can
    /// ask for a label.
    func asking(for newLabels: [String: String]) -> CedarEntitySlice {
        var slice = self
        slice.entities.append(CedarEntity(uid: .newLabels, attrs: [:], parents: [], labels: newLabels))
        slice.newLabels = newLabels
        return slice
    }

    /// The entity store in Cedar's entities JSON format.
    func entitiesJSON() throws -> String {
        try CedarText.json(entities)
    }

    /// The request context carrying the grants, shaped to the compiled
    /// schema: `roleIDs` is the caller's `Built.roleIDs`. Ambient conditions
    /// (`mfa`, `sourceIP`) belong to the request rather than the slice and
    /// would merge in at check time; nothing wires the ambient half yet, which
    /// is why conditioned bindings are skipped and counted rather than
    /// evaluated (and, since STR-108, refused at write time).
    ///
    /// `credentialRestricted` is the first of those request-side attributes to
    /// be wired (STR-115). It is emitted only when *true* — an unrestricted
    /// request builds the same one-key record it always did, which is what
    /// makes "restrictions changed nothing for credentials that have none" a
    /// property you can assert rather than a claim.
    ///
    /// `policies` is likewise only there when one matched.
    func baseContextValue(
        roleIDs: Set<UUID>, credentialRestricted: Bool = false, policies: CedarPolicyMatches? = nil
    ) -> CedarValue {
        var fields: [String: CedarValue] = ["grants": grants.contextValue(roleIDs: roleIDs)]
        if let policies, !policies.isEmpty {
            fields["policies"] = policies.contextValue
        }
        if credentialRestricted {
            fields["credentialRestricted"] = .bool(true)
        }
        if newLabels != nil {
            fields["newLabels"] = .entity(.newLabels)
        }
        return .record(fields)
    }
}

/// One question a batch asks: which principal, on which node.
///
/// The action is not part of it — grants are role-shaped and action resolution
/// happens in the policy set, so one slice serves any action on a node. A batch
/// therefore shares its action, and callers with mixed actions group by action
/// (the request cache makes the second group's chains and memberships free).
struct IAMCheckTarget: Hashable, Sendable {
    let principal: IAMPrincipal
    let node: IAMNode

    init(principal: IAMPrincipal, node: IAMNode) {
        self.principal = principal
        self.node = node
    }
}

enum EntitySliceLoader {

    /// Gather the slice for "may `userID` act on `node`?".
    ///
    /// One shared function on purpose: every check, whatever the action, loads
    /// through here — the resource's ancestor chain (with parent edges, so
    /// `in` walks the same tree `IAMResourceTree` does), the principal's group
    /// memberships and org memberships (cross-org principals included — the
    /// chain's org is not a filter), and the applicable bindings along the
    /// chain.
    ///
    /// The action is deliberately not a parameter. Grants are role-shaped and
    /// action resolution happens in the policy set, so one slice serves any
    /// action on the node — and there is no per-action code path here to get
    /// out of sync.
    static func load(
        userID: UUID, node: IAMNode, cache: IAMRequestCache? = nil, on db: any Database
    ) async throws -> CedarEntitySlice {
        try await load(principal: .user(userID), node: node, cache: cache, on: db)
    }

    /// Gather the slice for "may `principal` act on `node`?" — the typed form
    /// covering machine principals (issue #491). A machine is in groups like a
    /// person (#2007), but a member of no organization: its grants are its own
    /// bindings and those of its groups along the chain.
    /// - Parameter action: the action being checked, when the caller knows it.
    ///   Only used to decide whether to compute attributes expensive enough to
    ///   be worth skipping when no policy could read them (today: the agent
    ///   foreign-workload inventory). Passing nil simply omits those.
    /// - Parameter cache: the request-scoped cache (#686, #735). The
    ///   principal's memberships, the resource's ancestor chain, and the
    ///   principal's bindings at each chain node are the same for every check
    ///   in a request, so they are loaded once and reused; passing nil loads
    ///   everything, which is what callers outside a request do.
    static func load(
        principal: IAMPrincipal, node: IAMNode, action: String? = nil,
        cache: IAMRequestCache? = nil, on db: any Database
    ) async throws -> CedarEntitySlice {
        let target = IAMCheckTarget(principal: principal, node: node)
        guard let slice = try await load([target], action: action, cache: cache, on: db)[target] else {
            // Unreachable: the batch is total over its inputs. Failing closed
            // beats a force-unwrap in the security-critical path.
            throw Abort(.internalServerError, reason: "Authorization entity slice unavailable")
        }
        return slice
    }

    /// Gather the slices for a whole batch of questions (#687).
    ///
    /// The single-target forms above are batches of one, so there is exactly
    /// one place that reads the database for a slice. What batching buys is
    /// that every read here is set-based: the ancestor chains resolve in one
    /// lockstep walk, the principals' memberships in three queries however many
    /// principals there are, and the bindings along every chain in a single
    /// query. Cedar evaluation itself is pure CPU, so the loader is the only
    /// part of a decision that needed batching at all.
    ///
    /// The number of queries therefore depends on the *shape* of the batch —
    /// tree depth and node types — not on its size: a hundred VMs in a list
    /// cost what one VM costs.
    static func load(
        _ targets: [IAMCheckTarget], action: String? = nil,
        cache: IAMRequestCache? = nil, on db: any Database
    ) async throws -> [IAMCheckTarget: CedarEntitySlice] {
        let distinct = Set(targets)
        guard !distinct.isEmpty else { return [:] }

        // Independent loads: the chain walk knows nothing about the principals
        // and the memberships know nothing about the resources. Only the
        // bindings query below needs both.
        async let resolvedChains = IAMResourceTree.resolve(distinct.map(\.node), cache: cache, on: db)
        async let principalFacts = IAMPrincipalFacts.load(Set(distinct.map(\.principal)), cache: cache, on: db)
        let resolutions = try await resolvedChains
        var facts = try await principalFacts

        // `User`'s schema attributes are required, so a user standing as the
        // *resource* — an admin reading somebody else's record — needs them
        // too, or the whole entity store fails schema validation and the check
        // fails closed. Which users those are is known only once the chains are
        // in hand.
        let resourceUsers = Set(
            resolutions.values.lazy.flatMap(\.chain).filter { $0.type == .user }.map { IAMPrincipal.user($0.id) }
        ).subtracting(facts.keys)
        if !resourceUsers.isEmpty {
            let loaded = try await IAMPrincipalFacts.load(resourceUsers, cache: cache, on: db)
            facts.merge(loaded) { current, _ in current }
        }

        let bindings = try await bindingsAlongChains(
            for: distinct, resolutions: resolutions, facts: facts, cache: cache, on: db)
        let blocks = try await blocksAlongChains(
            for: distinct, resolutions: resolutions, facts: facts, cache: cache, on: db)
        let foreignWorkloads = try await agentForeignWorkloads(
            for: distinct.map(\.node), action: action, on: db)
        let containerLabels = try await Self.containerLabels(
            of: Set(distinct.map(\.node)).filter { resolutions[$0]?.leaf.labels == nil }, cache: cache, on: db)

        var slices: [IAMCheckTarget: CedarEntitySlice] = [:]
        slices.reserveCapacity(distinct.count)
        for target in distinct {
            slices[target] = slice(
                for: target,
                resolution: resolutions[target.node]
                    ?? IAMResourceTree.Resolution(
                        chain: [target.node], leaf: IAMLeafFacts(), leafResolved: false),
                facts: facts,
                bindings: bindings,
                blocks: blocks,
                labels: resolutions[target.node]?.leaf.labels ?? containerLabels[target.node] ?? [:],
                hostsForeignWorkloads: foreignWorkloads[target.node])
        }
        return slices
    }

    /// The labels of one node of its own.
    static func labels(
        of node: IAMNode, _ resolution: IAMResourceTree.Resolution?, on db: any Database
    ) async throws -> [String: String] {
        if let labels = resolution?.leaf.labels { return labels }
        return try await containerLabels(of: [node], cache: nil, on: db)[node] ?? [:]
    }

    /// The labels of the containers whose rows the walk didn't read for this
    /// check. One query for each kind of container, and none for a check on a
    /// resource inside one.
    ///
    /// A missing label can switch a block off, so nothing is guessed here: a
    /// container without a row ends its chain, and that alone refuses the check.
    private static func containerLabels(
        of nodes: Set<IAMNode>, cache: IAMRequestCache?, on db: any Database
    ) async throws -> [IAMNode: [String: String]] {
        var labels: [IAMNode: [String: String]] = [:]
        var pending: [IAMNodeType: [UUID]] = [:]
        for node in nodes {
            if let cached = cache?.containerLabels(of: node) {
                labels[node] = cached
            } else {
                pending[node.type, default: []].append(node.id)
            }
        }
        func read<M: Model & LabeledResource>(_ rows: [M], id: (M) -> UUID?, type: IAMNodeType) {
            for row in rows {
                guard let id = id(row) else { continue }
                let node = IAMNode(type: type, id: id)
                labels[node] = row.labels
                cache?.store(containerLabels: row.labels, of: node)
            }
        }
        if let ids = pending[.organization] {
            read(
                try await Organization.query(on: db).filter(\.$id ~~ ids).all(), id: \.id, type: .organization)
        }
        if let ids = pending[.organizationalUnit] {
            read(
                try await OrganizationalUnit.query(on: db).filter(\.$id ~~ ids).all(), id: \.id,
                type: .organizationalUnit)
        }
        if let ids = pending[.project] {
            read(try await Project.query(on: db).filter(\.$id ~~ ids).all(), id: \.id, type: .project)
        }
        return labels
    }

    /// The binding subjects whose grants count as a principal's: itself, every
    /// group it belongs to and every label it carries.
    private static func bindingSubjects(
        of principal: IAMPrincipal, facts: [IAMPrincipal: IAMPrincipalFacts]
    ) -> [IAMPrincipal] {
        (facts[principal] ?? .none).identities(of: principal)
    }

    /// Every active binding each target's principal (or its groups) holds
    /// along the target's chain, in at most one query, indexed by
    /// `(principal, node)`.
    ///
    /// Filtering to the batch's principals is what keeps the result
    /// batch-sized; `who-can` answers the all-principals question from the
    /// table directly. The `(type, id-set)` grouping keeps the predicate a
    /// handful of OR terms rather than one per node — a hundred-VM list is four
    /// or five terms, not a hundred.
    ///
    /// Pairs an earlier check already loaded answer from `cache` (#735). The
    /// per-request decision memo (#686) only dedups *identical* questions, but
    /// a request's distinct questions — a VM create asks
    /// `image:read` and `vm:create` — still walk overlapping chains, and
    /// before this cache each of them re-read the shared nodes' bindings. Only
    /// the pairs no check has seen yet reach the query; a later check whose
    /// chain is fully covered reads nothing at all.
    private static func bindingsAlongChains(
        for targets: Set<IAMCheckTarget>,
        resolutions: [IAMNode: IAMResourceTree.Resolution],
        facts: [IAMPrincipal: IAMPrincipalFacts],
        cache: IAMRequestCache?,
        on db: any Database
    ) async throws -> [IAMRequestCache.BindingKey: [IAMBindingFact]] {
        var bindings: [IAMRequestCache.BindingKey: [IAMBindingFact]] = [:]
        var pending: Set<IAMRequestCache.BindingKey> = []
        for target in targets {
            for node in resolutions[target.node]?.chain ?? [] {
                let key = IAMRequestCache.BindingKey(principal: target.principal, node: node)
                guard bindings[key] == nil, !pending.contains(key) else { continue }
                if let cached = cache?.bindings(at: key) {
                    bindings[key] = cached
                } else {
                    pending.insert(key)
                }
            }
        }
        guard !pending.isEmpty else { return bindings }

        var subjectIDs: [IAMPrincipalType: Set<UUID>] = [:]
        var chainIDs: [IAMNodeType: Set<UUID>] = [:]
        for key in pending {
            for subject in bindingSubjects(of: key.principal, facts: facts) {
                subjectIDs[subject.type, default: []].insert(subject.id)
            }
            chainIDs[key.node.type, default: []].insert(key.node.id)
        }

        let rows = try await RoleBinding.query(on: db)
            .group(.or) { anyPrincipal in
                for (type, ids) in subjectIDs {
                    anyPrincipal.group(.and) { thisType in
                        thisType.filter(\.$principalType == type.rawValue)
                        thisType.filter(\.$principalID ~~ Array(ids))
                    }
                }
            }
            .group(.or) { anyNode in
                for (type, ids) in chainIDs {
                    anyNode.group(.and) { thisType in
                        thisType.filter(\.$nodeType == type.rawValue)
                        thisType.filter(\.$nodeID ~~ Array(ids))
                    }
                }
            }
            .active()
            .join(AccessPolicy.self, on: \RoleBinding.$policyID == \AccessPolicy.$id, method: .left)
            .all()

        // A row whose principal or node type this build cannot interpret is
        // dropped; it could never match a subject, so skipping under-grants,
        // never over-grants.
        var factsByNode: [IAMNode: [IAMBindingFact]] = [:]
        for row in rows {
            guard let nodeType = IAMNodeType(rawValue: row.nodeType),
                let principalType = IAMPrincipalType(rawValue: row.principalType)
            else { continue }
            factsByNode[IAMNode(type: nodeType, id: row.nodeID), default: []].append(
                IAMBindingFact(
                    subject: IAMPrincipal(type: principalType, id: row.principalID),
                    roleID: row.roleID,
                    conditioned: row.condition != nil,
                    policy: row.policyID == nil ? nil : try IAMPolicyFact(row.joined(AccessPolicy.self))))
        }
        // The query over-fetched across principals (the union of every pending
        // pair's subjects × nodes), so each pair keeps only its own subjects'
        // rows — the same filter `slice` used to apply. An empty result is
        // cached too: "no bindings here" is as reusable an answer as any.
        for key in pending {
            let subjects = Set(bindingSubjects(of: key.principal, facts: facts))
            let own = (factsByNode[key.node] ?? []).filter { subjects.contains($0.subject) }
            bindings[key] = own
            cache?.store(bindings: own, at: key)
        }
        return bindings
    }

    /// The blocks along each target's chain that are for everyone or name one of
    /// the target's identities: one query, and a second one for the names only
    /// where there are any.
    ///
    /// Blocks for others stay in the database, because an organization can have
    /// thousands of them at one place. Of the names, too, only the callers' own are
    /// read. That is enough to tell whom a block leaves out.
    private static func blocksAlongChains(
        for targets: Set<IAMCheckTarget>,
        resolutions: [IAMNode: IAMResourceTree.Resolution],
        facts: [IAMPrincipal: IAMPrincipalFacts],
        cache: IAMRequestCache?,
        on db: any Database
    ) async throws -> [IAMRequestCache.BindingKey: [IAMBlockFact]] {
        var blocks: [IAMRequestCache.BindingKey: [IAMBlockFact]] = [:]
        var pending: Set<IAMRequestCache.BindingKey> = []
        for target in targets {
            for node in resolutions[target.node]?.chain ?? [] {
                let key = IAMRequestCache.BindingKey(principal: target.principal, node: node)
                if let cached = cache?.blocks(at: key) { blocks[key] = cached } else { pending.insert(key) }
            }
        }
        guard !pending.isEmpty else { return blocks }

        let callers = Dictionary(
            grouping: Set(Set(pending.map(\.principal)).flatMap { bindingSubjects(of: $0, facts: facts) }), by: \.type
        ).mapValues { $0.map(\.id) }
        let named = callers.map { type, ids -> SQLQueryString in
            "(entity_type = \(literal: type.rawValue) AND entity_id = ANY(\(bind: ids)))"
        }
        let places = try await AccessPolicyEntry.query(on: db)
            .filter(\.$kind == .where)
            .group(.or) { anyNode in
                for (type, members) in Dictionary(grouping: Set(pending.map(\.node)), by: \.type) {
                    anyNode.group(.and) { thisType in
                        thisType.filter(\.$entityType == type.rawValue)
                        thisType.filter(\.$entityID ~~ members.map(\.id))
                    }
                }
            }
            .join(AccessPolicy.self, on: \AccessPolicyEntry.$policyID == \AccessPolicy.$id)
            .group(.or) { active in
                active.filter(AccessPolicy.self, \.$endsAt == nil)
                active.filter(AccessPolicy.self, \.$endsAt > Date())
            }
            .group(.or) { concerned in
                concerned.filter(AccessPolicy.self, \.$everyone == true)
                concerned.filter(
                    .sql(
                        embed: """
                            policy_entries.policy_id IN (
                                SELECT policy_id FROM policy_entries
                                WHERE kind = 'who' AND (\(named.joined(separator: " OR "))))
                            """))
            }
            .all()

        var who: [UUID: Set<IAMPrincipal>] = [:]
        var except: [UUID: Set<IAMPrincipal>] = [:]
        if !places.isEmpty {
            let names = try await AccessPolicyEntry.query(on: db)
                .filter(\.$policyID ~~ Set(places.map(\.policyID)))
                .filter(\.$kind != .where)
                .group(.or) { anyCaller in
                    for (type, ids) in callers {
                        anyCaller.group(.and) { thisType in
                            thisType.filter(\.$entityType == type.rawValue)
                            thisType.filter(\.$entityID ~~ ids)
                        }
                    }
                }
                .all()
            for entry in names {
                guard let type = IAMPrincipalType(rawValue: entry.entityType) else { continue }
                let principal = IAMPrincipal(type: type, id: entry.entityID)
                switch entry.kind {
                case .who: who[entry.policyID, default: []].insert(principal)
                case .except: except[entry.policyID, default: []].insert(principal)
                case .where: break
                }
            }
        }
        var factsByNode: [IAMNode: [IAMBlockFact]] = [:]
        for place in places {
            guard let type = IAMNodeType(rawValue: place.entityType) else { continue }
            let policy = try place.joined(AccessPolicy.self)
            factsByNode[IAMNode(type: type, id: place.entityID), default: []].append(
                IAMBlockFact(
                    policy: try IAMPolicyFact(policy), everyone: policy.everyone,
                    who: who[place.policyID] ?? [], except: except[place.policyID] ?? []))
        }
        // The names are those of every caller in the batch. `IAMBlockFact.match`
        // looks for one caller's own among them.
        for key in pending {
            let here = factsByNode[key.node] ?? []
            blocks[key] = here
            cache?.store(blocks: here, at: key)
        }
        return blocks
    }

    /// The agent foreign-workload inventory for the batch, or nothing when no
    /// policy could read it.
    ///
    /// Gated on the same constant the forbid's action list is built from, so
    /// the attribute is present exactly when a policy can read it.
    private static func agentForeignWorkloads(
        for nodes: [IAMNode], action: String?, on db: any Database
    ) async throws -> [IAMNode: Bool] {
        guard let action, IAMRoleRegistry.agentForeignWorkloadGuardedActions.contains(action) else { return [:] }
        let agentIDs = Set(nodes.lazy.filter { $0.type == .agent }.map(\.id))
        guard !agentIDs.isEmpty else { return [:] }

        var rows: [UUID: Agent] = [:]
        for agent in try await Agent.query(on: db).filter(\.$id ~~ Array(agentIDs)).all() {
            if let id = agent.id { rows[id] = agent }
        }
        var inventory: [IAMNode: Bool] = [:]
        for agentID in agentIDs {
            // Missing row → true: an agent we cannot inventory is not one to
            // let a delegated admin take down.
            inventory[IAMNode(type: .agent, id: agentID)] =
                try await rows[agentID]?.hostsForeignWorkloads(on: db) ?? true
        }
        return inventory
    }

    /// Assemble one slice from data already in memory. Pure — every database
    /// read the slice needs happened in `load(_:action:cache:on:)` above.
    private static func slice(
        for target: IAMCheckTarget,
        resolution: IAMResourceTree.Resolution,
        facts: [IAMPrincipal: IAMPrincipalFacts],
        bindings: [IAMRequestCache.BindingKey: [IAMBindingFact]],
        blocks: [IAMRequestCache.BindingKey: [IAMBlockFact]],
        labels: [String: String],
        hostsForeignWorkloads: Bool?
    ) -> CedarEntitySlice {
        let principal = target.principal
        let node = target.node
        let chain = resolution.chain
        let own = facts[principal] ?? .none
        let groupParents = own.groupIDs.map { CedarEntityUID(type: .group, id: $0) }.sorted { $0.id < $1.id }

        var grants = CedarRoleGrants()
        var skippedConditionedBindings = 0
        var allows: [IAMPolicyMatch] = []
        var matchedBlocks: [IAMPolicyMatch] = []
        var policiesByRole: [UUID: Set<UUID>] = [:]
        let subjects = bindingSubjects(of: principal, facts: facts)
        // A role's permit, whose text is stored, looks for a person among the
        // groups it names but for a machine only among the machines (#2007). So
        // a machine that a group brings in goes there itself. So does whoever a label
        // brings in, because Cedar knows nothing of those.
        func named(_ subject: IAMPrincipal) -> IAMPrincipal {
            principal.type == .user && subject.type != .label ? subject : principal
        }
        for chainNode in chain {
            let here = blocks[IAMRequestCache.BindingKey(principal: principal, node: chainNode)] ?? []
            matchedBlocks += here.compactMap { $0.match(subjects, at: chainNode) }.map {
                IAMPolicyMatch(
                    policy: $0.policy, place: chainNode, everyone: $0.everyone, subjects: Set($0.subjects.map(named)))
            }
            for fact in bindings[IAMRequestCache.BindingKey(principal: principal, node: chainNode)] ?? [] {
                if let policy = fact.policy {
                    guard policy.usesCustomRole else {
                        allows.append(
                            IAMPolicyMatch(
                                policy: policy, place: chainNode, everyone: false, subjects: [named(fact.subject)]))
                        continue
                    }
                    policiesByRole[fact.roleID, default: []].insert(policy.id)
                }
                guard !fact.conditioned else {
                    skippedConditionedBindings += 1
                    continue
                }
                // Whether the id names a *live* role is the compiled set's
                // call — `contextValue(roleIDs:)` filters against it at
                // context-build time.
                let subject = named(fact.subject)
                switch subject.type {
                case .user: grants.addUser(subject.id, roleID: fact.roleID)
                case .group: grants.addGroup(subject.id, roleID: fact.roleID)
                case .serviceAccount: grants.addServiceAccount(subject.id, roleID: fact.roleID)
                case .workload: grants.addWorkload(subject.id, roleID: fact.roleID)
                case .label: break
                }
            }
        }

        // The chain is complete when it terminates at an organization — the
        // root every guardrail attach node resolves through. The organization
        // itself is rootless by design and stays complete.
        var chainComplete = chain.last?.type == .organization
        // A user record is the second rootless-by-design shape: it has no
        // parent at all (see `IAMNodeType.user`), so its one-element chain is
        // as complete as it will ever be. Leaving it incomplete would make the
        // authorizer deny every identity-plane check outright.
        if !chainComplete, node.type == .user {
            chainComplete = chain.count == 1
        }
        // The platform singleton is the third.
        if node == .platform { chainComplete = true }

        var entities: [CedarEntity] = []

        let principalUID = principal.cedarUID
        // A *user* reading their own record is principal and resource at once.
        // The two roles must merge into one entity: a second entry under the
        // same UID would shadow `systemAdmin` and `memberOfOrgs`, silently
        // breaking both tier-1 policies.
        //
        // Scoped to user principals deliberately. A service account checked
        // against its own node is also principal-and-resource, but there the
        // opposite arrangement holds — the branch below emits no separate
        // principal entity and lets the chain supply it — so skipping the
        // chain entry would leave the store with none at all.
        let principalIsResource = principal.type == .user && node.cedarUID == principalUID
        if principal.type == .user {
            var attrs = userAttrs(organizationIDs: own.organizationIDs, isSystemAdmin: own.isSystemAdmin)
            if principalIsResource, let environment = resolution.leaf.environment {
                attrs["environment"] = .string(environment)
            }
            entities.append(CedarEntity(uid: principalUID, attrs: attrs, parents: groupParents))
        } else if !chain.contains(where: { $0.cedarUID == principalUID }) {
            // A machine has groups but no attributes: it is never a member of
            // an organization or a system admin, so the platform policies for
            // those can't apply. When the
            // principal *is* the resource (a service account checked against
            // its own node), the chain entity below already carries the UID —
            // adding it twice would duplicate the entity in the store.
            entities.append(CedarEntity(uid: principalUID, attrs: [:], parents: groupParents))
        }
        entities += groupParents.map { CedarEntity(uid: $0, attrs: [:], parents: []) }

        for (index, chainNode) in chain.enumerated() {
            // Already emitted above, attributes and all, by the self-check merge.
            if principalIsResource, chainNode.cedarUID == principalUID { continue }
            var attrs: [String: CedarValue] = [:]
            if chainNode.type == .user {
                // The resource-side user attributes prefetched above. (The
                // self-check case never reaches here: it merged into the
                // principal.)
                let resourceUser = facts[.user(chainNode.id)] ?? .none
                attrs = userAttrs(
                    organizationIDs: resourceUser.organizationIDs, isSystemAdmin: resourceUser.isSystemAdmin)
            }
            if chainNode == node {
                if let environment = resolution.leaf.environment {
                    attrs["environment"] = .string(environment)
                }
                if node.type == .agent, let hostsForeignWorkloads {
                    attrs["hostsForeignWorkloads"] = .bool(hostsForeignWorkloads)
                }
            }
            var parents = index + 1 < chain.count ? [chain[index + 1].cedarUID] : []
            // A service account that is asked about itself keeps its groups.
            if chainNode.cedarUID == principalUID { parents += groupParents }
            // Only the resource itself has its labels here. They aren't
            // inherited, and Cedar has no way to ask for a parent's anyway.
            entities.append(
                CedarEntity(
                    uid: chainNode.cedarUID, attrs: attrs, parents: parents, labels: chainNode == node ? labels : [:]))
        }

        entities.sort {
            ($0.uid.type, $0.uid.id) < ($1.uid.type, $1.uid.id)
        }

        return CedarEntitySlice(
            principal: principalUID,
            resource: node.cedarUID,
            chain: chain,
            entities: entities,
            grants: grants,
            skippedConditionedBindings: skippedConditionedBindings,
            allows: allows,
            blocks: matchedBlocks,
            policiesByRole: policiesByRole,
            chainComplete: chainComplete,
            labels: labels,
            carried: GroupMembers.carried(in: own.groups)
        )
    }

    /// The schema-required attributes of a `User` entity. Both roles a user can
    /// play in a check need them: as principal (the tier-1 policies read
    /// `principal.systemAdmin` and `principal.memberOfOrgs`) and, since
    /// `IAMNodeType.user`, as resource — the schema declares them required, so
    /// an entity missing either one fails validation for the entire store.
    private static func userAttrs(organizationIDs: [UUID], isSystemAdmin: Bool) -> [String: CedarValue] {
        [
            "memberOfOrgs": .set(
                organizationIDs
                    .map { CedarEntityUID(type: .organization, id: $0) }
                    .sorted { $0.id < $1.id }
                    .map { .entity($0) }),
            "systemAdmin": .bool(isSystemAdmin),
        ]
    }
}
