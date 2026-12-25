import StratoAPIClient

/// One sandbox made by `strato sandbox fork`, and its entry in `-o json`.
public struct SandboxFork: Codable, Equatable, Sendable {
    public enum Status: String, Codable, Sendable {
        /// Accepted, and not known to have started or failed.
        case pending
        case succeeded, failed
    }

    public let id: String
    public let name: String
    public let operationId: String
    public var status = Status.pending
    public var error: String?

    /// Every entry has the same fields, so `error` is written as null too.
    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(name, forKey: .name)
        try container.encode(operationId, forKey: .operationId)
        try container.encode(status, forKey: .status)
        try container.encode(error, forKey: .error)
    }
}

/// Asks for `count` forks of a snapshot. The server accepts all or none.
public func forkSandboxSnapshot(
    _ client: any APIProtocol, sandboxID: String, snapshotID: String,
    request: Components.Schemas.ForkSandboxSnapshotRequest
) async throws -> [SandboxFork] {
    try await client.forkSandboxSnapshot(
        path: .init(sandboxID: sandboxID, snapshotID: snapshotID), body: .json(request)
    ).accepted.body.json.forks.map {
        SandboxFork(id: $0.resource.id ?? "", name: $0.resource.name, operationId: $0.mutationId)
    }
}

/// Waits until every fork runs or has failed. One that fails, or can't be
/// followed to its end, doesn't keep the others from being reported.
public func waitForForks(
    _ forks: [SandboxFork], client: any APIProtocol, waiter: OperationWaiter? = nil
) async throws -> [SandboxFork] {
    // At most 4 requests a second together. The server allows 300 a minute by
    // default, and other commands may need some of them.
    let waiter = waiter ?? OperationWaiter(pollInterval: max(2, Double(forks.count) / 4))
    return try await withThrowingTaskGroup(of: (Int, SandboxFork).self) { group in
        for (index, fork) in forks.enumerated() {
            group.addTask {
                var fork = fork
                do {
                    try await waiter.wait(for: AcceptedMutation(id: fork.operationId), client: client)
                    fork.status = .succeeded
                } catch {
                    guard let error = CLIError.from(error) else { throw error }
                    if case .operationFailed(_, let message) = error {
                        fork.status = .failed
                        fork.error = message
                    } else {
                        fork.error = error.description
                    }
                }
                return (index, fork)
            }
        }
        var finished = forks
        for try await (index, fork) in group { finished[index] = fork }
        return finished
    }
}
