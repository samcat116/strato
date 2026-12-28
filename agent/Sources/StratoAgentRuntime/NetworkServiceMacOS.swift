import Foundation
import Logging
import StratoAgentCore
import StratoShared

/// Describes NAT attachments for QEMU user-mode networking and Apple Virtualization.
/// The driver realizes them; this service configures no host topology.
actor NetworkServiceMacOS: NetworkServiceProtocol {
    private let logger: Logger

    private var lastObservedLoadBalancers: [ObservedLoadBalancerState]?

    init(logger: Logger) {
        self.logger = logger
        logger.info("Network service initialized for driver-provided NAT networking")
    }

    // MARK: - Connection Management

    func connect() async throws {
        logger.info("User-mode network service ready (no external service required)")
    }

    func disconnect() async {
        logger.info("User-mode network service disconnected")
    }

    // MARK: - VM Network Lifecycle

    /// `placement` is accepted for protocol conformance and ignored: user-mode
    /// SLIRP creates nothing on the host, so there is no device to put in a
    /// namespace.
    ///
    /// Despite the name this service is **not** macOS-only — `Agent.start()`
    /// builds it for `network_mode = "user"` on every platform. So a jailed
    /// Linux agent in user mode *can* reach here with a sandbox placement, and
    /// gets `.userMode` back. That attachment cannot be realized by a jailed
    /// Firecracker (its only backend is a TAP opened by name), which is why the
    /// sandbox runtime refuses a non-TAP attachment rather than dropping it.
    func createVMNetwork(
        vmId: String, nicIndex: Int, config: VMNetworkConfig, placement: NICPlacement
    ) async throws -> VMNetworkInfo {
        logger.info(
            "Creating VM network with user-mode networking",
            metadata: ["strato.vm.id": .string(vmId), "nicIndex": .stringConvertible(nicIndex)])

        let macAddress = config.macAddress.description

        // The driver supplies NAT and DHCP (QEMU SLIRP or Apple NAT). This
        // service allocates no IP; the logical network's address is not realized
        // by either NAT backend and must not be reported as assigned.
        let networkInfo = VMNetworkInfo(
            vmId: vmId,
            networkName: config.networkName,
            portName: "user-\(vmId)-\(nicIndex)",
            portUUID: nil,
            attachment: .userMode,
            macAddress: macAddress,
            ipAddress: nil
        )

        logger.info(
            "VM network created with user-mode networking",
            metadata: [
                "strato.vm.id": .string(vmId),
                "macAddress": .string(macAddress),
            ])

        return networkInfo
    }

    func detachVMFromNetwork(vmId: String, nicIndex: Int, placement: NICPlacement) async throws {
        logger.info(
            "Detaching VM from user-mode network",
            metadata: ["strato.vm.id": .string(vmId), "nicIndex": .stringConvertible(nicIndex)])
    }

    func reconcileNetworks(
        _ networks: [DesiredNetworkState], authoritative: Bool, networkController: NetworkControllerTenure?,
        securityGroups: [DesiredSecurityGroup]?, portMemberships: [DesiredPortMembership],
        metadataNetworks: [UUID]?, resolverNetworks: [ResolverNetworkConfig]?,
        dnsZones: [DesiredDNSZone]?, siteUplink: DesiredSiteUplink?
    ) async -> NetworkReconcileOutcome {
        guard authoritative else {
            lastObservedLoadBalancers = nil
            return .noOpinion
        }
        do {
            for network in networks { try network.validateProtocol() }
        } catch {
            logger.error("Invalid network desired state; skipping reconciliation")
            lastObservedLoadBalancers = nil
            return .noOpinion
        }
        let reason = "Native OVN load balancers are not supported with user-mode networking"
        let desired = networks.flatMap { $0.loadBalancers.values }
        if !desired.isEmpty {
            logger.error("\(reason)")
        }
        lastObservedLoadBalancers = desired.map {
            ObservedLoadBalancerState(
                id: validatedProtocolUUID($0.id),
                observedGeneration: $0.generation,
                status: .error,
                lastError: reason,
                backends: $0.backends.values.map {
                    ObservedLoadBalancerBackend(id: validatedProtocolUUID($0.id), healthStatus: .error)
                })
        }
        return .noOpinion
    }

    func observedLoadBalancers() async -> [ObservedLoadBalancerState]? {
        lastObservedLoadBalancers
    }

}
