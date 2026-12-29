import Foundation
import StratoShared

/// One address in the EC2 `meta-data/` tree.
///
/// Keeping the parsed path as a value makes the router responsible only for
/// syntax. The renderer remains the single authority on which keys one
/// `InstanceMetadata` snapshot can actually answer.
public enum EC2MetadataPath: Sendable, Equatable, Hashable {
    public enum NetworkInterfaceLeaf: Sendable, Equatable, Hashable {
        case deviceNumber
        case ipv6s
        case localHostname
        case localIPv4s
        case mac
        case ownerID
        case subnetID
        case subnetIPv4CIDRBlock
        case subnetIPv6CIDRBlocks
    }

    case index
    case hostname
    /// Only there while the VM may use a bucket (#1682).
    case iam
    case securityCredentials
    /// Not rendered from the snapshot, which has no credentials in it.
    case roleCredentials(role: String)
    case instanceID
    case ipv6
    case localHostname
    case localIPv4
    case mac
    case network
    case networkInterfaces
    case networkMACs
    case networkInterface(macAddress: String)
    case networkInterfaceLeaf(macAddress: String, leaf: NetworkInterfaceLeaf)
    case placement
    case availabilityZone
    case region
    case publicKeys
    case publicKey(index: Int)
    case publicKeyOpenSSH(index: Int)
    case tags
    case instanceTags
    case instanceTag(key: String)

    /// Parses path components below `/latest/meta-data/`.
    public static func parse(_ components: [String]) -> EC2MetadataPath? {
        switch components {
        case []: return .index
        case ["hostname"]: return .hostname
        case ["iam"]: return .iam
        case ["iam", "security-credentials"]: return .securityCredentials
        case ["instance-id"]: return .instanceID
        case ["ipv6"]: return .ipv6
        case ["local-hostname"]: return .localHostname
        case ["local-ipv4"]: return .localIPv4
        case ["mac"]: return .mac
        case ["network"]: return .network
        case ["network", "interfaces"]: return .networkInterfaces
        case ["network", "interfaces", "macs"]: return .networkMACs
        case ["placement"]: return .placement
        case ["placement", "availability-zone"]: return .availabilityZone
        case ["placement", "region"]: return .region
        case ["public-keys"]: return .publicKeys
        case ["tags"]: return .tags
        case ["tags", "instance"]: return .instanceTags
        default:
            break
        }

        if components.count == 3, components.starts(with: ["iam", "security-credentials"]) {
            return .roleCredentials(role: components[2])
        }
        if components.count == 3, components[0] == "tags", components[1] == "instance" {
            return .instanceTag(key: components[2])
        }
        if components.count == 2, components[0] == "public-keys",
            let index = canonicalIndex(components[1])
        {
            return .publicKey(index: index)
        }
        if components.count == 3, components[0] == "public-keys", components[2] == "openssh-key",
            let index = canonicalIndex(components[1])
        {
            return .publicKeyOpenSSH(index: index)
        }
        if components.count == 4, components.starts(with: ["network", "interfaces", "macs"]) {
            return .networkInterface(macAddress: components[3])
        }
        if components.count == 5, components.starts(with: ["network", "interfaces", "macs"]),
            let leaf = NetworkInterfaceLeaf(rawValue: components[4])
        {
            return .networkInterfaceLeaf(macAddress: components[3], leaf: leaf)
        }
        return nil
    }

    private static func canonicalIndex(_ raw: String) -> Int? {
        guard let index = Int(raw), index >= 0, String(index) == raw else { return nil }
        return index
    }
}

extension EC2MetadataPath.NetworkInterfaceLeaf {
    fileprivate init?(rawValue: String) {
        switch rawValue {
        case "device-number": self = .deviceNumber
        case "ipv6s": self = .ipv6s
        case "local-hostname": self = .localHostname
        case "local-ipv4s": self = .localIPv4s
        case "mac": self = .mac
        case "owner-id": self = .ownerID
        case "subnet-id": self = .subnetID
        case "subnet-ipv4-cidr-block": self = .subnetIPv4CIDRBlock
        case "subnet-ipv6-cidr-blocks": self = .subnetIPv6CIDRBlocks
        default: return nil
        }
    }

    fileprivate var rawValue: String {
        switch self {
        case .deviceNumber: return "device-number"
        case .ipv6s: return "ipv6s"
        case .localHostname: return "local-hostname"
        case .localIPv4s: return "local-ipv4s"
        case .mac: return "mac"
        case .ownerID: return "owner-id"
        case .subnetID: return "subnet-id"
        case .subnetIPv4CIDRBlock: return "subnet-ipv4-cidr-block"
        case .subnetIPv6CIDRBlocks: return "subnet-ipv6-cidr-blocks"
        }
    }
}

extension EC2MetadataPath.NetworkInterfaceLeaf: CaseIterable {
    public static let allCases: [Self] = [
        .deviceNumber,
        .ipv6s,
        .localHostname,
        .localIPv4s,
        .mac,
        .ownerID,
        .subnetID,
        .subnetIPv4CIDRBlock,
        .subnetIPv6CIDRBlocks,
    ]
}

/// One address in EC2's `dynamic/` tree.
public enum EC2DynamicPath: Sendable, Equatable, Hashable {
    case index
    case instanceIdentity
    case instanceIdentityDocument

    /// Parses path components below `/latest/dynamic/`.
    public static func parse(_ components: [String]) -> EC2DynamicPath? {
        switch components {
        case []: return .index
        case ["instance-identity"]: return .instanceIdentity
        case ["instance-identity", "document"]: return .instanceIdentityDocument
        default: return nil
        }
    }
}

/// Guest-disclosure policy that is not itself instance metadata.
///
/// Placement defaults off because it exposes the site and receiving agent. A
/// future per-project setting can opt in by passing this policy without
/// changing the EC2 document shape or the shared `InstanceMetadata` model.
public struct EC2MetadataRenderOptions: Sendable, Equatable {
    public let disclosePlacement: Bool

    public init(disclosePlacement: Bool = false) {
        self.disclosePlacement = disclosePlacement
    }
}

/// Renders the EC2 projection of one `InstanceMetadata` value.
public enum EC2MetadataRenderer {
    /// Renders the EC2 document as Firecracker's nested MMDS data store.
    ///
    /// MMDS is an object tree rather than a read-through HTTP router, so each
    /// leaf is copied from the same path renderer the OVN transport uses. A
    /// metadata refresh replaces this entire value; an empty object therefore
    /// means "serve nothing" rather than "leave the previous snapshot alone".
    public static func mmdsDocument(
        for metadata: InstanceMetadata,
        options: EC2MetadataRenderOptions = .init()
    ) -> JSONValue {
        guard metadata.isServiceEnabled else { return .object([:]) }

        var metaData: [String: JSONValue] = [:]
        insert(.instanceID, as: "instance-id", metadata: metadata, options: options, into: &metaData)
        insert(.hostname, as: "hostname", metadata: metadata, options: options, into: &metaData)
        insert(.localHostname, as: "local-hostname", metadata: metadata, options: options, into: &metaData)
        insert(.localIPv4, as: "local-ipv4", metadata: metadata, options: options, into: &metaData)
        insert(.ipv6, as: "ipv6", metadata: metadata, options: options, into: &metaData)
        insert(.mac, as: "mac", metadata: metadata, options: options, into: &metaData)

        var interfaces: [String: JSONValue] = [:]
        for nic in metadata.nics.values {
            let macAddress = nic.macAddress.lowercased()
            var leaves: [String: JSONValue] = [:]
            for leaf in EC2MetadataPath.NetworkInterfaceLeaf.allCases {
                guard
                    let value = render(
                        .networkInterfaceLeaf(macAddress: macAddress, leaf: leaf),
                        for: metadata,
                        options: options)
                else { continue }
                leaves[leaf.rawValue] = .string(value)
            }
            interfaces[macAddress] = .object(leaves)
        }
        if !interfaces.isEmpty {
            metaData["network"] = .object([
                "interfaces": .object([
                    "macs": .object(interfaces)
                ])
            ])
        }

        if options.disclosePlacement {
            var placement: [String: JSONValue] = [:]
            insert(
                .availabilityZone, as: "availability-zone", metadata: metadata,
                options: options, into: &placement)
            insert(.region, as: "region", metadata: metadata, options: options, into: &placement)
            if !placement.isEmpty { metaData["placement"] = .object(placement) }
        }

        let keys = servableSSHKeys(metadata)
        if !keys.isEmpty {
            metaData["public-keys"] = .object(
                Dictionary(
                    uniqueKeysWithValues: keys.indices.map { index in
                        (String(index), .object(["openssh-key": .string(keys[index])]))
                    }))
        }

        let tags = servableTags(metadata.tags.values)
        if !tags.isEmpty {
            metaData["tags"] = .object([
                "instance": .object(tags.mapValues(JSONValue.string))
            ])
        }

        var latest: [String: JSONValue] = [
            "meta-data": .object(metaData),
            "user-data": .string(CloudInitProvisioner.userDataDocument(for: metadata)),
        ]
        if let identity = render(.instanceIdentityDocument, for: metadata, options: options) {
            latest["dynamic"] = .object([
                "instance-identity": .object([
                    "document": .string(identity)
                ])
            ])
        }

        return .object(["latest": .object(latest)])
    }

    public static func render(
        _ path: EC2MetadataPath,
        for metadata: InstanceMetadata,
        options: EC2MetadataRenderOptions = .init()
    ) -> String? {
        let primaryNIC = metadata.nics.values.first

        switch path {
        case .index:
            var keys = ["instance-id"]
            if metadata.hasHostname { keys += ["hostname", "local-hostname"] }
            if metadata.hasBucketAccess { keys.append("iam/") }
            if primaryNIC?.hasIpAddress == true { keys.append("local-ipv4") }
            if primaryNIC?.hasIpv6Address == true { keys.append("ipv6") }
            if primaryNIC != nil { keys.append("mac") }
            if !metadata.nics.values.isEmpty { keys.append("network/") }
            if options.disclosePlacement && (metadata.hasAvailabilityZone || metadata.hasRegion) {
                keys.append("placement/")
            }
            if !servableSSHKeys(metadata).isEmpty { keys.append("public-keys/") }
            if !servableTags(metadata.tags.values).isEmpty { keys.append("tags/") }
            return listing(keys)

        case .hostname, .localHostname:
            return metadata.optionalHostname
        case .iam:
            return metadata.hasBucketAccess ? "security-credentials/" : nil
        case .securityCredentials:
            return metadata.optionalBucketAccess.map(role)
        case .roleCredentials:
            return nil
        case .instanceID:
            return metadata.instanceID
        case .ipv6:
            return primaryNIC.flatMap { $0.optionalIpv6Address }
        case .localIPv4:
            return primaryNIC.flatMap { $0.optionalIpAddress }
        case .mac:
            return primaryNIC?.macAddress.lowercased()

        case .network:
            guard !metadata.nics.values.isEmpty else { return nil }
            return "interfaces/"
        case .networkInterfaces:
            guard !metadata.nics.values.isEmpty else { return nil }
            return "macs/"
        case .networkMACs:
            guard !metadata.nics.values.isEmpty else { return nil }
            return listing(Set(metadata.nics.values.map { "\($0.macAddress.lowercased())/" }))
        case .networkInterface(let macAddress):
            guard let match = interface(macAddress, in: metadata) else { return nil }
            return listing(interfaceKeys(for: match.nic, metadata: metadata))
        case .networkInterfaceLeaf(let macAddress, let leaf):
            guard let match = interface(macAddress, in: metadata) else { return nil }
            return render(leaf, nic: match.nic, index: match.index, metadata: metadata)

        case .placement:
            guard options.disclosePlacement else { return nil }
            var keys: [String] = []
            if metadata.hasAvailabilityZone { keys.append("availability-zone") }
            if metadata.hasRegion { keys.append("region") }
            guard !keys.isEmpty else { return nil }
            return listing(keys)
        case .availabilityZone:
            guard options.disclosePlacement else { return nil }
            return metadata.optionalAvailabilityZone
        case .region:
            guard options.disclosePlacement else { return nil }
            return metadata.optionalRegion

        case .publicKeys:
            let keys = servableSSHKeys(metadata)
            guard !keys.isEmpty else { return nil }
            // EC2's listing is `index=key-name`, not a directory entry. The
            // crawler turns each line back into `index/openssh-key`.
            return keys.indices
                .map { "\($0)=strato-key-\($0)" }
                .joined(separator: "\n")
        case .publicKey(let index):
            guard servableSSHKeys(metadata).indices.contains(index) else { return nil }
            return "openssh-key"
        case .publicKeyOpenSSH(let index):
            let keys = servableSSHKeys(metadata)
            guard keys.indices.contains(index) else { return nil }
            return keys[index]

        case .tags:
            guard !servableTags(metadata.tags.values).isEmpty else { return nil }
            return "instance/"
        case .instanceTags:
            let tags = servableTags(metadata.tags.values)
            guard !tags.isEmpty else { return nil }
            return listing(tags.keys)
        case .instanceTag(let key):
            return servableTags(metadata.tags.values)[key]
        }
    }

    public static func render(
        _ path: EC2DynamicPath,
        for metadata: InstanceMetadata,
        options: EC2MetadataRenderOptions = .init()
    ) -> String? {
        switch path {
        case .index:
            return "instance-identity/"
        case .instanceIdentity:
            return "document"
        case .instanceIdentityDocument:
            let document = InstanceIdentityDocument(
                accountId: metadata.projectID,
                availabilityZone: options.disclosePlacement && metadata.hasAvailabilityZone
                    ? metadata.availabilityZone : nil,
                instanceId: metadata.instanceID,
                privateIp: metadata.nics.values.first.flatMap {
                    $0.hasIpAddress ? $0.ipAddress : $0.optionalIpv6Address
                },
                region: options.disclosePlacement && metadata.hasRegion ? metadata.region : nil,
                version: "2017-09-30")
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            guard let data = try? encoder.encode(document) else { return nil }
            return String(decoding: data, as: UTF8.self)
        }
    }

    /// The name of the VM's role on its S3 gateway.
    static func role(_ access: InstanceBucketAccess) -> String {
        String(access.roleArn.split(separator: "/").last ?? "")
    }

    /// What S3 clients expect of an instance's role.
    static func document(for credentials: TemporaryS3Credentials, at now: Date) -> String {
        let fields = [
            "Code": "Success", "Type": "AWS-HMAC", "LastUpdated": now.formatted(.iso8601),
            "AccessKeyId": credentials.accessKey, "SecretAccessKey": credentials.secretKey,
            "Token": credentials.sessionToken, "Expiration": credentials.expiresAt.formatted(.iso8601),
        ]
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return (try? encoder.encode(fields)).map { String(decoding: $0, as: UTF8.self) } ?? ""
    }

    private struct InstanceIdentityDocument: Encodable {
        let accountId: String
        let availabilityZone: String?
        let instanceId: String
        let privateIp: String?
        let region: String?
        let version: String
    }

    private static func interface(
        _ macAddress: String, in metadata: InstanceMetadata
    ) -> (index: Int, nic: MetadataNIC)? {
        metadata.nics.values.enumerated().first {
            $0.element.macAddress.caseInsensitiveCompare(macAddress) == .orderedSame
        }.map { (index: $0.offset, nic: $0.element) }
    }

    private static func interfaceKeys(for nic: MetadataNIC, metadata: InstanceMetadata) -> [String] {
        var keys = [
            EC2MetadataPath.NetworkInterfaceLeaf.deviceNumber.rawValue,
            EC2MetadataPath.NetworkInterfaceLeaf.mac.rawValue,
            EC2MetadataPath.NetworkInterfaceLeaf.ownerID.rawValue,
            EC2MetadataPath.NetworkInterfaceLeaf.subnetID.rawValue,
        ]
        if nic.hasIpAddress { keys.append(EC2MetadataPath.NetworkInterfaceLeaf.localIPv4s.rawValue) }
        if nic.hasIpv6Address { keys.append(EC2MetadataPath.NetworkInterfaceLeaf.ipv6s.rawValue) }
        if metadata.hasHostname, nic.hasIpAddress || nic.hasIpv6Address {
            keys.append(EC2MetadataPath.NetworkInterfaceLeaf.localHostname.rawValue)
        }
        if ipv4Subnet(of: nic) != nil {
            keys.append(EC2MetadataPath.NetworkInterfaceLeaf.subnetIPv4CIDRBlock.rawValue)
        }
        if ipv6Subnet(of: nic) != nil {
            keys.append(EC2MetadataPath.NetworkInterfaceLeaf.subnetIPv6CIDRBlocks.rawValue)
        }
        return keys
    }

    private static func render(
        _ leaf: EC2MetadataPath.NetworkInterfaceLeaf,
        nic: MetadataNIC,
        index: Int,
        metadata: InstanceMetadata
    ) -> String? {
        switch leaf {
        case .deviceNumber:
            let suffix = nic.deviceName.hasPrefix("net") ? String(nic.deviceName.dropFirst(3)) : ""
            guard let number = Int(suffix), suffix == String(number) else { return String(index) }
            return String(number)
        case .ipv6s: return nic.optionalIpv6Address
        case .localHostname:
            guard nic.hasIpAddress || nic.hasIpv6Address else { return nil }
            return metadata.optionalHostname
        case .localIPv4s: return nic.optionalIpAddress
        case .mac: return nic.macAddress.lowercased()
        case .ownerID: return metadata.projectID
        case .subnetID: return nic.networkID
        case .subnetIPv4CIDRBlock: return ipv4Subnet(of: nic)
        case .subnetIPv6CIDRBlocks: return ipv6Subnet(of: nic)
        }
    }

    private static func ipv4Subnet(of nic: MetadataNIC) -> String? {
        guard nic.hasIpAddress, let address = IPv4Address(nic.ipAddress), nic.hasPrefixLength,
            (0...32).contains(nic.prefixLength)
        else { return nil }
        let cidr = IPv4CIDR(base: address, prefix: Int(nic.prefixLength))
        return "\(cidr.networkAddress)/\(cidr.prefix)"
    }

    private static func ipv6Subnet(of nic: MetadataNIC) -> String? {
        guard nic.hasIpv6Address, let address = IPv6Address(nic.ipv6Address), nic.hasIpv6PrefixLength,
            (0...128).contains(nic.ipv6PrefixLength)
        else { return nil }
        return IPv6CIDR(base: address, prefix: Int(nic.ipv6PrefixLength)).description
    }

    /// EC2 restricts tag keys exposed through IMDS to a single safe path
    /// segment. Strato tags are freer-form, so incompatible keys stay in the
    /// shared value but are not advertised as paths that cannot be fetched.
    private static func servableTags(_ tags: [String: String]) -> [String: String] {
        tags.filter { isServableTagKey($0.key) }
    }

    private static func servableSSHKeys(_ metadata: InstanceMetadata) -> [String] {
        metadata.sshAuthorizedKeys.values
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }

    private static func isServableTagKey(_ key: String) -> Bool {
        guard !key.isEmpty, key.utf8.count <= 128, !key.contains(".."), key != "_index" else {
            return false
        }
        let punctuation = Set("+-=.,_:@".utf8)
        return key.utf8.allSatisfy { byte in
            switch byte {
            case 48...57, 65...90, 97...122: return true
            default: return punctuation.contains(byte)
            }
        }
    }

    private static func listing<S: Sequence>(_ values: S) -> String where S.Element == String {
        values.sorted().joined(separator: "\n")
    }

    private static func insert(
        _ path: EC2MetadataPath,
        as key: String,
        metadata: InstanceMetadata,
        options: EC2MetadataRenderOptions,
        into object: inout [String: JSONValue]
    ) {
        guard let value = render(path, for: metadata, options: options) else { return }
        object[key] = .string(value)
    }
}
