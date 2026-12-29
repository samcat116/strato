import Foundation
import StratoShared

/// Pure, host-local network projections of one desired-state message.
public struct DesiredStateDerivations: Sendable {
    public let portMemberships: [DesiredPortMembership]
    public let metadataNetworkIDs: [UUID]
    public let resolverNetworks: [ResolverNetworkConfig]?

    public init(message: DesiredStateMessage, localSandboxes: [String: VMManifestEntry] = [:]) throws {
        // A VM about to arrive by live migration (STR-13) finds its networks'
        // metadata and resolver addresses answering here from its first packet.
        let listed = Set(message.vms.values.map(\.vmID))
        let vms =
            message.vms.values
            + message.migrations.values.compactMap { $0.hasVm && !listed.contains($0.vmID) ? $0.vm : nil }
        var memberships = try VMPortMembershipPlanner.memberships(for: vms)
        memberships += try message.sandboxes.values.compactMap { sandbox in
            guard sandbox.spec.hasNetwork else { return nil }
            let spec = sandbox.spec.network
            return DesiredPortMembership(
                interfaceId: spec.hasInterfaceID ? try UUID(protocolString: spec.interfaceID) : nil,
                portName: OVNNaming.sandboxPortName(sandboxId: sandbox.sandboxID, nicIndex: 0),
                securityGroupIds: spec.hasSecurityGroupIds
                    ? try spec.securityGroupIds.values.map { try UUID(protocolString: $0) } : nil)
        }
        portMemberships = memberships

        var specs =
            vms.flatMap { $0.spec.networks.values }
            + message.sandboxes.values.compactMap { $0.spec.optionalNetwork }
        // An omitted sandbox is held (STR-98), including while its suspension
        // fence is unreadable. Preserve local services without synthesizing
        // lifecycle intent or replaying old security-group membership.
        if !localSandboxes.isEmpty {
            let listedSandboxes = Set(message.sandboxes.values.map(\.sandboxID))
            let removed = Set(message.tombstones.values.filter { $0.kind == .sandbox }.map(\.workloadID))
            let held = Set(localSandboxes.keys).subtracting(listedSandboxes).subtracting(removed)
            if !held.isEmpty {
                var served = Set(specs.map(\.networkID))
                let topology = Dictionary(
                    message.networks.values.map { ($0.networkID, $0) }, uniquingKeysWith: { a, _ in a })
                for id in held.sorted() {
                    guard let spec = localSandboxes[id]?.sandboxSpec?.optionalNetwork,
                        let networkID = UUID(uuidString: spec.networkID), served.insert(spec.networkID).inserted
                    else { continue }
                    // Prefer current topology settings. Non-controller hosts
                    // only have the NIC saved with the held guest.
                    if let network = topology[spec.networkID] {
                        specs.append(
                            NetworkSpec(
                                network: network.name, networkId: networkID, dnsServers: network.dnsServers.values,
                                domainName: network.optionalDomainName, metadataEnabled: network.metadataEnabled,
                                resolverEnabled: network.optionalResolverEnabled,
                                resolverAddresses: network.resolverAddresses.values))
                    } else if !message.networksAuthoritative {
                        specs.append(spec)
                    }
                }
            }
        }
        metadataNetworkIDs = Set(try specs.filter(\.metadataEnabled).map { try UUID(protocolString: $0.networkID) })
            .sorted { $0.uuidString < $1.uuidString }

        if !specs.isEmpty, specs.allSatisfy({ !$0.hasResolverEnabled }) {
            resolverNetworks = nil
        } else {
            var byNetwork: [UUID: ResolverNetworkConfig] = [:]
            let storage = message.optionalPrivateObjectStorage
            let gateway = storage.flatMap { ObjectGatewayAddress($0.endpoint) }
            let storageNetworks = Set((storage?.networkIds.values ?? []).compactMap(UUID.init(uuidString:)))
            for spec in specs
            where spec.hasResolverEnabled && spec.resolverEnabled && !spec.resolverAddresses.values.isEmpty {
                let networkID = try UUID(protocolString: spec.networkID)
                guard byNetwork[networkID] == nil else { continue }
                byNetwork[networkID] = ResolverNetworkConfig(
                    networkId: networkID,
                    addresses: spec.resolverAddresses.values,
                    upstreams: spec.dnsServers.values,
                    searchDomain: spec.optionalDomainName,
                    objectGateway: storageNetworks.contains(networkID) ? gateway : nil)
            }
            resolverNetworks = byNetwork.values.sorted {
                $0.networkId.uuidString < $1.networkId.uuidString
            }
        }
    }
}
