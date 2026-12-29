import Foundation
import StratoShared
import Testing

@testable import StratoAgentCore

@Suite("Peered gateway witness")
struct PeeredGatewayWitnessTests {
    private let site = DesiredSiteUplink(
        type: .peered, gatewayCIDR: "203.0.113.1/24", addressPools: [], gatewayHosts: [],
        hosts: [
            .init(agentId: UUID(), name: "controller", chassisName: "ovn-nc", address: "192.0.2.10"),
            .init(agentId: UUID(), name: "peer", chassisName: "ovn-b", address: "192.0.2.11"),
        ], sharedAddress: "192.0.2.254")

    private let host = HostRouting(
        addresses: [
            .init(device: "peer0", cidr: "192.0.2.10/24"),
            .init(device: "mgmt0", cidr: "198.51.100.10/24"),
            .init(device: "strato-vip4", cidr: "192.0.2.254/32"),
        ],
        routes: [
            .init(destination: "default", device: "mgmt0", gateway: "198.51.100.1"),
            .init(destination: "198.18.0.0/15", device: "peer0", gateway: "192.0.2.1"),
            .init(destination: "192.0.2.0/24", device: "peer0"),
        ])

    @Test("An explicit independent router on the peering LAN works even without a default route there")
    func selectedRouter() throws {
        let router = try #require(IPv4Address("192.0.2.1"))
        let witness = try #require(
            PeeredGatewayWitness(site: site, networkController: "ovn-nc", host: host, configuredAddress: router))
        #expect(witness.interface == "peer0")
        #expect(witness.address == router)
        #expect(witness.sourceAddress == IPv4Address("192.0.2.10"))
        // A disappearing route must not enable an unguarded takeover.
        let noRoutes = HostRouting(addresses: host.addresses)
        #expect(
            PeeredGatewayWitness(site: site, networkController: "ovn-nc", host: noRoutes, configuredAddress: router)
                == witness)
    }

    @Test(
        "Peer, shared VIP, local, off-link, network, broadcast, and non-unicast addresses cannot witness",
        arguments: [
            "192.0.2.11", "192.0.2.254", "192.0.2.10", "198.51.100.1", "192.0.2.0",
            "192.0.2.255", "0.0.0.0", "224.0.0.1", "127.0.0.1",
        ])
    func invalidRouter(address: String) throws {
        let router = try #require(IPv4Address(address))
        #expect(
            PeeredGatewayWitness(site: site, networkController: "ovn-nc", host: host, configuredAddress: router) == nil)
    }

    @Test("Missing controller address or ambiguous LAN interface fails closed")
    func missingOrAmbiguousCard() throws {
        let router = try #require(IPv4Address("192.0.2.1"))
        #expect(
            PeeredGatewayWitness(site: site, networkController: "unknown", host: host, configuredAddress: router) == nil
        )
        let missing = HostRouting(addresses: [.init(device: "mgmt0", cidr: "198.51.100.10/24")])
        #expect(
            PeeredGatewayWitness(site: site, networkController: "ovn-nc", host: missing, configuredAddress: router)
                == nil)
        var ambiguous = host
        ambiguous.addresses.append(.init(device: "peer1", cidr: "192.0.2.20/24"))
        #expect(
            PeeredGatewayWitness(site: site, networkController: "ovn-nc", host: ambiguous, configuredAddress: router)
                == nil)
    }

    @Test("The request uses the controller's peering IP and MAC, and only a matching reply counts")
    func frames() throws {
        let router = try #require(IPv4Address("192.0.2.1"))
        let ownAddress = try #require(IPv4Address("192.0.2.10"))
        let source = try #require(MACAddress("02:00:00:00:00:09"))
        let ours: [UInt8] = [2, 0, 0, 0, 0, 9]
        let theirs: [UInt8] = [10, 0, 0, 0, 0, 1]
        let address: [UInt8] = [192, 0, 2, 1]
        let ourAddress: [UInt8] = [192, 0, 2, 10]
        let arp: [UInt8] = [8, 6, 0, 1, 8, 0, 6, 4]
        let request = ARPProbe.upstreamRequest(for: router, from: source, sourceAddress: ownAddress)
        #expect(
            request == [UInt8](repeating: 255, count: 6) + ours + arp + [0, 1] + ours + ourAddress
                + [UInt8](repeating: 0, count: 6) + address)
        #expect(!ARPProbe.isUpstreamReply(request, from: router, to: source, sourceAddress: ownAddress))
        let reply = ours + theirs + arp + [0, 2] + theirs + address + ours + ourAddress
        #expect(ARPProbe.isUpstreamReply(reply, from: router, to: source, sourceAddress: ownAddress))
        let wrong = try #require(IPv4Address("192.0.2.11"))
        #expect(!ARPProbe.isUpstreamReply(reply, from: wrong, to: source, sourceAddress: ownAddress))
        #expect(!ARPProbe.isUpstreamReply(reply, from: router, to: source, sourceAddress: wrong))
        let other = try #require(MACAddress("02:00:00:00:00:08"))
        #expect(!ARPProbe.isUpstreamReply(reply, from: router, to: other, sourceAddress: ownAddress))
        #expect(!ARPProbe.isUpstreamReply(reply.dropLast(), from: router, to: source, sourceAddress: ownAddress))
    }
}
