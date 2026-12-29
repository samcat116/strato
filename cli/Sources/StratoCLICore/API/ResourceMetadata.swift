import StratoAPIClient

/// The labels and annotations of one resource.
public struct ResourceMetadata: Equatable, Encodable, Sendable {
    public var labels: [String: String]
    public var annotations: [String: String]

    public init(labels: [String: String] = [:], annotations: [String: String] = [:]) {
        self.labels = labels
        self.annotations = annotations
    }

    /// Nil when the control plane reports neither, because it is older than
    /// labels on this kind of resource and would ignore any it is sent.
    public init?(_ labels: Components.Schemas.ResourceLabels?, _ annotations: Components.Schemas.ResourceAnnotations?) {
        if labels == nil && annotations == nil { return nil }
        self.init(labels: labels?.additionalProperties ?? [:], annotations: annotations?.additionalProperties ?? [:])
    }
}

/// What the user asked to change about a resource's labels and annotations.
public struct MetadataChanges: Sendable {
    private let labels: [String: String]
    private let removedLabels: [String]
    private let annotations: [String: String]
    private let removedAnnotations: [String]

    public init(labels: [String], removedLabels: [String], annotations: [String], removedAnnotations: [String]) throws {
        self.labels = try parseMetadata(labels, flag: "--label") ?? [:]
        self.removedLabels = removedLabels
        self.annotations = try parseMetadata(annotations, flag: "--annotation") ?? [:]
        self.removedAnnotations = removedAnnotations
        for (set, removed) in [(self.labels, removedLabels), (self.annotations, removedAnnotations)] {
            if let key = removed.first(where: { set[$0] != nil }) {
                throw CLIError.config("'\(key)' can't be both set and removed.")
            }
        }
    }

    public var isEmpty: Bool {
        labels.isEmpty && removedLabels.isEmpty && annotations.isEmpty && removedAnnotations.isEmpty
    }

    /// Removing a key that isn't there changes nothing, so a script can run twice.
    public func applied(to current: ResourceMetadata) -> ResourceMetadata {
        var result = current
        for key in removedLabels { result.labels[key] = nil }
        for key in removedAnnotations { result.annotations[key] = nil }
        result.labels.merge(labels) { $1 }
        result.annotations.merge(annotations) { $1 }
        return result
    }
}

/// Parses repeated `KEY=VALUE` options. The first `=` ends the key, as it does
/// in the API's filters. Nil when there are none.
public func parseMetadata(_ entries: [String], flag: String) throws -> [String: String]? {
    guard !entries.isEmpty else { return nil }
    var result: [String: String] = [:]
    for entry in entries {
        guard let separator = entry.firstIndex(of: "="), separator != entry.startIndex else {
            throw CLIError.config("Invalid \(flag) '\(entry)'; expected KEY=VALUE.")
        }
        let key = String(entry[..<separator])
        guard result.updateValue(String(entry[entry.index(after: separator)...]), forKey: key) == nil else {
            throw CLIError.config("\(flag) sets '\(key)' twice.")
        }
    }
    return result
}

/// One line for a table cell: `key=value` pairs in the order of their keys.
public func formatMetadata(_ values: [String: String]?) -> String {
    (values ?? [:]).sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: ", ")
}
