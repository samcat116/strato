import Fluent
import Foundation
import Vapor

/// Who runs the whole installation (#2008): the people and service accounts whom a
/// policy with `system-admin` names.
///
/// Such a policy belongs to no organization and applies to `IAMNode.platform`. It
/// is the one policy that reaches the `platform:*` actions. It names each of them,
/// so nobody becomes system admin through a group or a label.
///
/// The Cedar policy `platform-system-admin` decides what a system admin may do. It
/// asks for an attribute of the caller, which is loaded from here
/// (`IAMPrincipalFacts`).
///
/// A service account belongs to a project, whose admins would otherwise decide how
/// it signs in, and so could act as it. While it is system admin, only system admins
/// change that (`Request.authorizeChange(ofServiceAccounts:)`, #2212).
enum SystemAdmins {
    /// What the policy lists as its only permission.
    static let permission = "system-admin"

    static let noneLeft = Abort(
        .conflict,
        reason:
            "The installation would have no system admin left. One person needs 'system-admin' by name, without an end date"
    )

    /// Whom a policy can make system admin. VMs, sandboxes and other workloads
    /// can't be, and neither can a group.
    static let principalTypes: Set<IAMPrincipalType> = [.user, .serviceAccount]

    /// The rows that make somebody system admin now.
    static func bindings(at now: Date = Date(), on db: any Database) -> QueryBuilder<RoleBinding> {
        RoleBinding.query(on: db)
            .join(AccessPolicy.self, on: \RoleBinding.$policyID == \AccessPolicy.$id)
            .filter(AccessPolicy.self, \.$organizationID == nil)
            .filter(\.$nodeType == IAMNodeType.platform.rawValue)
            .filter(\.$principalType ~~ principalTypes.map(\.rawValue))
            .active(at: now)
    }

    /// Whether a person is system admin.
    static func contains(_ userID: UUID, on db: any Database) async throws -> Bool {
        try await !among([userID], on: db).isEmpty
    }

    /// The system admins among these, which are people unless the caller says so.
    static func among(
        _ ids: [UUID], _ type: IAMPrincipalType = .user, on db: any Database
    ) async throws -> Set<UUID> {
        guard !ids.isEmpty else { return [] }
        return Set(
            try await bindings(on: db)
                .filter(\.$principalType == type.rawValue).filter(\.$principalID ~~ ids)
                .all().map(\.principalID))
    }

    // MARK: - At least one

    /// Holds the system admins still until the transaction ends, so that two of
    /// them can't remove each other at once. Take it before any row of a person.
    static func lock(on db: any Database) async throws {
        try await AdvisoryLock.acquireTransactionLock(.singleton(.systemAdmins), on: db)
    }

    /// Whether a person is system admin who can sign in and whose policy has no end
    /// date. A service account doesn't count: whether something still signs in as it
    /// isn't known here.
    static func hasLasting(
        besides excluded: UUID? = nil, withoutPolicies replaced: [UUID] = [], on db: any Database
    ) async throws -> Bool {
        let query = bindings(on: db)
            .filter(\.$principalType == IAMPrincipalType.user.rawValue)
            .filter(\.$expiresAt == nil)
            .join(User.self, on: \RoleBinding.$principalID == \User.$id)
            .canSignIn()
        if let excluded { query.filter(\.$principalID != excluded) }
        if !replaced.isEmpty { query.filter(\.$policyID !~ replaced) }
        return try await query.first() != nil
    }

    /// Whether a policy that isn't saved yet would name a lasting system admin.
    static func wouldLast(_ draft: AccessPolicyDraft, on db: any Database) async throws -> Bool {
        guard draft.isForInstallation, draft.endsAt == nil else { return false }
        let people = draft.names.who.filter { $0.type == .user }.map(\.id)
        return try await User.query(on: db).filter(\.$id ~~ people).canSignIn().first() != nil
    }

    /// Refuses to make a service account system admin while something signs in as it
    /// that the author of the policy hasn't seen: its project's admins can add that
    /// until the account is held. Call it in the transaction that saves the policy,
    /// with the accounts held.
    static func requireConfirmedSignIns(of draft: AccessPolicyDraft, on db: any Database) async throws {
        guard !draft.hasEnded else { return }
        let accounts = draft.names.who.filter { $0.type == .serviceAccount }.map(\.id)
        // For one that is system admin already, only system admins could change it.
        let new = try await Set(accounts).subtracting(among(accounts, .serviceAccount, on: db))
        let signIns = try await ServiceAccountSignIn.of(Array(new), on: db)
        guard let unseen = signIns.first(where: { !draft.confirmedSignIns.contains($0.id) }) else { return }
        let name = try await ServiceAccount.find(unseen.serviceAccountId, on: db)?.name ?? "A service account"
        throw Abort(
            .conflict,
            reason:
                "'\(unseen.identity)' signs in as '\(name)' and would become system admin too, which this request doesn't confirm. Preview the policy, check its 'signIns', and send their IDs as 'confirmedSignIns'"
        )
    }

    /// Refuses to remove the last lasting system admin. Call it in the transaction
    /// that removes the person, before anything else.
    static func requireAnother(besides userID: UUID, on db: any Database) async throws {
        // Someone may be making them system admin right now.
        try await lock(on: db)
        guard try await contains(userID, on: db) else { return }
        guard try await hasLasting(on: db), try await !hasLasting(besides: userID, on: db) else { return }
        throw noneLeft
    }

    /// Saves a person whom their organization's directory switches off, unless they
    /// are system admin: no directory decides about those.
    static func saveUnlessAdmin(_ user: User, on db: any Database) async throws -> Bool {
        try await db.transaction { db in
            try await lock(on: db)
            guard try await !contains(user.requireID(), on: db) else { return false }
            try await user.save(on: db)
            return true
        }
    }

    // MARK: - Adding

    /// Makes someone system admin without an end date, unless they are.
    ///
    /// For the first account, an invitation and the command line. Anything else
    /// goes through `AccessPolicyWriter`.
    @discardableResult
    static func add(_ user: User, createdBy: UUID?, on db: any Database) async throws -> Bool {
        let userID = try user.requireID()
        return try await db.transaction { db in
            try await lock(on: db)
            let exists = try await bindings(on: db)
                .filter(\.$principalType == IAMPrincipalType.user.rawValue).filter(\.$principalID == userID)
                .filter(\.$expiresAt == nil).first()
            guard exists == nil else { return false }
            let policy = AccessPolicy(
                organizationID: nil,
                name: [AccessPolicyStore.slug(user.username, limit: 40), permission].filter { !$0.isEmpty }
                    .joined(separator: "-"),
                effect: .allow, permissions: [permission], createdBy: createdBy)
            try await AccessPolicyStore.insertWithFreeName(policy, on: db)
            try await AccessPolicyStore.insertNames(
                of: policy, .init(who: [.user(userID)], places: [.platform]), on: db)
            return true
        }
    }
}

/// An identity that signs in as a service account. Whoever holds it can do all that
/// the account can.
struct ServiceAccountSignIn: Codable, Hashable, Sendable {
    enum Kind: String, Codable { case spiffe, oidc }

    /// The registration or trust. Neither can be edited, so the ID stands for all of it.
    let id: UUID
    let serviceAccountId: UUID
    let kind: Kind
    /// The SPIFFE ID, or the subject of an outside OIDC token.
    let identity: String
    /// Who issues the OIDC token.
    let issuer: String?

    static func of(_ accounts: [UUID], on db: any Database) async throws -> [ServiceAccountSignIn] {
        guard !accounts.isEmpty else { return [] }
        let registrations = try await WorkloadRegistration.query(on: db)
            .filter(\.$serviceAccount.$id ~~ accounts).sort(\.$spiffeID).all()
        let trusts = try await ServiceAccountOIDCTrust.query(on: db)
            .filter(\.$serviceAccount.$id ~~ accounts).sort(\.$issuer).sort(\.$subject).all()
        return try registrations.compactMap { row in
            try row.$serviceAccount.id.map {
                try ServiceAccountSignIn(
                    id: row.requireID(), serviceAccountId: $0, kind: .spiffe, identity: row.spiffeID, issuer: nil)
            }
        }
            + trusts.map {
                try ServiceAccountSignIn(
                    id: $0.requireID(), serviceAccountId: $0.$serviceAccount.id, kind: .oidc, identity: $0.subject,
                    issuer: $0.issuer)
            }
    }
}

/// The service accounts that a request may change although they are system admin.
struct AuthorizedAccountChange {
    /// For accounts that aren't system admin.
    static let none = AuthorizedAccountChange(systemAdmins: [], accounts: [])

    fileprivate let systemAdmins: Set<UUID>
    fileprivate let accounts: [UUID]

    /// Asks again in the transaction that makes the change. A policy that names an
    /// account holds its row, so with the accounts locked here none can become system
    /// admin before the transaction ends.
    func confirm(on db: any Database) async throws {
        try await confirm(accounts, on: db)
    }

    /// - Parameter accounts: all that the transaction changes, which can be more than
    ///   there were when the request was authorized.
    func confirm(_ accounts: [UUID], on db: any Database) async throws {
        guard !accounts.isEmpty else { return }
        try await db.requireSQL().raw(
            "SELECT id FROM service_accounts WHERE id = ANY(\(bind: accounts)) ORDER BY id FOR UPDATE"
        ).run()
        guard try await SystemAdmins.among(accounts, .serviceAccount, on: db).isSubset(of: systemAdmins) else {
            throw Abort(.conflict, reason: "A service account just became system admin. Load it again and retry")
        }
    }
}

extension Request {
    /// Refuses anyone but a system admin to change, delete or sign in as a service
    /// account that is system admin (#2212). Call it after the check of the
    /// permission that the change itself takes.
    func authorizeChange(ofServiceAccounts accounts: [UUID]) async throws -> AuthorizedAccountChange {
        let systemAdmins = try await SystemAdmins.among(accounts, .serviceAccount, on: db)
        if let id = systemAdmins.first {
            let name = try await ServiceAccount.find(id, on: db)?.name ?? id.uuidString
            try await requirePlatformAction(
                "platform:manageSystemAdmins",
                "The service account '\(name)' is system admin, so only a system admin can change or delete it")
        }
        return AuthorizedAccountChange(systemAdmins: systemAdmins, accounts: accounts)
    }

    /// The same for all service accounts of projects that are about to be deleted.
    func authorizeDeletion(ofProjects projects: [UUID]) async throws -> AuthorizedAccountChange {
        try await authorizeChange(ofServiceAccounts: ServiceAccount.ids(in: projects, on: db))
    }
}

extension QueryBuilder {
    /// Only people whose account is active, in a query of or joined with `User`.
    func canSignIn() -> Self {
        filter(User.self, \.$disabledAt == nil)
            .group(.or) { active in
                active.filter(User.self, \.$scimProvisioned == false)
                active.filter(User.self, \.$scimActive == true)
            }
    }
}
