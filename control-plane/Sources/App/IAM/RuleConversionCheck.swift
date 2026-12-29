import Fluent
import Foundation
import Logging
import SQLKit
import Vapor

/// Asks the evaluator who can do what before rules become policies and after
/// (#2011).
///
/// It asks about everyone and everything a rule names, and about others that the
/// rule shouldn't touch. Resources that differ in nothing a rule can read are
/// asked about once. A large installation is sampled, up to the limits below.
struct RuleConversionCheck: Sendable {
    struct Difference: Sendable, Hashable {
        let principal: IAMPrincipal
        let action: String
        let node: IAMNode
        /// Whether it was allowed before. It is the opposite after.
        let wasAllowed: Bool
    }

    /// For one rule.
    private static let maximumPrincipals = 60
    private static let maximumOthers = 15
    private static let resourcesOfEachType = 12

    private let targets: [IAMCheckTarget]
    private let before: Set<Answer>
    /// How many answers it compares.
    let count: Int

    private struct Answer: Hashable {
        let target: IAMCheckTarget
        let action: String
    }

    init(items: [RuleConversion.Item], engine: any CedarEngine, logger: Logger, on db: any Database) async throws {
        var targets: Set<IAMCheckTarget> = []
        for item in items {
            for names in try await Self.names(in: item, on: db) {
                let nodes = try await Self.resources(in: names.places, on: db)
                let principals = try await Self.principals(names.who, at: names.places.union(nodes), on: db)
                for principal in principals {
                    targets.formUnion(nodes.map { IAMCheckTarget(principal: principal, node: $0) })
                }
            }
        }
        self.targets = Array(targets)
        (before, count) = try await Self.allowed(self.targets, engine: engine, logger: logger, on: db)
    }

    /// What is allowed now and wasn't when this was made, and the other way round.
    func differences(engine: any CedarEngine, logger: Logger, on db: any Database) async throws -> [Difference] {
        let (after, _) = try await Self.allowed(targets, engine: engine, logger: logger, on: db)
        return before.symmetricDifference(after).map {
            Difference(
                principal: $0.target.principal, action: $0.action, node: $0.target.node,
                wasAllowed: before.contains($0))
        }.sorted {
            ($0.node.id.uuidString, $0.action, $0.principal.id.uuidString)
                < ($1.node.id.uuidString, $1.action, $1.principal.id.uuidString)
        }
    }

    // MARK: - Asking

    private static func allowed(
        _ targets: [IAMCheckTarget], engine: any CedarEngine, logger: Logger, on db: any Database
    ) async throws -> (Set<Answer>, Int) {
        guard !targets.isEmpty else { return ([], 0) }
        // The set that this server uses doesn't know what this transaction did.
        let set = CedarPolicySetCache(engine: engine, logger: logger)
        await set.rebuild(version: 0, on: db)
        guard let built = await set.current else {
            throw Abort(.internalServerError, reason: "The rules don't compile, so nothing was converted")
        }
        let cache = IAMRequestCache()
        var allowed: Set<Answer> = []
        var count = 0
        for action in IAMRoleRegistry.allActions.sorted() {
            let types = CedarSchemaBuilder.resourceTypes(for: action)
            let asked = targets.filter { types.contains($0.node.type.cedarEntityType) }
            count += asked.count
            for start in stride(from: 0, to: asked.count, by: 1000) {
                let batch = Array(asked[start..<min(start + 1000, asked.count)])
                let decisions = try await IAMDecisionEngine.decide(
                    batch, action: action, built: built, cache: cache, on: db)
                for (target, decision) in decisions where decision.verdict.allowed {
                    allowed.insert(Answer(target: target, action: action))
                }
            }
        }
        return (allowed, count)
    }

    // MARK: - What to ask about

    /// Whom each policy will name, and where. Nobody stands for everyone.
    private static func names(
        in item: RuleConversion.Item, on db: any Database
    ) async throws -> [AccessPolicyStore.Names] {
        switch item.outcome {
        case .copied(let ids, _, _): Array(try await AccessPolicyStore.names(of: ids, on: db).values)
        case .policy(let draft, let about, _, _):
            [.init(who: draft.names.who, places: draft.names.places.union([about]))]
        case .nothing, .byHand: []
        }
    }

    /// The places and what is in them: from each type, one of every combination of
    /// project, environment and labels. A few of the rest of the organization too.
    private static func resources(in places: Set<IAMNode>, on db: any Database) async throws -> Set<IAMNode> {
        var nodes = places
        let containers = GuardrailStore.attachableNodeTypes
        for place in places {
            let chain = try await IAMResourceTree.ancestors(of: place, on: db)
            nodes.formUnion(chain)
            if containers.contains(place.type) {
                nodes.formUnion(try await sample(place, limit: resourcesOfEachType, on: db))
            } else if place.type == .dnsZone {
                nodes.formUnion(
                    try await DNSRecord.query(on: db).filter(\.$zone.$id == place.id).limit(resourcesOfEachType).all()
                        .compactMap(\.id).map { IAMNode(type: .dnsRecord, id: $0) })
            }
            if let organization = chain.last, organization != place, organization.type == .organization {
                nodes.formUnion(try await sample(organization, limit: 2, on: db))
            }
        }
        return nodes
    }

    private static func sample(_ place: IAMNode, limit: Int, on db: any Database) async throws -> [IAMNode] {
        struct Row: Decodable { let id: UUID }
        guard let sql = db as? any SQLDatabase else { return [] }
        var nodes: [IAMNode] = []
        for rows in try await LabeledRows.of(place, on: db) {
            let found = try await sql.raw(
                """
                SELECT id FROM (
                    SELECT DISTINCT ON (labels, to_jsonb(rows)->>'project_id', to_jsonb(rows)->>'environment') id
                    FROM \(ident: rows.table) AS rows WHERE \(rows.condition)
                    ORDER BY labels, to_jsonb(rows)->>'project_id', to_jsonb(rows)->>'environment', id
                ) AS kinds LIMIT \(literal: limit)
                """
            ).all(decoding: Row.self)
            nodes += found.map { IAMNode(type: rows.type, id: $0.id) }
        }
        return nodes
    }

    /// Those who are named and members of the groups that are, whoever holds access
    /// at these nodes, and a few others.
    private static func principals(
        _ named: Set<IAMPrincipal>, at nodes: Set<IAMNode>, on db: any Database
    ) async throws -> Set<IAMPrincipal> {
        let groups = named.filter { $0.type == .group }.map(\.id)
        var found = named.filter { $0.type != .group && $0.type != .label }
        found.formUnion(try await GroupMembers.members(of: groups, on: db).values.joined())
        found = Set(found.prefix(maximumPrincipals))

        var holders: Set<IAMPrincipal> = []
        let bindings = try await RoleBinding.query(on: db).filter(\.$nodeID ~~ nodes.map(\.id)).all()
        for binding in bindings {
            guard let type = IAMPrincipalType(rawValue: binding.principalType) else { continue }
            holders.insert(IAMPrincipal(type: type, id: binding.principalID))
        }
        holders.formUnion(
            try await GroupMembers.members(of: holders.filter { $0.type == .group }.map(\.id), on: db).values.joined())
        found.formUnion(holders.filter { $0.type != .group && $0.type != .label }.prefix(maximumPrincipals))

        found.formUnion(
            try await User.query(on: db).sort(\.$id).limit(maximumOthers).all().compactMap(\.id).map(IAMPrincipal.user))
        found.formUnion(
            try await ServiceAccount.query(on: db).sort(\.$id).limit(maximumOthers).all().compactMap(\.id)
                .map(IAMPrincipal.serviceAccount))
        found.formUnion(
            try await WorkloadRegistration.query(on: db).filter(\.$kind == .workload).sort(\.$id)
                .limit(maximumOthers).all().compactMap(\.id).map(IAMPrincipal.workload))
        return found
    }
}
