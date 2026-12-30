import Fluent
import Vapor

// The acting principal of a request (issue #495).
//
// Before JWT-SVIDs, every authenticated request was a user: sessions and API
// keys both resolve to a `User`, so `auth.get(User.self)` *was* the principal.
// Machine principals (service accounts, registered workloads) have been Cedar
// principals since #491 but had no way to present themselves on the HTTP API.
//
// This is the seam that generalizes the request path without generalizing the
// evaluator, which already takes an `IAMPrincipal`. Everything downstream —
// `req.can`, `req.authorize`, `req.canFilter`, the default-deny middleware —
// asks for the acting principal instead of the user.

extension Request {
    /// The principal acting on this request, or nil when unauthenticated.
    ///
    /// A user session or API key wins over a workload credential: if both are
    /// somehow present, the human identity is the more specific one and the one
    /// the audit trail already understands.
    var actingPrincipal: IAMPrincipal? {
        if let user = auth.get(User.self), let userID = user.id {
            return .user(userID)
        }
        if let accountID = serviceAccountToken?.$serviceAccount.id { return .serviceAccount(accountID) }
        return authenticatedWorkload?.principal
    }

    /// The acting principal, or `.unauthorized`.
    func requireActingPrincipal() throws -> IAMPrincipal {
        guard let principal = actingPrincipal else {
            throw Abort(.unauthorized, reason: "Not authenticated")
        }
        return principal
    }

    /// The caller as a mutation, an event or an idempotency key records it.
    ///
    /// Recording who acted needs no person, so it is apart from
    /// `requireActingUser`, which decides whether a machine may act at all.
    func requireMutationActor() throws -> MutationActor {
        MutationActor(principal: try requireActingPrincipal())
    }

    /// The caller's id for a column that references `users`, such as
    /// `created_by_id`. Nil for a machine: those columns say which person made
    /// a row, and the resource event and the audit log name the machine.
    var actingUserID: UUID? { auth.get(User.self)?.id }

    /// The caller's name in an audit record: a username, or the SPIFFE ID a
    /// machine authenticated with.
    var auditUsername: String? {
        auth.get(User.self)?.username ?? authenticatedWorkload?.spiffeID.uri
            ?? serviceAccountToken?.trust.subject
    }

    /// What an audit record of this request adds about the machine that made
    /// it. Empty for a person.
    func auditActorMetadata() async -> [String: String] {
        guard auth.get(User.self) == nil, let principal = actingPrincipal else { return [:] }
        var metadata = await MachinePrincipalNames.auditMetadata(for: principal, on: db)
        if let token = serviceAccountToken {
            metadata["actorTrustId"] = token.$trust.id.uuidString
            metadata["actorIssuer"] = token.trust.issuer
            metadata["actorSubject"] = token.trust.subject
        }
        return metadata
    }

    /// Reject a machine principal on a surface that structurally needs a human
    /// user record: starting an organization, inviting somebody to one, making
    /// a credential a person answers for. Say why at each call. Everywhere
    /// else a machine may do what its roles allow.
    ///
    /// A 403 with a reason, not the bare 401 an `auth.require(User.self)` would
    /// produce: the credential authenticated fine, it just cannot act here.
    func requireActingUser(_ surface: String) throws -> User {
        if let user = auth.get(User.self) { return user }
        if isWorkloadAuthenticated {
            throw Abort(
                .forbidden,
                reason: "\(surface) is only available to user principals, not workload credentials")
        }
        throw Abort(.unauthorized, reason: "Not authenticated")
    }
}
