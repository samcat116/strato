import Fluent
import NIOConcurrencyHelpers
import SQLKit
import Vapor

// Issue #686: the request-scoped authorization cache.
//
// A single check used to cost ~7 sequential queries and nothing was reused,
// even within one request — so an object route that checks in the middleware
// and re-checks in the handler (the deliberate defense-in-depth of
// `Request.authorizedVM`) paid for two full evaluations, two entity slices and
// two decision-log rows to answer the same question twice.
//
// Everything cached here is immutable for the life of a request by
// construction: the caller's group and organization memberships, the resource
// tree above a node, the bindings a principal holds at a node (#735), the blocks set
// there that can concern the principal (#2002), and the verdict for one
// `(principal, action, node)` triple. A mutation landing
// mid-request cannot make a decision already made wrong — the request was
// authorized against the state it read.

/// The per-principal facts every check in a request needs: the memberships the
/// tier-1 policies read and the groups whose bindings count as the principal's.
///
/// Loaded once per principal per request. A machine can be in groups (#2007) and a
/// service account can be system admin (#2212), but no machine is a member of an
/// organization.
struct IAMPrincipalFacts: Sendable, Equatable {
    /// The policies that make the principal system admin now (`SystemAdmins`).
    let systemAdminPolicyIDs: [UUID]
    let groups: [GroupMembers.Membership]
    let organizationIDs: [UUID]

    /// What there is to know about a principal in no group, and about an id with
    /// no row behind it.
    static let none = IAMPrincipalFacts(systemAdminPolicyIDs: [], groups: [], organizationIDs: [])

    var isSystemAdmin: Bool { !systemAdminPolicyIDs.isEmpty }
    var groupIDs: [UUID] { groups.map(\.id) }

    /// Every name under which a policy can mean the principal these are about.
    func identities(of principal: IAMPrincipal) -> [IAMPrincipal] {
        GroupMembers.identities(of: principal, in: groups)
    }

    /// Load the facts for `principal`, answering from `cache` when it holds them.
    ///
    /// - Parameter cache: nil outside a request (background sweeps, tests),
    ///   which simply loads every time.
    static func load(
        _ principal: IAMPrincipal, cache: IAMRequestCache?, on db: any Database
    ) async throws -> IAMPrincipalFacts {
        try await load([principal], cache: cache, on: db)[principal] ?? .none
    }

    /// Load the facts for many principals at once (#687): two queries, however many
    /// there are.
    ///
    /// The single form above is a batch of one, so there is one code path
    /// reading these tables.
    static func load(
        _ principals: Set<IAMPrincipal>, cache: IAMRequestCache?, on db: any Database
    ) async throws -> [IAMPrincipal: IAMPrincipalFacts] {
        var facts: [IAMPrincipal: IAMPrincipalFacts] = [:]
        var pending: Set<IAMPrincipal> = []
        for principal in principals {
            if let cached = cache?.facts(of: principal) { facts[principal] = cached } else { pending.insert(principal) }
        }
        guard !pending.isEmpty else { return facts }

        // The two loads are independent, so they go out together.
        async let groups = GroupMembers.groups(of: pending, on: db)
        async let standing = standing(of: pending.filter { SystemAdmins.principalTypes.contains($0.type) }, on: db)
        let (memberships, standings) = try await (groups, standing)

        for principal in pending {
            let own = standings[principal]
            let loaded = IAMPrincipalFacts(
                systemAdminPolicyIDs: own?.systemAdminPolicyIDs ?? [], groups: memberships[principal] ?? [],
                organizationIDs: own?.organizationIDs ?? [])
            cache?.store(facts: loaded, of: principal)
            facts[principal] = loaded
        }
        return facts
    }

    private struct Standing {
        var organizationIDs: [UUID] = []
        var systemAdminPolicyIDs: [UUID] = []
    }

    /// The organizations each of these is a member of, and the policies that make
    /// them system admins, in one query because every request asks both.
    private static func standing(
        of principals: Set<IAMPrincipal>, on db: any Database
    ) async throws -> [IAMPrincipal: Standing] {
        guard !principals.isEmpty else { return [:] }
        let sql = try db.requireSQL()
        let users = principals.filter { $0.type == .user }.map(\.id)
        let accounts = principals.filter { $0.type == .serviceAccount }.map(\.id)
        struct Row: Decodable {
            let type: String
            let id: UUID
            let organization: UUID?
            let policy: UUID?
        }
        let rows = try await sql.raw(
            """
            SELECT 'user' AS type, user_id AS id, organization_id AS organization, NULL::uuid AS policy
            FROM user_organizations WHERE user_id = ANY(\(bind: users))
            UNION ALL
            SELECT b.principal_type, b.principal_id, NULL, p.id
            FROM role_bindings b JOIN policies p ON p.id = b.policy_id AND p.organization_id IS NULL
            WHERE ((b.principal_type = 'user' AND b.principal_id = ANY(\(bind: users)))
                    OR (b.principal_type = 'service_account' AND b.principal_id = ANY(\(bind: accounts))))
                AND b.node_type = 'platform'
                AND (b.expires_at IS NULL OR b.expires_at > \(bind: Date()))
            """
        ).all(decoding: Row.self)
        return rows.reduce(into: [:]) { standings, row in
            guard let type = IAMPrincipalType(rawValue: row.type) else { return }
            let principal = IAMPrincipal(type: type, id: row.id)
            if let organization = row.organization {
                standings[principal, default: Standing()].organizationIDs.append(organization)
            } else if let policy = row.policy {
                standings[principal, default: Standing()].systemAdminPolicyIDs.append(policy)
            }
        }
    }
}

/// A memo of the authorization work one request has already done.
///
/// Deliberately a dumb store: it holds values and never loads anything, so
/// there is exactly one code path that reads the database for each kind of
/// fact (`IAMPrincipalFacts.load`, `IAMResourceTree.resolve`, the authorizer's
/// evaluation) and the cache cannot drift from it.
final class IAMRequestCache: Sendable {
    /// The identity of a decided check. Two checks with the same triple in one
    /// request are the same question — the middleware's and the handler's, for
    /// the object routes that deliberately ask twice.
    ///
    /// The credential restriction is part of that identity (STR-203), not
    /// decoration. A membership probe decides its question with the ceiling
    /// suspended (`IAMRequestAuthState.membershipProbe`), so its answer is to a
    /// *different* question than the same triple asked under the ceiling —
    /// keyed on the triple alone, a probe's `org:read` allow would silently
    /// answer a later restricted `view_organization` check for free. Within an
    /// ordinary request this field holds one constant value, so the memo
    /// behaves exactly as it always has.
    struct DecisionKey: Hashable, Sendable {
        let principal: IAMPrincipal
        let action: String
        let node: IAMNode
        let restriction: CredentialRestriction
        /// The labels the request asks for, which policies can read.
        var newLabels: [String: String]?
    }

    /// The identity of one principal's bindings at one node (#735). Bindings
    /// are role-shaped and action-free, so one entry serves every check whose
    /// ancestor chain passes through the node — which is what lets a request's
    /// *distinct* authorization questions (a VM create asks
    /// `image:read` and `vm:create`) share the chain nodes their slices have
    /// in common instead of each re-reading `role_bindings`.
    struct BindingKey: Hashable, Sendable {
        let principal: IAMPrincipal
        let node: IAMNode
    }

    private struct State {
        var facts: [IAMPrincipal: IAMPrincipalFacts] = [:]
        var chains: [IAMNode: IAMResourceTree.Resolution] = [:]
        var bindings: [BindingKey: [IAMBindingFact]] = [:]
        var blocks: [BindingKey: [IAMBlockFact]] = [:]
        var containerLabels: [IAMNode: [String: String]] = [:]
        var decisions: [DecisionKey: CedarCheckDecision] = [:]
    }

    private let state = NIOLockedValueBox(State())

    init() {}

    func facts(of principal: IAMPrincipal) -> IAMPrincipalFacts? {
        state.withLockedValue { $0.facts[principal] }
    }

    func store(facts: IAMPrincipalFacts, of principal: IAMPrincipal) {
        state.withLockedValue { $0.facts[principal] = facts }
    }

    func chain(of node: IAMNode) -> IAMResourceTree.Resolution? {
        state.withLockedValue { $0.chains[node] }
    }

    func store(chain: IAMResourceTree.Resolution, of node: IAMNode) {
        state.withLockedValue { $0.chains[node] = chain }
    }

    func bindings(at key: BindingKey) -> [IAMBindingFact]? {
        state.withLockedValue { $0.bindings[key] }
    }

    func store(bindings: [IAMBindingFact], at key: BindingKey) {
        state.withLockedValue { $0.bindings[key] = bindings }
    }

    func blocks(at key: BindingKey) -> [IAMBlockFact]? {
        state.withLockedValue { $0.blocks[key] }
    }

    func store(blocks: [IAMBlockFact], at key: BindingKey) {
        state.withLockedValue { $0.blocks[key] = blocks }
    }

    /// The labels of an organization, folder or project that a check was about.
    func containerLabels(of node: IAMNode) -> [String: String]? {
        state.withLockedValue { $0.containerLabels[node] }
    }

    func store(containerLabels: [String: String], of node: IAMNode) {
        state.withLockedValue { $0.containerLabels[node] = containerLabels }
    }

    func decision(for key: DecisionKey) -> CedarCheckDecision? {
        state.withLockedValue { $0.decisions[key] }
    }

    func store(decision: CedarCheckDecision, for key: DecisionKey) {
        state.withLockedValue { $0.decisions[key] = decision }
    }
}

extension Request {
    private struct IAMRequestCacheKey: StorageKey {
        typealias Value = IAMRequestCache
    }

    /// This request's authorization cache, created on first use.
    var iamCache: IAMRequestCache {
        if let existing = storage[IAMRequestCacheKey.self] { return existing }
        let created = IAMRequestCache()
        storage[IAMRequestCacheKey.self] = created
        return created
    }
}
