import Dispatch

/// Runs calls that block on a thread of their own. In an async test they would take
/// one of the few threads that the code under test and all other tests run on.
package func offPool<Result: Sendable>(_ body: @escaping @Sendable () throws -> Result) async throws -> Result {
    try await withCheckedThrowingContinuation { continuation in
        DispatchQueue.global().async { continuation.resume(with: Swift.Result(catching: body)) }
    }
}
