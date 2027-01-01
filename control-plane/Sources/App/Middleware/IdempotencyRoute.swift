import Vapor

extension Route {
    /// Declare only routes whose every successful mutation path reserves and
    /// completes a principal-scoped claim in the mutation's transaction.
    /// Credential/session minting and partially participating handlers must
    /// stay unmarked. See docs/architecture/idempotency.md for the inventory.
    @discardableResult
    func supportsIdempotency(commitsResponseBody: Bool = false) -> Route {
        precondition(IdempotencyMiddleware.isMutation(method))
        userInfo["strato.idempotency.supported"] = true
        userInfo["strato.idempotency.commitsResponseBody"] = commitsResponseBody
        return self
    }

    /// The handler encodes and stores the first response in the mutation
    /// transaction. Replays may use it after checking current permissions.
    var commitsIdempotencyResponseBody: Bool {
        userInfo["strato.idempotency.commitsResponseBody"] as? Bool == true
    }

    var isIdempotencySupported: Bool {
        userInfo["strato.idempotency.supported"] as? Bool == true
    }
}
