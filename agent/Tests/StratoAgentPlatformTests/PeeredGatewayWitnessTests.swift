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

    @Test("Only an independent IPv4 default router on the peering LAN is a witness")
    func selectedRouter() throws {
        let host = HostRouting(
            addresses: [
                .init(device: "peer0", cidr: "192.0.2.10/24"),
                .init(device: "mgmt0", cidr: "198.51.100.10/24"),
                .init(device: "strato-vip4", cidr: "192.0.2.254/32"),
            ],
            routes: [
                .init(destination: "default", device: "peer0", gateway: "192.0.2.1"),
                .init(destination: "default", device: "mgmt0", gateway: "198.51.100.1"),
                .init(destination: "default", device: "peer0", gateway: "192.0.2.11"),
                .init(destination: "default", device: "peer0", gateway: "192.0.2.254"),
                .init(destination: "default", device: "peer0", gateway: "192.0.2.10"),
                .init(destination: "default", device: "peer0", gateway: "192.0.2.2", origin: "bgp"),
                .init(destination: "default", device: "peer0", gateway: "198.51.100.1"),
                .init(destination: "default", device: "peer0", gateway: "192.0.2.255"),
                .init(destination: "192.0.2.0/24", device: "peer0"),
            ])
        let witness = try #require(PeeredGatewayWitness(site: site, networkController: "ovn-nc", host: host))
        #expect(witness.interface == "peer0")
        #expect(witness.addresses == [try #require(IPv4Address("192.0.2.1"))])
    }

    @Test("No independent route or no matching controller address is not a witness")
    func noRouter() {
        let host = HostRouting(
            addresses: [.init(device: "peer0", cidr: "192.0.2.10/24")],
            routes: [
                .init(destination: "default", device: "mgmt0", gateway: "198.51.100.1"),
                .init(destination: "default", device: "peer0", gateway: "192.0.2.11"),
            ])
        #expect(PeeredGatewayWitness(site: site, networkController: "ovn-nc", host: host) == nil)
        #expect(PeeredGatewayWitness(site: site, networkController: "unknown", host: host) == nil)
        var ambiguous = host
        ambiguous.addresses.append(.init(device: "peer1", cidr: "192.0.2.10/24"))
        ambiguous.routes.append(.init(destination: "default", device: "peer0", gateway: "192.0.2.1"))
        #expect(PeeredGatewayWitness(site: site, networkController: "ovn-nc", host: ambiguous) == nil)
    }

    @Test("The upstream request is broadcast and only a matching reply to its sender counts")
    func frames() throws {
        let router = try #require(IPv4Address("192.0.2.1"))
        let source = try #require(MACAddress("02:00:00:00:00:09"))
        let ours: [UInt8] = [2, 0, 0, 0, 0, 9]
        let theirs: [UInt8] = [10, 0, 0, 0, 0, 1]
        let address: [UInt8] = [192, 0, 2, 1]
        let arp: [UInt8] = [8, 6, 0, 1, 8, 0, 6, 4]
        let request = ARPProbe.upstreamRequest(for: router, from: source)
        #expect(
            request == [UInt8](repeating: 255, count: 6) + ours + arp + [0, 1] + ours
                + [UInt8](repeating: 0, count: 10) + address)
        #expect(!ARPProbe.isUpstreamReply(request, from: router, to: source))
        let reply = ours + theirs + arp + [0, 2] + theirs + address + ours + [0, 0, 0, 0]
        #expect(ARPProbe.isUpstreamReply(reply, from: router, to: source))
        let wrong = try #require(IPv4Address("192.0.2.11"))
        #expect(!ARPProbe.isUpstreamReply(reply, from: wrong, to: source))
        let other = try #require(MACAddress("02:00:00:00:00:08"))
        #expect(!ARPProbe.isUpstreamReply(reply, from: router, to: other))
        #expect(!ARPProbe.isUpstreamReply(reply.dropLast(), from: router, to: source))
    }
}
