/// Shared names for identifiers that travel through Strato's console and OTLP logs.
///
/// These keys follow OpenTelemetry semantic conventions where one exists and use
/// dot-separated Strato namespaces for product-specific resources.
public enum LogMetadata {
    public enum Key {
        public static let serviceName = "service.name"
        public static let serviceInstanceID = "service.instance.id"
        public static let deploymentEnvironmentName = "deployment.environment.name"
        public static let serviceVersion = "service.version"

        public static let requestID = "strato.request.id"
        public static let operationID = "strato.operation.id"
        public static let agentID = "strato.agent.id"
        public static let agentName = "strato.agent.name"
        public static let agentIdentity = "strato.agent.identity"
        public static let vmID = "strato.vm.id"
        public static let sandboxID = "strato.sandbox.id"
        public static let resourceID = "strato.resource.id"
        public static let projectID = "strato.project.id"
        public static let sessionID = "strato.session.id"
        public static let sessionKind = "strato.session.kind"
    }

    /// Select the canonical entity key for the two guest-exec resource kinds.
    public static func guestResourceIDKey(for kind: GuestResourceKind) -> String {
        switch kind {
        case .virtualMachine: Key.vmID
        case .sandbox: Key.sandboxID
        case .unspecified, .UNRECOGNIZED: Key.resourceID
        }
    }
}
