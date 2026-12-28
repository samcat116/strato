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
        return authenticatedWorkload?.principal
    }

    /// The acting principal, or `.unauthorized`.
    func requireActingPrincipal() throws -> IAMPrincipal {
        guard let principal = actingPrincipal else {
            throw Abort(.unauthorized, reason: "Not authenticated")
        }
        return principal
    }

    /// Reject a machine principal on a surface that structurally needs a human
    /// user record — the self-scoped identity plane (your API keys, your
    /// passkeys, your OAuth sessions), where "you" has no meaning for a service
    /// account.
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
