import Foundation
import Logging
import StratoAgentCore
import StratoShared

/// Resolves a VM's `NetworkSpec` list into host-side attachments before the
/// hypervisor driver runs, and tears them down after the VM is gone.
///
/// This used to live copy-pasted inside each hypervisor driver (QEMU,
/// Firecracker), each with its own hardcoded subnet and first-NIC-only
/// limitation. Centralizing it means drivers only translate typed
/// `NetworkAttachment`s into their native config, and a new backend gets
/// networking for free.
struct NetworkOrchestrator: Sendable {
    let networkService: (any NetworkServiceProtocol)?
    let logger: Logger
    var hostSupportsIPv6 = ResolverSupervisionPolicy.supportsIPv6()

    /// Realizes every NIC in `networks` (in spec order). On failure, host-side
    /// resources of already-realized NICs are rolled back before rethrowing.
    ///
    /// `placement` says where the NICs are realized: VMs run in the host network
    /// namespace, a jailed sandbox's VMM does not (issue STR-100). The same
    /// funnel serves both so a new workload kind never grows its own copy of
    /// this rollback logic.
    ///
    /// Without a network service, every NIC degrades to `.userMode` with the
    /// spec's addressing passed through — matching the drivers' historical
    /// "no network service → user-mode fallback" behavior.
    ///
    /// `metadataDenied` is the workload's per-instance metadata kill switch
    /// (STR-185), a property of the VM rather than of any one NIC, so it is
    /// passed alongside the spec list rather than read out of it. Sandboxes pass
    /// false: they have no metadata document, so there is nothing to switch off.
    ///
    /// Pass `rollsBackOnFailure: false` for a workload that may already be
    /// running on these NICs: the rollback deletes its logical port, veth and
    /// namespace, which would cut off a guest that a failed call must not touch.
    func prepareAttachments(
        vmId: String, networks: [NetworkSpec], metadataDenied: Bool = false,
        placement: NICPlacement = .hostNamespace, rollsBackOnFailure: Bool = true
    ) async throws -> [ResolvedNetworkAttachment] {
        var resolved: [ResolvedNetworkAttachment] = []
        for (index, spec) in networks.enumerated() {
            do {
                resolved.append(
                    try await prepareAttachment(
                        vmId: vmId,
                        spec: spec,
                        fallbackIndex: index,
                        metadataDenied: metadataDenied,
                        placement: placement))
            } catch {
                let slot = nicSlot(for: spec, fallbackIndex: index)
                logger.error(
                    rollsBackOnFailure
                        ? "Failed to realize NIC; rolling back already-realized NICs"
                        : "Failed to realize NIC; leaving the workload's existing NICs in place",
                    metadata: [
                        "strato.vm.id": .string(vmId),
                        "nicIndex": .stringConvertible(slot),
                        "network": .string(spec.network),
                        "error": .string(error.localizedDescription),
                    ])
                guard rollsBackOnFailure else { throw error }
                // Include the NIC that just failed: createVMNetwork may have
                // created some of its resources (e.g. the OVN port exists but
                // the TAP/OVS step threw). Teardown is idempotent, so covering
                // a NIC that never got started is harmless.
                await teardownAttachments(
                    vmId: vmId,
                    networks: Array(networks.prefix(index + 1)),
                    placement: placement)
                throw error
            }
        }

        logger.info(
            "VM networking prepared",
            metadata: [
                "strato.vm.id": .string(vmId),
                "nics": .stringConvertible(resolved.count),
            ])
        return resolved
    }

    /// Realize a single interface at its durable slot. `fallbackIndex` exists
    /// only for pre-v40 manifests that do not yet carry `orderIndex`.
    func prepareAttachment(
        vmId: String,
        spec: NetworkSpec,
        fallbackIndex: Int,
        metadataDenied: Bool = false,
        placement: NICPlacement = .hostNamespace
    ) async throws -> ResolvedNetworkAttachment {
        try spec.validateProtocol()
        guard spec.hasMacAddress, let macAddress = MACAddress(spec.macAddress) else {
            throw NetworkError.invalidConfiguration(
                "Network realization requires a control-plane-assigned six-octet unicast MAC address")
        }
        guard let networkService else {
            logger.warning(
                "Network service not available; falling back to user-mode networking",
                metadata: ["strato.vm.id": .string(vmId)])
            return userModeAttachment(for: spec)
        }

        let slot = nicSlot(for: spec, fallbackIndex: fallbackIndex)
        let config = VMNetworkConfig(
            networkName: spec.network,
            networkId: try UUID(protocolString: spec.networkID),
            macAddress: macAddress,
            ipAddress: spec.optionalIpAddress,
            subnet: subnetCIDR(
                ipAddress: spec.optionalIpAddress, netmask: spec.optionalNetmask),
            gateway: spec.optionalGateway,
            ip6Address: spec.optionalIpv6Address,
            prefixLength6: (spec.optionalIpv6PrefixLength.map(Int.init)),
            gateway6: spec.optionalGateway6,
            subnet6: subnet6CIDR(
                ip6Address: spec.optionalIpv6Address,
                prefixLength: (spec.optionalIpv6PrefixLength.map(Int.init))),
            dhcpEnabled: spec.dhcpEnabled,
            dnsServers: spec.dnsServers.values,
            domainName: spec.optionalDomainName,
            leaseTime: (spec.optionalLeaseTime.map(Int.init)),
            securityGroupIds: spec.hasSecurityGroupIds
                ? try spec.securityGroupIds.values.map { try UUID(protocolString: $0) } : nil,
            metadataDenied: metadataDenied,
            mtu: (spec.optionalMtu.map(Int.init)),
            metadataEnabled: spec.metadataEnabled,
            resolverAddresses: spec.resolverEnabled == true ? spec.resolverAddresses.values : []
        )
        let info = try await AgentTelemetry.timed(.network, operation: "attach") {
            try await networkService.createVMNetwork(
                vmId: vmId, nicIndex: slot, config: config, placement: placement)
        }
        let dhcpRealized = spec.dhcpEnabled && info.attachment.isTap
        let metadataRealized = spec.metadataEnabled && info.attachment.isTap
        if spec.metadataEnabled && !metadataRealized {
            logger.debug(
                "NIC degraded to user-mode; withholding the guest's route to the metadata service",
                metadata: [
                    "strato.vm.id": .string(vmId),
                    "nicIndex": .stringConvertible(slot),
                    "network": .string(spec.network),
                ])
        }
        let wantsResolver = spec.resolverEnabled == true && !spec.resolverAddresses.values.isEmpty
        let resolverRealized = wantsResolver && info.attachment.isTap
        if wantsResolver && !resolverRealized {
            logger.debug(
                "NIC degraded to user-mode; the guest resolves through the network's upstream servers",
                metadata: [
                    "strato.vm.id": .string(vmId),
                    "nicIndex": .stringConvertible(slot),
                    "network": .string(spec.network),
                ])
        }
        return ResolvedNetworkAttachment(
            network: info.networkName,
            attachment: info.attachment,
            macAddress: info.macAddress,
            ipAddress: info.ipAddress ?? spec.optionalIpAddress,
            netmask: spec.optionalNetmask,
            gateway: spec.optionalGateway,
            ip6Address: info.ip6Address ?? spec.optionalIpv6Address,
            prefixLength6: (spec.optionalIpv6PrefixLength.map(Int.init)),
            gateway6: spec.optionalGateway6,
            mtu: (spec.optionalMtu.map(Int.init)),
            dhcpEnabled: dhcpRealized,
            dnsServers: spec.dnsServers.values,
            domainName: spec.optionalDomainName,
            metadataEnabled: metadataRealized,
            // Only what CoreDNS binds here, so the guest isn't told to ask an
            // IPv6 address that nothing on this host answers on.
            resolverAddresses: resolverRealized
                ? ResolverSupervisionPolicy.bindable(
                    spec.resolverAddresses.values, ipv6Available: hostSupportsIPv6)
                : [],
            externalAccess: spec.optionalExternalAccess,
            routedSubnets: spec.routedSubnets.values
        )
    }

    /// Best-effort teardown of the requested NICs of a workload. Failures are
    /// logged, never thrown — network cleanup must not block VM deletion.
    /// `placement` must match what the NICs were created with.
    func teardownAttachments(
        vmId: String,
        networks: [NetworkSpec],
        placement: NICPlacement = .hostNamespace
    ) async {
        guard networkService != nil else { return }

        for (index, spec) in networks.enumerated() {
            do {
                try await removeAttachment(
                    vmId: vmId, spec: spec, fallbackIndex: index, placement: placement)
            } catch {
                let slot = nicSlot(for: spec, fallbackIndex: index)
                logger.error(
                    "Failed to tear down VM NIC",
                    metadata: [
                        "strato.vm.id": .string(vmId),
                        "nicIndex": .stringConvertible(slot),
                        "error": .string(error.localizedDescription),
                    ])
            }
        }
    }

    /// Remove one prepared TAP/OVN attachment. Unlike bulk teardown this
    /// throws, because hot-unplug may only be committed to the manifest after
    /// both libvirt and the host network have converged.
    func removeAttachment(
        vmId: String,
        spec: NetworkSpec,
        fallbackIndex: Int,
        placement: NICPlacement = .hostNamespace
    ) async throws {
        guard let networkService else { return }
        try await AgentTelemetry.timed(.network, operation: "detach") {
            try await networkService.detachVMFromNetwork(
                vmId: vmId,
                nicIndex: nicSlot(for: spec, fallbackIndex: fallbackIndex),
                placement: placement)
        }
    }

    // MARK: - Live migration (STR-13)

    /// Realizes the NICs of a VM that is still running on `sourceChassis`.
    ///
    /// There is no rollback here, unlike `prepareAttachments`: that one deletes
    /// logical ports, and these are carrying the guest's traffic on the other
    /// host. `releaseLocalPorts` is the undo.
    func prepareIncomingAttachments(
        vmId: String, networks: [NetworkSpec], metadataDenied: Bool, from sourceChassis: String?
    ) async throws -> [ResolvedNetworkAttachment] {
        guard !networks.isEmpty else { return [] }
        guard let networkService, let sourceChassis else {
            throw LiveMigrationError.notEligible("both hosts need OVN networking to move a VM with network interfaces")
        }
        var resolved: [ResolvedNetworkAttachment] = []
        for (index, spec) in networks.enumerated() {
            try await networkService.beginPortHandoff(
                vmId: vmId, nicIndex: nicSlot(for: spec, fallbackIndex: index), from: sourceChassis)
            resolved.append(
                try await prepareAttachment(
                    vmId: vmId, spec: spec, fallbackIndex: index, metadataDenied: metadataDenied))
        }
        return resolved
    }

    func completePortHandoff(vmId: String, networks: [NetworkSpec]) async throws {
        try await forEachPort(networks) { try await $0.completePortHandoff(vmId: vmId, nicIndex: $1) }
    }

    func clearPortHandoff(vmId: String, networks: [NetworkSpec], as role: LiveMigrationRecord.Role) async throws {
        try await forEachPort(networks) { try await $0.clearPortHandoff(vmId: vmId, nicIndex: $1, as: role) }
    }

    func releaseLocalPorts(vmId: String, networks: [NetworkSpec]) async throws {
        try await forEachPort(networks) { try await $0.releaseLocalPort(vmId: vmId, nicIndex: $1) }
    }

    private func forEachPort(
        _ networks: [NetworkSpec], _ body: (any NetworkServiceProtocol, Int) async throws -> Void
    ) async throws {
        guard let networkService else { return }
        for (index, spec) in networks.enumerated() {
            try await body(networkService, nicSlot(for: spec, fallbackIndex: index))
        }
    }

    private func nicSlot(for spec: NetworkSpec, fallbackIndex: Int) -> Int {
        spec.hasOrderIndex ? Int(spec.orderIndex) : fallbackIndex
    }

    private func userModeAttachment(for spec: NetworkSpec) -> ResolvedNetworkAttachment {
        ResolvedNetworkAttachment(
            network: spec.network,
            attachment: .userMode,
            macAddress: spec.optionalMacAddress,
            ipAddress: spec.optionalIpAddress,
            netmask: spec.optionalNetmask,
            gateway: spec.optionalGateway,
            ip6Address: spec.optionalIpv6Address,
            prefixLength6: (spec.optionalIpv6PrefixLength.map(Int.init)),
            gateway6: spec.optionalGateway6,
            mtu: (spec.optionalMtu.map(Int.init)),
            dhcpEnabled: false,
            dnsServers: spec.dnsServers.values,
            domainName: spec.optionalDomainName,
            metadataEnabled: false,
            resolverAddresses: [],
            externalAccess: spec.optionalExternalAccess,
            routedSubnets: spec.routedSubnets.values
        )
    }

}
