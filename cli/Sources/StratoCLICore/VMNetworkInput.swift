import Foundation
import StratoAPIClient

/// Single-interface flags use the legacy scalar fields. A file preserves NIC slot order.
public struct VMNetworkInput: Sendable {
    public typealias Interface = Components.Schemas.CreateVMNetworkInterfaceRequest
    public let single: Interface?
    public let interfaces: [Interface]?

    public init(id: String?, name: String?, securityGroups: [String], file: String?) throws {
        if let file {
            guard id == nil, name == nil, securityGroups.isEmpty else {
                throw CLIError.config(
                    "--network-interfaces cannot be combined with --network, --network-name or --security-group.")
            }
            let handle = try FileHandle(forReadingFrom: URL(fileURLWithPath: file))
            defer { try? handle.close() }
            let maximum = 64 * 1024
            let data = try handle.read(upToCount: maximum + 1) ?? Data()
            guard data.count <= maximum else {
                throw CLIError.config("--network-interfaces file exceeds 64 KiB.")
            }
            guard let objects = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]],
                (1...8).contains(objects.count)
            else {
                throw CLIError.config("--network-interfaces requires a JSON array of 1 to 8 network interfaces.")
            }
            // A misspelled group selector would otherwise silently choose the project's default group.
            for (index, object) in objects.enumerated() {
                for key in object.keys.sorted() where Interface.CodingKeys(rawValue: key) == nil {
                    throw CLIError.config("Unknown field: networkInterfaces[\(index)].\(key)")
                }
            }
            guard let list = try? JSONDecoder().decode([Interface].self, from: data) else {
                throw CLIError.config("Invalid field type in --network-interfaces.")
            }
            for (index, interface) in list.enumerated() {
                try Self.validate(interface, path: "networkInterfaces[\(index)]")
            }
            interfaces = list
            single = nil
        } else {
            guard (id == nil) != (name == nil) else {
                throw CLIError.config("Specify exactly one of --network, --network-name or --network-interfaces.")
            }
            let interface = Interface(
                networkId: id, networkName: name, securityGroupIds: securityGroups.isEmpty ? nil : securityGroups)
            try Self.validate(interface, path: "network")
            single = interface
            interfaces = nil
        }
    }

    public static func validate(_ interface: Interface, path: String) throws {
        guard (interface.networkId == nil) != (interface.networkName == nil) else {
            throw CLIError.config("\(path) requires exactly one of networkId or networkName.")
        }
        if let id = interface.networkId, UUID(uuidString: id) == nil {
            throw CLIError.config("\(path) requires a UUID for the network id.")
        }
        if let name = interface.networkName, name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            throw CLIError.config("\(path) requires a non-empty network name.")
        }
        if let groups = interface.securityGroupIds,
            groups.count > 5 || groups.contains(where: { UUID(uuidString: $0) == nil })
        {
            throw CLIError.config("\(path) accepts up to five security group UUIDs.")
        }
        if let mtu = interface.mtu, !(68...65_535).contains(mtu) {
            throw CLIError.config("\(path).mtu must be between 68 and 65535.")
        }
    }
}
