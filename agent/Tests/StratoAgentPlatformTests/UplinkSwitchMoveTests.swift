import Foundation
import Logging
import StratoShared
import Testing

@testable import StratoAgentCore

@Suite("Uplink switch move")
struct UplinkSwitchMoveTests {
    private func router(_ key: String, attempt: UInt32? = 1, address: String? = "203.0.113.17") -> DesiredRouter {
        DesiredRouter(
            name: "lr-\(key)", routerKey: key, ports: [], snatSubnets: ["10.0.0.0/24"], uplinkAddress: address,
            uplinkMoveAttempt: attempt)
    }

    @Test("A move survives being stored in external IDs")
    func recordCoding() {
        let records = [
            UplinkMoveRecord(state: .checking, attempt: 3, addresses: ["203.0.113.17", "203.0.113.101"]),
            UplinkMoveRecord(state: .movedBack, attempt: 1, error: "no answer"),
            UplinkMoveRecord(state: .refused, attempt: 1),
        ]
        for record in records {
            let externalIDs = record.externalIDs
            #expect(UplinkMoveRecord(externalIDs: externalIDs.merging(["strato-managed": "true"]) { $1 }) == record)
            #expect(Set(externalIDs.keys).isSubset(of: UplinkMoveRecord.externalIDKeys))
        }
        #expect(UplinkMoveRecord(externalIDs: ["strato-managed": "true"]) == nil)
    }

    @Test("Only routers with an address of their own move, and only when asked to")
    func whoMoves() {
        #expect(UplinkSwitchMove.next(among: [router("a", attempt: nil)], records: [:]) == nil)
        #expect(UplinkSwitchMove.next(among: [router("a", address: nil)], records: [:]) == nil)
        var moved = router("a")
        moved.usesUplinkSwitch = true
        #expect(UplinkSwitchMove.next(among: [moved, router("b")], records: [:])?.routerKey == "b")
    }

    @Test("A refused router waits for the next attempt, behind the ones not tried yet")
    func refusedRouters() {
        let refused = ["a": UplinkMoveRecord(state: .refused, attempt: 1)]
        #expect(UplinkSwitchMove.next(among: [router("a")], records: refused) == nil)
        #expect(UplinkSwitchMove.next(among: [router("a"), router("b")], records: refused)?.routerKey == "b")
        let again = [router("a", attempt: 2), router("b", attempt: 2)]
        #expect(UplinkSwitchMove.next(among: again, records: refused)?.routerKey == "b")
        #expect(UplinkSwitchMove.next(among: [again[0]], records: refused)?.routerKey == "a")
    }

    @Test("A router that had to move back stops the others until the next attempt")
    func movedBackRouters() {
        let movedBack = ["a": UplinkMoveRecord(state: .movedBack, attempt: 1)]
        #expect(UplinkSwitchMove.next(among: [router("a"), router("b")], records: movedBack) == nil)
        // Also when a can't move now, because its network failed for example.
        #expect(UplinkSwitchMove.next(among: [router("b")], records: movedBack) == nil)
        let again = [router("a", attempt: 2), router("b", attempt: 2)]
        #expect(UplinkSwitchMove.next(among: again, records: movedBack)?.routerKey == "b")
    }

    @Test("A distributed floating IP is asked at the VM's MAC, a centralized one at the router's")
    func probeTargets() {
        let router = DesiredRouter(
            name: "lr-a", routerKey: "a", ports: [], snatSubnets: [],
            dnatRules: [
                DesiredDNATRule(
                    externalIP: "203.0.113.101", logicalIP: "10.0.0.5", logicalPort: "vm-port",
                    externalMAC: "0a:00:00:00:00:05"),
                DesiredDNATRule(
                    externalIP: "203.0.113.102", logicalIP: "10.0.0.6", logicalPort: nil, externalMAC: nil),
            ], uplinkAddress: "203.0.113.17")
        let mac = OVNNaming.routerPortMAC(gateway: "203.0.113.17")!
        #expect(
            UplinkSwitchMove.probeTargets(for: router, uplinkAddress: "203.0.113.17") == [
                UplinkProbeTarget(address: "203.0.113.17", mac: mac, isRouterPort: true),
                UplinkProbeTarget(address: "203.0.113.101", mac: "0a:00:00:00:00:05", logicalPort: "vm-port"),
                UplinkProbeTarget(address: "203.0.113.102", mac: mac),
            ])
    }

    @Test("ARP probes carry no sender address, and only the owner's answer counts")
    func arpFrames() throws {
        let target = UplinkProbeTarget(address: "203.0.113.17", mac: "0a:00:00:00:00:01")
        let source = try #require(MACAddress("02:00:00:00:00:09"))
        let ours: [UInt8] = [0x02, 0, 0, 0, 0, 0x09]
        let theirs: [UInt8] = [0x0a, 0, 0, 0, 0, 0x01]
        let address: [UInt8] = [203, 0, 113, 17]
        let arp: [UInt8] = [0x08, 0x06, 0, 1, 0x08, 0, 6, 4]
        let request = try #require(ARPProbe.request(for: target, from: source))
        #expect(
            request == theirs + ours + arp + [0, 1] + ours + [0, 0, 0, 0] + [0, 0, 0, 0, 0, 0] + address)
        #expect(!ARPProbe.isReply(request, from: target))
        let tag: [UInt8] = [0x81, 0, 0x01, 0x2c]
        let tagged = Array(request.prefix(12)) + tag + Array(request.dropFirst(12))
        #expect(ARPProbe.request(for: target, from: source, vlan: 300) == tagged)

        let reply = ours + theirs + arp + [0, 2] + theirs + address + ours + [0, 0, 0, 0]
        #expect(ARPProbe.isReply(reply + [UInt8](repeating: 0, count: 18), from: target))
        #expect(!ARPProbe.isReply(reply.dropLast(), from: target))
        let other = UplinkProbeTarget(address: "203.0.113.17", mac: "0a:00:00:00:00:02")
        #expect(!ARPProbe.isReply(reply, from: other))
    }

    @Test("The old switch stays while a move is being checked, and goes afterwards")
    func protectsTheWayBack() async throws {
        let network = DesiredNetworkState(
            networkId: UUID(), name: "a", subnet: "10.0.0.0/24", gateway: "10.0.0.1", routerKey: "a",
            externalAccess: true, generation: 1, uplinkAddress: "203.0.113.17")
        for state in [UplinkMoveRecord.State.checking, nil] {
            var live = NetworkReconciler.plan(networks: [network]).expectedTopology
            live.externalSwitchNames.insert("ls-ext-a")
            live.uplinkMoves = state.map { ["a": UplinkMoveRecord(state: $0, attempt: 1)] } ?? [:]
            let actuator = RecordingNetworkActuator(observed: live)
            _ = try await NetworkReconciler.reconcile(
                networks: [network], actuator: actuator, logger: Logger(label: "test"))
            #expect(await actuator.calls.contains("removeExternalSwitch(ls-ext-a)") == (state == nil))
        }
    }
}
