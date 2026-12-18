import StratoAPIClient

/// Requests a sandbox stop. A plain stop sends no body, which the control
/// plane reads as the historical pause: the microVM stays resident and keeps
/// its memory reservation. `suspend` asks for a verified checkpoint followed
/// by VMM destruction, which frees the guest's host memory until the next
/// start or exec restores it (STR-312).
public func requestSandboxStop(
    _ client: any APIProtocol, sandboxID: String, suspend: Bool
) async throws -> AcceptedMutation {
    let accepted = try await client.stopSandbox(
        path: .init(sandboxID: sandboxID), body: suspend ? .json(.init(suspend: true)) : nil
    ).accepted.body.json
    return AcceptedMutation(id: accepted.mutationId)
}
