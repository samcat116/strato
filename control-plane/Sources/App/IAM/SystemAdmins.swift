import Fluent
import Foundation
import Vapor

/// Who runs the whole installation (#2008): the people whom a policy with
/// `system-admin` names.
///
/// Such a policy belongs to no organization and applies to `IAMNode.platform`. It
/// is the one policy that reaches the `platform:*` actions. It names people and
/// nothing else, so nobody becomes system admin through a group or a label.
///
/// The Cedar policy `platform-system-admin` decides what a system admin may do. It
/// asks for an attribute of the person, which is loaded from here
/// (`IAMPrincipalFacts`).
enum SystemAdmins {
    /// What the policy lists as its only permission.
    static let permission = "system-admin"

    static let noneLeft = Abort(
        .conflict,
        reason:
            "The installation would have no system admin left. One person needs 'system-admin' by name, without an end date"
    )

    /// The rows that make people system admins now.
    static func bindings(at now: Date = Date(), on db: any Database) -> QueryBuilder<RoleBinding> {
        RoleBinding.query(on: db)
            .join(AccessPolicy.self, on: \RoleBinding.$policyID == \AccessPolicy.$id)
            .filter(AccessPolicy.self, \.$organizationID == nil)
            .filter(\.$nodeType == IAMNodeType.platform.rawValue)
            .filter(\.$principalType == IAMPrincipalType.user.rawValue)
            .active(at: now)
    }

    static func contains(_ userID: UUID, on db: any Database) async throws -> Bool {
        try await bindings(on: db).filter(\.$principalID == userID).first() != nil
    }

    /// The system admins among these people.
    static func among(_ userIDs: [UUID], on db: any Database) async throws -> Set<UUID> {
        guard !userIDs.isEmpty else { return [] }
        return Set(try await bindings(on: db).filter(\.$principalID ~~ userIDs).all().map(\.principalID))
    }

    // MARK: - At least one

    /// Holds the system admins still until the transaction ends, so that two of
    /// them can't remove each other at once. Take it before any row of a person.
    static func lock(on db: any Database) async throws {
        try await AdvisoryLock.acquireTransactionLock(.singleton(.systemAdmins), on: db)
    }

    /// Whether someone is system admin who can sign in and whose policy has no end
    /// date.
    static func hasLasting(
        besides excluded: UUID? = nil, withoutPolicies replaced: [UUID] = [], on db: any Database
    ) async throws -> Bool {
        let query = bindings(on: db)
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
        return try await User.query(on: db).filter(\.$id ~~ draft.names.who.map(\.id)).canSignIn().first() != nil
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
            let exists = try await bindings(on: db).filter(\.$principalID == userID).filter(\.$expiresAt == nil).first()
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
