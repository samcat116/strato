import StratoAPIClient

/// Requests a snapshot of a sandbox. Suspending implies stopping, which the API
/// wants spelled out.
public func requestSandboxSnapshot(
    _ client: any APIProtocol, sandboxID: String, name: String?, stop: Bool, suspend: Bool, ttlSeconds: Int?
) async throws -> (AcceptedMutation, Components.Schemas.SandboxSnapshot) {
    let accepted = try await client.createSandboxSnapshot(
        path: .init(sandboxID: sandboxID),
        body: .json(
            .init(
                name: name, stop: stop || suspend ? true : nil, suspend: suspend ? true : nil,
                ttlSeconds: ttlSeconds))
    ).accepted.body.json
    return (AcceptedMutation(id: accepted.mutationId), accepted.resource)
}
