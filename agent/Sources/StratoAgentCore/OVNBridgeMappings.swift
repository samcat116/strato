import Foundation

/// The local OVS `ovn-bridge-mappings` external-id, which maps OVN provider
/// networks (physnets) to OVS bridges as a comma-separated `physnet:bridge` list.
public enum OVNBridgeMappings {
    public struct Mapping: Sendable, Hashable, CustomStringConvertible {
        public let physnet: String
        public let bridge: String

        public init(physnet: String, bridge: String) {
            self.physnet = physnet
            self.bridge = bridge
        }

        public var description: String { "\(physnet):\(bridge)" }
    }

    /// Entries that aren't a pair are dropped.
    public static func parse(_ text: String?) -> [Mapping] {
        (text ?? "").split(separator: ",").compactMap { entry in
            let parts = entry.split(separator: ":", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
            guard parts.count == 2, !parts[0].isEmpty else { return nil }
            return Mapping(physnet: parts[0], bridge: parts[1])
        }
    }

    public static func format(_ mappings: [Mapping]) -> String {
        mappings.map(\.description).joined(separator: ",")
    }
}
