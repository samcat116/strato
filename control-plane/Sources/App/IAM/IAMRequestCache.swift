import Fluent
import NIOConcurrencyHelpers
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
// tree above a node, the bindings a principal holds at a node (#735), the blocks
// set at a node (#2002), and the verdict for one `(principal, action, node)` triple. A mutation landing
// mid-request cannot make a decision already made wrong — the request was
// authorized against the state it read.

/// The per-principal facts every check in a request needs: the memberships the
/// tier-1 policies read and the groups whose bindings count as the principal's.
///
/// Loaded once per principal per request. A machine can be in groups (#2007), but
/// it is never a system admin or a member of an organization.
struct IAMPrincipalFacts: Sendable, Equatable {
    let isSystemAdmin: Bool
    let groupIDs: [UUID]
    let organizationIDs: [UUID]

    /// What there is to know about a principal in no group, and about an id with
    /// no row behind it.
    static let none = IAMPrincipalFacts(isSystemAdmin: false, groupIDs: [], organizationIDs: [])

    /// Load the facts for `principal`, answering from `cache` when it holds them.
    ///
    /// - Parameter cache: nil outside a request (background sweeps, tests),
    ///   which simply loads every time.
    static func load(
        _ principal: IAMPrincipal, cache: IAMRequestCache?, on db: any Database
    ) async throws -> IAMPrincipalFacts {
        try await load([principal], cache: cache, on: db)[principal] ?? .none
    }

    /// Load the facts for many principals at once (#687): three queries for all
    /// the users among them and one for all the machines, however many.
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

        // The three loads are independent, so they go out together.
        let userIDs = Set(pending.filter { $0.type == .user }.map(\.id))
        async let groups = GroupMembers.groups(of: pending, on: db)
        async let organizations = organizationIDs(of: userIDs, on: db)
        // `seededUser` is the authenticated `User` the request already has in
        // `req.auth`: having it saves re-reading the row the session
        // authenticated with. Anyone else needs their row read for the
        // system-admin flag; a user with no row is memberships-less and not an
        // admin, which is `.none`.
        async let admins = systemAdminFlags(
            for: userIDs.filter { cache?.seededUser($0) == nil }, on: db)

        let groupIDs = try await groups
        let organizationIDs = try await organizations
        let isSystemAdmin = try await admins

        for principal in pending {
            var loaded = IAMPrincipalFacts(
                isSystemAdmin: false, groupIDs: groupIDs[principal] ?? [], organizationIDs: [])
            if principal.type == .user {
                loaded = IAMPrincipalFacts(
                    isSystemAdmin: cache?.seededUser(principal.id)?.isSystemAdmin ?? isSystemAdmin[principal.id]
                        ?? false,
                    groupIDs: loaded.groupIDs, organizationIDs: organizationIDs[principal.id] ?? [])
            }
            cache?.store(facts: loaded, of: principal)
            facts[principal] = loaded
        }
        return facts
    }

    /// The organizations each of these users is a member of.
    private static func organizationIDs(
        of userIDs: Set<UUID>, on db: any Database
    ) async throws -> [UUID: [UUID]] {
        guard !userIDs.isEmpty else { return [:] }
        return try await UserOrganization.query(on: db).filter(\.$user.$id ~~ Array(userIDs)).all()
            .reduce(into: [:]) { $0[$1.$user.id, default: []].append($1.$organization.id) }
    }

    /// The `is_system_admin` flag for each user that has a row. An id with no
    /// row is absent, which callers read as the closed answer.
    private static func systemAdminFlags(
        for userIDs: Set<UUID>, on db: any Database
    ) async throws -> [UUID: Bool] {
        guard !userIDs.isEmpty else { return [:] }
        var flags: [UUID: Bool] = [:]
        for row in try await User.query(on: db).filter(\.$id ~~ Array(userIDs)).all() {
            if let id = row.id { flags[id] = row.isSystemAdmin }
        }
        return flags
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
        var seededUsers: [UUID: User] = [:]
        var facts: [IAMPrincipal: IAMPrincipalFacts] = [:]
        var chains: [IAMNode: IAMResourceTree.Resolution] = [:]
        var bindings: [BindingKey: [IAMBindingFact]] = [:]
        var blocks: [IAMNode: [IAMBlockFact]] = [:]
        var containerLabels: [IAMNode: [String: String]] = [:]
        var decisions: [DecisionKey: CedarCheckDecision] = [:]
    }

    private let state = NIOLockedValueBox(State())

    init() {}

    /// Offer an already-loaded `User` row (the authenticated one) so the facts
    /// load need not re-read it.
    func seed(user: User) {
        guard let id = user.id else { return }
        state.withLockedValue { $0.seededUsers[id] = user }
    }

    func seededUser(_ userID: UUID) -> User? {
        state.withLockedValue { $0.seededUsers[userID] }
    }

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

    func blocks(at node: IAMNode) -> [IAMBlockFact]? {
        state.withLockedValue { $0.blocks[node] }
    }

    func store(blocks: [IAMBlockFact], at node: IAMNode) {
        state.withLockedValue { $0.blocks[node] = blocks }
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

    /// This request's authorization cache, created on first use and seeded
    /// with the authenticated user when there is one.
    var iamCache: IAMRequestCache {
        if let existing = storage[IAMRequestCacheKey.self] { return existing }
        let created = IAMRequestCache()
        if let user = auth.get(User.self) { created.seed(user: user) }
        storage[IAMRequestCacheKey.self] = created
        return created
    }
}
