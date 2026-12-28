import Foundation
import Logging
import Testing
import StratoAgentCore
import StratoShared
@testable import StratoAgentRuntime

@Suite("Network identity")
struct NetworkIdentityTests {
    @Test(arguments: [nil, "garbage", "ff:ff:ff:ff:ff:ff"] as [String?])
    func refusesMissingOrInvalidIdentity(mac: String?) async {
        let orchestrator = NetworkOrchestrator(
            networkService: NetworkServiceMacOS(logger: Logger(label: "test")), logger: Logger(label: "test"))
        await #expect(throws: NetworkError.self) {
            try await orchestrator.prepareAttachment(
                vmId: "vm",
                spec: NetworkSpec(
                    network: "test", networkId: UUID(), macAddress: mac), fallbackIndex: 0)
        }
    }

    @Test func preservesControlPlaneIdentityAcrossRecreation() async throws {
        let spec = NetworkSpec(network: "test", networkId: UUID(), macAddress: "52:54:00:AB:CD:EF")
        for _ in 0..<2 {
            let service = NetworkServiceMacOS(logger: Logger(label: "test"))
            let orchestrator = NetworkOrchestrator(networkService: service, logger: Logger(label: "test"))
            let attachment = try await orchestrator.prepareAttachment(vmId: "vm", spec: spec, fallbackIndex: 0)
            #expect(attachment.macAddress == "52:54:00:ab:cd:ef")
        }
    }
}

@Suite("Failed network preparation")
struct NetworkPreparationRollbackTests {
    /// Restoring a sandbox prepares its network while the current guest may
    /// still be running on it.
    @Test("A failure removes the NIC only when it may not be in use", arguments: [true, false])
    func rollback(rollsBack: Bool) async throws {
        let service = FakeNetworkService(attachment: nil)
        let orchestrator = NetworkOrchestrator(networkService: service, logger: Logger(label: "test"))
        let spec = NetworkSpec(network: "test", networkId: UUID(), macAddress: "52:54:00:AB:CD:EF")
        await #expect(throws: NetworkError.self) {
            _ = try await orchestrator.prepareAttachments(
                vmId: "sandbox", networks: [spec], rollsBackOnFailure: rollsBack)
        }
        #expect(await service.detached == (rollsBack ? 1 : 0))
    }
}

@Suite("Network resolver addresses")
struct NetworkResolverAddressTests {
    @Test("A guest is told only the resolver addresses its host serves", arguments: [true, false])
    func onlyServedAddresses(ipv6: Bool) async throws {
        let orchestrator = NetworkOrchestrator(
            networkService: FakeNetworkService(attachment: .tap(interface: "tap0")), logger: Logger(label: "test"),
            hostSupportsIPv6: ipv6)
        let spec = NetworkSpec(
            network: "test", networkId: UUID(), macAddress: "52:54:00:AB:CD:EF", resolverEnabled: true,
            resolverAddresses: ["169.254.1.1", "fd00:ec2:1::1"])
        let attachment = try await orchestrator.prepareAttachment(vmId: "vm", spec: spec, fallbackIndex: 0)
        #expect(attachment.resolverAddresses == (ipv6 ? ["169.254.1.1", "fd00:ec2:1::1"] : ["169.254.1.1"]))
    }
}

/// Realizes every NIC as `attachment`, or fails without one.
private actor FakeNetworkService: NetworkServiceProtocol {
    let attachment: NetworkAttachment?
    private(set) var detached = 0

    init(attachment: NetworkAttachment?) {
        self.attachment = attachment
    }

    func connect() async throws {}
    func disconnect() async {}

    func createVMNetwork(
        vmId: String, nicIndex: Int, config: VMNetworkConfig, placement: NICPlacement
    ) async throws -> VMNetworkInfo {
        guard let attachment else { throw NetworkError.tapError("busy") }
        return VMNetworkInfo(
            vmId: vmId, networkName: config.networkName, portName: "port", portUUID: nil, attachment: attachment,
            macAddress: config.macAddress.description, ipAddress: nil)
    }

    func detachVMFromNetwork(vmId: String, nicIndex: Int, placement: NICPlacement) async throws {
        detached += 1
    }

    func reconcileNetworks(
        _ networks: [DesiredNetworkState], authoritative: Bool, networkController: NetworkControllerTenure?,
        securityGroups: [DesiredSecurityGroup]?, portMemberships: [DesiredPortMembership],
        metadataNetworks: [UUID]?, resolverNetworks: [ResolverNetworkConfig]?,
        dnsZones: [DesiredDNSZone]?, siteUplink: DesiredSiteUplink?
    ) async -> NetworkReconcileOutcome { .noOpinion }

    func observedLoadBalancers() async -> [ObservedLoadBalancerState]? { nil }
}
