import Fluent
import Vapor

extension Request {
    /// Fetch a sandbox and enforce a canonical action on it in one call, through
    /// the evaluator.
    ///
    /// The per-handler defense-in-depth complement to `AuthorizationMiddleware`,
    /// mirroring `authorizedVM(_:action:)`: individual sandbox handlers
    /// should not rely solely on the middleware's path-prefix guard for
    /// object-level authorization.
    ///
    /// - Throws: `.unauthorized` if unauthenticated, `.notFound` if the sandbox
    ///   does not exist, `.forbidden` if the user lacks `action` on it.
    func authorizedSandbox(_ sandboxID: UUID, action: String) async throws -> Sandbox {
        try await authorizedResource(sandboxID, as: Sandbox.self, nodeType: .sandbox, action: action)
    }

    /// Resolve a sandbox id supplied in another resource's request body. The
    /// twin of `reachableVM(_:action:)`, for the same reason: `404` for both a
    /// missing and an unauthorized sandbox, so the endpoint cannot be swept to
    /// learn which ids exist in another project (STR-410). Use
    /// `authorizedSandbox(_:action:)` when the sandbox is the route's subject.
    func reachableSandbox(_ sandboxID: UUID, action: String) async throws -> Sandbox {
        guard let sandbox = try await Sandbox.find(sandboxID, on: db),
            try await can(action, on: IAMNode(type: .sandbox, id: sandboxID))
        else {
            throw Abort(.notFound, reason: "Sandbox \(sandboxID) not found")
        }
        return sandbox
    }
}
