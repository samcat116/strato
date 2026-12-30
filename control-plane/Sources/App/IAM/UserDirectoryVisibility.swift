import Fluent
import Foundation
import Vapor

/// Which user records a caller may see — the scoping question `GET /api/users`
/// asks, and the identity-plane counterpart to `ProjectVisibility` (issue #687).
///
/// It is the same narrow-then-decide split, for the same reason. Narrowing
/// derives, in SQL, the records the caller could conceivably reach and decides
/// nothing; every candidate that carries a row still goes through the ordinary
/// `user:read` check, so blocks and conditions land exactly as they do on `GET /api/users/:userID`.
///
/// What it replaced was a full-table fetch of every account in the
/// installation, each one then evaluated on its own — the shape `/api/vms` and
/// the project-scoped lists were already cured of.
///
/// Unlike the project case the narrowing here is *exact* rather than merely a
/// superset, and that is a property of the identity plane rather than of this
/// type: a `User` record is parentless (`IAMResourceTree.chain` for a user node
/// is the node itself), so nothing is ever `in` one. A role binding reaches a
/// user record only by hanging on that record — an org-level binding grants
/// nothing on the org's members — and the tier-1 `platform-user-self` permit
/// reaches exactly the caller's own record. Every other way in belongs to
/// `platform-system-admin`, which is why an admin is not narrowed at all.
struct UserDirectoryVisibility: Sendable {

    /// The user records to narrow the directory query to, or nil when no bound
    /// can be derived and the query must not be narrowed at all.
    ///
    /// Nil means "every account is a candidate", not "everything is visible":
    /// a system admin still has each record they see decided below.
    let candidateUserIDs: [UUID]?

    // MARK: - Narrowing

    /// Resolve the caller's candidate user records.
    static func resolve(on req: Request) async throws -> UserDirectoryVisibility {
        // The same single `isSystemAdmin` read outside the evaluator that
        // `ProjectVisibility` documents: it can only *skip* narrowing, never
        // grant. An admin's reach is the tier-1 policy rather than a binding,
        // so a bindings-derived candidate set would be just their own record
        // and would hide the directory the evaluator allows.
        let caller = try await CallerBindings.load(on: req)
        guard !caller.isSystemAdmin else { return UserDirectoryVisibility(candidateUserIDs: nil) }

        var candidates = Set(try await caller.nodes([.user], on: req.db).map(\.id))
        // `platform-user-self`: a person's own record, always a candidate.
        if let userID = req.actingUserID { candidates.insert(userID) }
        return UserDirectoryVisibility(candidateUserIDs: Array(candidates))
    }

    // MARK: - Deciding

    /// The records among `userIDs` the caller may actually read, decided by the
    /// evaluator in one batch (#687) — the residue the narrowing above
    /// deliberately leaves to it.
    func readableUsers(among userIDs: some Sequence<UUID>, on req: Request) async throws -> Set<UUID> {
        let nodes = Set(userIDs).map { IAMNode(type: .user, id: $0) }
        return Set(try await req.canFilter("user:read", on: nodes).map(\.id))
    }
}
