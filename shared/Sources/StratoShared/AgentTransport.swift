/// Transport settings that the two ends of the agent connection must agree on.
public enum AgentTransport {
    /// Observed-state reports grow with placement count. The default 16 KiB
    /// WebSocket limit is too small for a host with hundreds of workloads.
    /// Desired state is fetched over HTTP with its own independent body limit.
    public static let maxWebSocketFrameSize = 1 << 24
    public static let desiredStateContentType = "application/protobuf"
}
