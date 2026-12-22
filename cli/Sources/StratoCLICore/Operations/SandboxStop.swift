import StratoAPIClient

/// How `strato sandbox stop` asks the control plane to stop a sandbox (STR-312).
public enum SandboxStopMode: Sendable, Equatable {
    /// No body: the control plane suspends when the host can checkpoint the
    /// sandbox and its storage quota can hold the checkpoint, and pauses
    /// otherwise.
    case automatic
    /// `suspend=true`: checkpoint, verify, then destroy the microVM, freeing its
    /// host memory. Refused rather than downgraded when that can't be admitted.
    case suspend
    /// `suspend=false`: the microVM stays resident and keeps its memory.
    case pause
}

/// Requests a sandbox stop in the given mode.
public func requestSandboxStop(
    _ client: any APIProtocol, sandboxID: String, mode: SandboxStopMode
) async throws -> AcceptedMutation {
    let body: Operations.StopSandbox.Input.Body? =
        switch mode {
        case .automatic: nil
        case .suspend: .json(.init(suspend: true))
        case .pause: .json(.init(suspend: false))
        }
    let accepted = try await client.stopSandbox(path: .init(sandboxID: sandboxID), body: body)
        .accepted.body.json
    return AcceptedMutation(id: accepted.mutationId)
}
