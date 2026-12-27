/// One finished round trip to a Firecracker API socket, for a caller that wants
/// to measure them. This package has no metrics of its own.
public struct FirecrackerAPICall: Sendable {
    public enum Outcome: Sendable {
        case succeeded
        /// Firecracker answered with an error status.
        case rejected(statusCode: Int)
        /// No answer came back, or none in time.
        case failed(FirecrackerError?)
    }

    /// Method and resource, such as `PUT /drives`. IDs in the path are left
    /// out, which keeps the set of names small enough to be a metric label.
    public let name: String
    public let outcome: Outcome
    public let elapsed: Duration

    public typealias Observer = @Sendable (FirecrackerAPICall) -> Void

    /// `/drives/rootfs` is `/drives`, but `/snapshot/create` stays whole: its
    /// second part is the action, not an ID.
    static func name(method: String, path: String) -> String {
        let parts = path.split(separator: "/")
        let resource =
            switch parts.first {
            case "drives", "network-interfaces": parts.prefix(1)
            default: parts.prefix(2)
            }
        return "\(method) /\(resource.joined(separator: "/"))"
    }
}
