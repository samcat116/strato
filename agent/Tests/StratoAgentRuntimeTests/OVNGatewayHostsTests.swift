#if os(Linux)
import Foundation
import NIOPosix
import StratoAgentCore
import StratoShared
import SwiftOVN
import Synchronization
import Testing

@testable import StratoAgentRuntime

/// STR-438: what the agent asks for on the outside network before it takes a
/// gateway over.
@Suite("Gateway probes")
struct GatewayProbeTests {
    private func port(_ name: String, _ network: String, mac: String = "02:00:00:00:00:01") -> OVNLogicalRouterPort {
        OVNLogicalRouterPort(name: name, mac: mac, networks: [network])
    }

    @Test("An answer on a shared address stands for every router that uses it")
    func sharedAddress() {
        let probes = NetworkServiceLinux.gatewayProbes(
            for: [
                port("lrp-ext-a", "203.0.113.2/24"), port("lrp-ext-b", "203.0.113.2/24"),
                port("lrp-ext-c", "203.0.113.17/24", mac: "02:00:00:00:00:03"),
            ], among: [])
        #expect(
            probes == [
                nil: [
                    UplinkProbeTarget(address: "203.0.113.2", mac: "02:00:00:00:00:01", isRouterPort: true): [
                        "lrp-ext-a", "lrp-ext-b",
                    ],
                    UplinkProbeTarget(address: "203.0.113.17", mac: "02:00:00:00:00:03", isRouterPort: true): [
                        "lrp-ext-c"
                    ],
                ]
            ])
    }

    @Test("A router on its own untagged switch isn't asked for in the VLAN of the shared switch")
    func untaggedOwnSwitch() {
        let probes = NetworkServiceLinux.gatewayProbes(
            for: [
                port("lrp-ext-a", "203.0.113.2/24"), port("lrp-ext-b", "203.0.113.3/24"),
                port("lrp-ext-c", "203.0.113.4/24"),
            ],
            among: [
                OVNLogicalSwitchPort(name: "ln-uplink", tag: 40), OVNLogicalSwitchPort(name: "ln-ext-a"),
                OVNLogicalSwitchPort(name: "ln-ext-b", tag: 50),
            ])
        let ports = probes.mapValues { Set($0.values.joined()) }
        #expect(ports == [nil: ["lrp-ext-a"], 50: ["lrp-ext-b"], 40: ["lrp-ext-c"]])
    }
}

/// STR-446: what an upstream router says about the network controller's host.
private final class Upstream: Sendable {
    private let state = Mutex<Bool?>(true)
    var isUp: Bool? {
        get { state.withLock { $0 } }
        set { state.withLock { $0 = newValue } }
    }
}

/// Needs no database, so it isn't part of the suite that is skipped without one.
@Suite("Gateway readiness")
struct GatewayReadinessTests {
    @Test("A host of a BGP site without a session can't be a gateway")
    func hostWithoutSession() async {
        let upstream = Upstream()
        for (type, expected) in [(SiteUplinkType.bgp, false), (.lan, true), (.peered, true)] {
            let agent = NetworkServiceLinux(hasUpstreamSession: { upstream.isUp }, logger: .init(label: "test"))
            await agent.setSiteUplink(
                DesiredSiteUplink(
                    type: type, gatewayCIDR: "203.0.113.1/24", asNumber: 64512, addressPools: [], gatewayHosts: []))
            await agent.setHostUplinkStatus(.ready)
            upstream.isUp = true
            #expect(await agent.uplinkReady() == true)
            upstream.isUp = nil
            #expect(await agent.uplinkReady() == true)
            upstream.isUp = false
            #expect(await agent.uplinkReady() == expected)
        }
    }
}

/// STR-438: the rows that bind a project router to its gateway hosts, against a
/// real `ovsdb-server`. Skipped without the packages that
/// `OVNTopologyHandoverFenceTests` needs.
@Suite(
    "OVN gateway hosts", .serialized, .timeLimit(.minutes(2)),
    .enabled(if: RealNorthbound.isAvailable, "ovsdb-server and the OVN NB schema are not installed"))
final class OVNGatewayHostsTests {
    private let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
    private let router = DesiredRouter(
        name: "lr-a", routerKey: "a", ports: [], snatSubnets: ["10.1.0.0/24"], uplinkAddress: "203.0.113.17")

    deinit {
        // Never `syncShutdownGracefully()` from a test's deinit.
        group.shutdownGracefully { _ in }
    }

    private func withNorthbound(_ body: (RealNorthbound) async throws -> Void) async throws {
        try await RealNorthbound.withServer(on: group, body)
    }

    /// Settings under which the chassis `ovn-<name>` of each host can be a gateway.
    private func site(_ names: String..., type: SiteUplinkType = .lan) -> DesiredSiteUplink {
        let hosts = names.enumerated().map { index, name in
            SiteUplinkHost(
                agentId: UUID(), name: name, chassisName: "ovn-\(name)",
                address: type == .peered ? "192.0.2.\(10 + index)" : nil)
        }
        return DesiredSiteUplink(
            type: type, gatewayCIDR: "203.0.113.1/24", asNumber: type == .bgp ? 64512 : nil, addressPools: [],
            gatewayHosts: hosts.map { SiteUplinkGatewayHost(agentId: UUID(uuidString: $0.agentID)!, name: $0.name) },
            // A host that isn't a gateway, and one whose name in OVN isn't known.
            hosts: hosts + [
                SiteUplinkHost(agentId: UUID(), name: "other", chassisName: "ovn-other"),
                SiteUplinkHost(agentId: UUID(), name: "new", chassisName: nil),
            ], sharedAddress: type == .peered ? "192.0.2.254" : nil)
    }

    /// Chassis by falling priority, with the rows that belong to nothing.
    private func order(
        _ manager: OVNManager, of router: DesiredRouter? = nil
    ) async throws -> (chassis: [String], unreferenced: Int) {
        let name = (router ?? self.router).externalRouterPortName
        let port = try #require(await manager.getLogicalRouterPort(named: name))
        let rows = try await manager.getGatewayChassis()
        let bound = rows.filter { (port.gateway_chassis ?? []).contains($0.uuid ?? "") }
        return (
            bound.sorted { $0.priority > $1.priority }.map(\.chassis_name), rows.count - bound.count
        )
    }

    @Test("A router is bound to its gateway hosts, and the rows follow the site's hosts")
    func rowsFollowTheHosts() async throws {
        try await withNorthbound { northbound in
            let agent = try await northbound.agent()
            let manager = try await northbound.manager()
            try await agent.ensureRouter(router)
            try await agent.ensureExternalSwitch(for: router, physnet: "physnet-strato")
            try await agent.ensureGatewayPort(for: router, mac: "0a:00:00:00:00:01", cidrs: ["203.0.113.17/24"])
            func bind(_ settings: DesiredSiteUplink?) async throws {
                await agent.setSiteUplink(settings)
                try await agent.ensureGatewayChassis(for: router, networkController: "ovn-nc")
            }

            // Without settings, only this host.
            try await bind(nil)
            #expect(try await order(manager) == (["ovn-nc"], 0))

            try await bind(site("nc", "b", "c"))
            let three = try await order(manager)
            #expect(Set(three.chassis) == ["ovn-b", "ovn-c", "ovn-nc"] && three.chassis.last == "ovn-nc")
            #expect(three.unreferenced == 0)
            let rows = Set(try await manager.getGatewayChassis().compactMap(\.uuid))
            try await bind(site("nc", "b", "c"))
            #expect(Set(try await manager.getGatewayChassis().compactMap(\.uuid)) == rows)

            // The first choice is drained, and then the last usable host.
            try await bind(site("nc", String(three.chassis[1].dropFirst("ovn-".count))))
            #expect(try await order(manager) == ([three.chassis[1]], 0))
            try await bind(site())
            #expect(try await order(manager) == ([three.chassis[1]], 0))

            try await bind(nil)
            #expect(try await order(manager) == (["ovn-nc"], 0))
        }
    }

    // MARK: - Two hosts

    /// An agent on the host `ovn-nc`, at a site with two gateway hosts. It is one of
    /// them itself, unless `first` says otherwise, and `ovn-b` is the other one.
    private func withTwoHosts(
        first: String = "nc", type: SiteUplinkType = .lan, hostUplink: HostUplinkConfig? = nil,
        hasUpstreamSession: @escaping @Sendable () async -> Bool? = { nil },
        _ body: (NetworkServiceLinux, OVNManager) async throws -> Void
    ) async throws {
        try await withNorthbound { northbound in
            let agent = try await northbound.agent(hostUplink: hostUplink, hasUpstreamSession: hasUpstreamSession)
            try await agent.ensureRouter(router)
            try await agent.ensureExternalSwitch(for: router, physnet: "physnet-strato")
            try await agent.ensureGatewayPort(for: router, mac: "0a:00:00:00:00:01", cidrs: ["203.0.113.17/24"])
            await agent.setSiteUplink(site(first, "b", type: type))
            try await agent.ensureGatewayChassis(for: router, networkController: "ovn-nc")
            try await body(agent, try await northbound.manager())
        }
    }

    @Test("NAT64 mirrors all gateway priorities and keeps them when every translator is down")
    func nat64Priorities() async throws {
        try await withTwoHosts { agent, manager in
            for var settings in [site("nc", "b", "c"), site()] {
                settings.translation.managed = true
                await agent.setSiteUplink(settings)
                try await agent.ensureGatewayChassis(for: router, networkController: "ovn-nc")
                try await agent.reconcileTranslationPort(router)
                func targets(_ name: String) async throws -> [GatewayChassisTarget] {
                    let port = try #require(try await manager.getLogicalRouterPort(named: name))
                    return try await agent.gatewayChassisBindings(of: port).map(\.target)
                        .sorted { $0.priority > $1.priority }
                }
                let primary = try await targets(router.externalRouterPortName)
                #expect(primary.count == 3)
                #expect(try await targets(NAT64.Port(key: router.routerKey).name) == primary)
            }
        }
    }

    @Test("The next watch pass repairs a NAT64 move that stopped after the external port moved")
    func retryPartialNAT64Move() async throws {
        try await withTwoHosts { agent, manager in
            var settings = site("nc", "b")
            settings.translation.managed = true
            await agent.setSiteUplink(settings)
            try await agent.reconcileTranslationPort(router)
            let start = ContinuousClock.now
            try await agent.checkGateways(networkController: "ovn-nc", up: ["ovn-b"], at: start, inUse: { _ in [] })

            // Only the first OVN write took effect. The next pass has no external move left to make.
            let port = try #require(try await manager.getLogicalRouterPort(named: router.externalRouterPortName))
            let existing = try await agent.gatewayChassisBindings(of: port)
            let target = GatewayChassisTarget(chassisName: "ovn-nc", priority: 3, isFromSite: true)
            try await agent.apply(
                GatewayChassisPlan.steps(targets: [target], existing: existing), toPort: port.name)
            #expect(Set(try await manager.getGatewayChassis().map(\.chassis_name)) == ["ovn-nc", "ovn-b"])
            try await agent.checkGateways(
                networkController: "ovn-nc", up: [], at: start + .seconds(5), inUse: { _ in [] })
            #expect(try await manager.getGatewayChassis().map(\.chassis_name) == ["ovn-nc", "ovn-nc"])
        }
    }

    @Test("NAT64 and external gateway ports follow the same two-host failover")
    func nat64Failover() async throws {
        try await withTwoHosts { agent, manager in
            var settings = site("nc", "b")
            settings.translation.managed = true
            settings.optionalGatewayCidr6 = "2001:db8::1/64"
            var dual = router
            dual.uplinkAddress6 = "2001:db8::17"
            let floating = DesiredDNATRule(
                externalIP: "203.0.113.18", logicalIP: "10.1.0.10", logicalPort: nil, externalMAC: nil)
            await agent.setSiteUplink(settings)
            let port = NAT64.Port(key: router.routerKey)
            let subnet = "fd00::/64"
            for _ in 0..<2 {
                try await agent.reconcileTranslationPort(router)
                try await agent.ensureSNAT(router: dual, logicalIP: subnet)
                try await agent.ensureSNAT(router: dual, logicalIP: "10.1.0.0/24")
                try await agent.ensureDNAT(router: router.name, rule: floating)
            }
            let gateway = try #require(try await manager.getLogicalRouterPort(named: port.name))
            let rules = try await manager.getNATRules()
            let external = try #require(try await manager.getLogicalRouterPort(named: router.externalRouterPortName))
            #expect(rules.filter { $0.gateway_port == gateway.uuid }.map(\.external_ip) == [port.address])
            #expect(
                Set(rules.filter { $0.gateway_port == external.uuid }.map(\.external_ip)) == [
                    "203.0.113.17", "203.0.113.18", "2001:db8::17",
                ])
            #expect(try await agent.staticRoutes(onRouter: router.name).map(\.nexthop) == [NAT64.gateway])
            let start = ContinuousClock.now
            for (seconds, up) in [(0, Set(["ovn-b"])), (5, Set<String>())] {
                try await agent.checkGateways(
                    networkController: "ovn-nc", up: up, at: start + .seconds(seconds), inUse: { _ in [] })
                let hosts = try await manager.getGatewayChassis().map(\.chassis_name)
                #expect(hosts == Array(repeating: seconds == 0 ? "ovn-b" : "ovn-nc", count: 2))
            }
            await agent.setSiteUplink(site("nc", "b"))
            try await agent.ensureSNAT(router: router, logicalIP: subnet)
            try await agent.removeSwitchRouterPort(name: port.peer)
            try await agent.removeRouterPort(name: port.name)
            try await agent.removeExternalSwitch(name: NAT64.switchName)
            #expect(try await manager.getLogicalSwitch(named: NAT64.switchName) == nil)
            #expect(try await manager.getNATRules().count == 2)
            #expect(try await agent.staticRoutes(onRouter: router.name).isEmpty)
        }
    }

    @Test("With two hosts, the agent moves the gateway when its host stops answering, and later back")
    func twoHostFailover() async throws {
        try await withTwoHosts { agent, manager in
            let start = ContinuousClock.now
            func check(_ up: Set<String>, after seconds: Int) async throws -> [String] {
                try await agent.checkGateways(
                    networkController: "ovn-nc", up: up, at: start + .seconds(seconds), inUse: { _ in [] })
                return try await order(manager).chassis
            }
            #expect(try await check(["ovn-b"], after: 0) == ["ovn-b"])
            #expect(try await check([], after: 5) == ["ovn-nc"])
            let rows = try await manager.getGatewayChassis()
            #expect(rows.map(\.name) == ["lrp-ext-a-ovn-nc"])
            // The next sync doesn't undo it.
            try await agent.ensureGatewayChassis(for: router, networkController: "ovn-nc")
            #expect(try await order(manager).chassis == ["ovn-nc"])
            #expect(try await check(["ovn-b"], after: 10) == ["ovn-nc"])
            #expect(try await check(["ovn-b"], after: 69) == ["ovn-nc"])
            #expect(try await check(["ovn-b"], after: 70) == ["ovn-b"])
        }
    }

    @Test("A host that only lost its tunnels keeps the gateway for as long as it answers outside")
    func unreachableButInUse() async throws {
        try await withTwoHosts { agent, manager in
            let start = ContinuousClock.now
            func check(_ up: Set<String>, after seconds: Int, inUse: Set<String>) async throws -> [String] {
                try await agent.checkGateways(
                    networkController: "ovn-nc", up: up, at: start + .seconds(seconds),
                    inUse: { ports in inUse.intersection(ports.map(\.name)) })
                return try await order(manager).chassis
            }
            let before = try await check(["ovn-b"], after: 0, inUse: [])
            let cutOff = try await check([], after: 5, inUse: [router.externalRouterPortName])
            let gone = try await check([], after: 6, inUse: [])
            #expect([before, cutOff, gone] == [["ovn-b"], ["ovn-b"], ["ovn-nc"]])
        }
    }

    @Test(
        "Real peering-interface ARP gates an OVN gateway move after local link loss",
        .enabled(if: ProcessInfo.processInfo.environment["STRATO_TEST_PEERED_WITNESS_FIXTURE"] == "1"))
    func realPeeredWitnessGatesMove() async throws {
        let address = try #require(IPv4Address("192.0.2.1"))
        let hosts = [
            SiteUplinkHost(agentId: UUID(), name: "nc", chassisName: "ovn-nc", address: "192.0.2.10"),
            SiteUplinkHost(agentId: UUID(), name: "b", chassisName: "ovn-b", address: "192.0.2.11"),
        ]
        let site = DesiredSiteUplink(
            type: .peered, gatewayCIDR: "203.0.113.1/24", addressPools: [],
            gatewayHosts: hosts.map { SiteUplinkGatewayHost(agentId: UUID(uuidString: $0.agentID)!, name: $0.name) },
            hosts: hosts, sharedAddress: "192.0.2.254")
        try await withTwoHosts(type: .peered, hostUplink: HostUplinkConfig(peeredGatewayWitness: address)) {
            agent, manager in
            await agent.setSiteUplink(site)
            // The fixture controls only a dedicated ephemeral pair in a
            // non-host-network container. Never change a real host's links.
            try #require(FileManager.default.fileExists(atPath: "/.dockerenv"))
            try #require(await agent.peeredUpstreamAnswers(networkController: "ovn-nc"))
            let start = ContinuousClock.now
            try await agent.checkGateways(
                networkController: "ovn-nc", up: ["ovn-b"], at: start, inUse: { _ in [] })
            #expect(try await order(manager).chassis == ["ovn-b"])

            func setLink(_ state: String) async throws {
                _ = try await agent.run("ip", ["link", "set", "strato-wit-a", state])
            }
            do {
                try await setLink("down")
                #expect(await !agent.peeredUpstreamAnswers(networkController: "ovn-nc"))
                try await agent.checkGateways(
                    networkController: "ovn-nc", up: [], at: start + .seconds(5), inUse: { _ in [] })
                #expect(try await order(manager).chassis == ["ovn-b"])
                #expect(await agent.isPeeredGatewayTakeoverWithheld)
                try await setLink("up")
                #expect(await agent.peeredUpstreamAnswers(networkController: "ovn-nc"))
                // Simulate remote BFD still down after the local link returns:
                // the genuine packet reply, not a mocked bool, admits takeover.
                try await agent.checkGateways(
                    networkController: "ovn-nc", up: [], at: start + .seconds(6), inUse: { _ in [] })
                #expect(try await order(manager).chassis == ["ovn-nc"])
            } catch {
                try? await setLink("up")
                throw error
            }
        }
    }

    @Test("Unconfigured peered sites retain ordinary takeover without an implicit witness")
    func unconfiguredPeeredSiteStillFailsOver() async throws {
        try await withTwoHosts(type: .peered) { agent, manager in
            let start = ContinuousClock.now
            try await agent.checkGateways(
                networkController: "ovn-nc", up: ["ovn-b"], at: start, inUse: { _ in [] })
            #expect(try await order(manager).chassis == ["ovn-b"])
            try await agent.checkGateways(
                networkController: "ovn-nc", up: [], at: start + .seconds(5),
                peeredUpstream: {
                    Issue.record("No witness was configured; it must not be queried")
                    return false
                },
                inUse: { _ in [] })
            #expect(try await order(manager).chassis == ["ovn-nc"])
            #expect(await agent.didWarnPeeredWitnessDisabled)
        }
    }

    @Test("A network controller that BGP cuts off doesn't take the gateway over, and gives it back if it did")
    func cutOffNetworkController() async throws {
        let upstream = Upstream()
        try await withTwoHosts(type: .bgp, hasUpstreamSession: { upstream.isUp }) { agent, manager in
            let start = ContinuousClock.now
            func check(_ up: Set<String>, after seconds: Int, upstream isUp: Bool?) async throws -> [String] {
                upstream.isUp = isUp
                try await agent.checkGateways(
                    networkController: "ovn-nc", up: up, at: start + .seconds(seconds), inUse: { _ in [] })
                return try await order(manager).chassis
            }
            let before = try await check(["ovn-b"], after: 0, upstream: true)
            let cutOff = try await check([], after: 5, upstream: false)
            #expect([before, cutOff] == [["ovn-b"], ["ovn-b"]])
            // A missing FRR answer cannot start or complete recovery.
            #expect(try await check([], after: 6, upstream: nil) == ["ovn-b"])
            #expect(try await check([], after: 7, upstream: true) == ["ovn-b"])
            #expect(try await check([], after: 8, upstream: true) == ["ovn-b"])
            #expect(try await check([], after: 9, upstream: true) == ["ovn-nc"])
            // The session took longer to end than the tunnel.
            let late = try await check([], after: 10, upstream: false)
            #expect(late == ["ovn-b"])
        }
    }

    @Test("BGP returns 600 ms before BFD without moving the gateway")
    func simultaneousRecovery() async throws {
        let upstream = Upstream()
        try await withTwoHosts(type: .bgp, hasUpstreamSession: { upstream.isUp }) { agent, manager in
            let start = ContinuousClock.now
            func check(_ up: Set<String>, _ milliseconds: Int, _ session: Bool, _ expected: String) async throws {
                upstream.isUp = session
                try await agent.checkGateways(
                    networkController: "ovn-nc", up: up, at: start + .milliseconds(milliseconds), inUse: { _ in [] })
                #expect(try await order(manager).chassis == [expected])
            }
            try await check(["ovn-b"], 0, true, "ovn-b")
            try await check([], 1000, false, "ovn-b")
            try await check([], 2000, true, "ovn-b")
            try await check(["ovn-b"], 2600, true, "ovn-b")
            // Fresh BFD evidence clears the hold. A subsequent real loss is immediate.
            try await check([], 3600, true, "ovn-nc")
        }
    }

    @Test("A cut-off peered controller leaves the remote gateway and retries until its own router answers")
    func peeredGatewayNeedsWitness() async throws {
        let address = try #require(IPv4Address("192.0.2.1"))
        try await withTwoHosts(type: .peered, hostUplink: HostUplinkConfig(peeredGatewayWitness: address)) {
            agent, manager in
            let start = ContinuousClock.now
            func check(_ up: Set<String>, at seconds: Int, witness: Bool) async throws -> [String] {
                try await agent.checkGateways(
                    networkController: "ovn-nc", up: up, at: start + .seconds(seconds),
                    peeredUpstream: { witness }, inUse: { _ in [] })
                return try await order(manager).chassis
            }
            // Both hosts are up. The negative/absent router witness is not needed.
            #expect(try await check(["ovn-b"], at: 0, witness: false) == ["ovn-b"])
            // The controller itself is cut off: the peer's BFD disappeared but
            // the router does not answer from the controller's LAN.
            #expect(try await check([], at: 5, witness: false) == ["ovn-b"])
            #expect(try await check([], at: 6, witness: false) == ["ovn-b"])
            try await agent.ensureGatewayChassis(for: router, networkController: "ovn-nc")
            #expect(try await order(manager).chassis == ["ovn-b"])
            // The other host is really gone: a fresh affirmative witness
            // allows takeover without waiting for BFD reachability to change.
            #expect(try await check([], at: 7, witness: true) == ["ovn-nc"])
            #expect(try await check(["ovn-b"], at: 8, witness: false) == ["ovn-nc"])
            #expect(try await check(["ovn-b"], at: 68, witness: false) == ["ovn-b"])
            // A prior affirmative observation cannot authorize a later loss.
            #expect(try await check([], at: 69, witness: false) == ["ovn-b"])
        }
    }

    @Test("A network controller that BGP cuts off leaves a gateway where it is if that is another host")
    func cutOffNetworkControllerIsNoGatewayHost() async throws {
        let upstream = Upstream()
        try await withTwoHosts(first: "c", type: .bgp, hasUpstreamSession: { upstream.isUp }) { agent, manager in
            let start = ContinuousClock.now
            let first = try #require(try await order(manager).chassis.first)
            let second = first == "ovn-b" ? "ovn-c" : "ovn-b"
            func check(_ up: Set<String>, after seconds: Int) async throws -> [String] {
                try await agent.checkGateways(
                    networkController: "ovn-nc", up: up, at: start + .seconds(seconds), inUse: { _ in [] })
                return try await order(manager).chassis
            }
            let before = try await check([first, second], after: 0)
            let failedOver = try await check([second], after: 5)
            upstream.isUp = false
            let cutOff = try await check([], after: 10)
            #expect([before, failedOver, cutOff] == [[first], [second], [second]])
        }
    }

    @Test("A gateway that an operator binds to another host while the agent asks outside stays as it is")
    func operatorBindsMeanwhile() async throws {
        try await withTwoHosts { agent, manager in
            let start = ContinuousClock.now
            let port = router.externalRouterPortName
            try await agent.checkGateways(networkController: "ovn-nc", up: ["ovn-b"], at: start, inUse: { _ in [] })
            try await agent.checkGateways(networkController: "ovn-nc", up: [], at: start + .seconds(5)) { _ in
                _ = try await manager.createGatewayChassis(
                    OVNGatewayChassis(name: "operator", chassis_name: "ovn-other", priority: 1), onRouterPort: port)
                return []
            }
            #expect(try await order(manager).chassis == ["ovn-b", "ovn-other"])
        }
    }

    @Test("A replaced network controller can't move a gateway anymore")
    func replacedControllerMovesNothing() async throws {
        try await withTwoHosts { agent, manager in
            #expect(await agent.admitTopologyWriter(.init(epoch: 1)) == .fenced(epoch: 1))
            await agent.setTopologyEpoch(1)
            _ = try await manager.claimWriterEpoch(2, key: NetworkServiceLinux.topologyEpochKey)
            let start = ContinuousClock.now
            try await agent.checkGateways(
                networkController: "ovn-nc", up: ["ovn-b"], at: start, inUse: { _ in [] })
            await #expect(throws: (any Error).self) {
                try await agent.checkGateways(
                    networkController: "ovn-nc", up: [], at: start + .seconds(5), inUse: { _ in [] })
            }
            #expect(try await order(manager).chassis == ["ovn-b"])
        }
    }

    @Test("The router that keeps an eye on the tunnels follows the hosts, and the network plan leaves it alone")
    func gatewayProbe() async throws {
        try await withTwoHosts { agent, manager in
            func probed() async throws -> Set<String> {
                let port = try #require(await manager.getLogicalRouterPort(named: "lrp-gateway-probe"))
                let refs = try #require(port.gateway_chassis)
                return Set(
                    try await manager.getGatewayChassis().filter { refs.contains($0.uuid ?? "") }.map(\.chassis_name))
            }
            try await agent.ensureGatewayProbe(hosts: ["ovn-b", "ovn-nc"])
            #expect(try await probed() == ["ovn-b", "ovn-nc"])
            let uuid = try await manager.getLogicalRouter(named: "lr-gateway-probe")?.uuid
            try await agent.ensureGatewayProbe(hosts: ["ovn-c", "ovn-nc"])
            #expect(try await probed() == ["ovn-c", "ovn-nc"])
            #expect(try await manager.getLogicalRouter(named: "lr-gateway-probe")?.uuid == uuid)

            let observed = try await agent.observeTopology()
            #expect(observed.routerNames == ["lr-a"] && !observed.routerPortNames.contains("lrp-gateway-probe"))

            // One gateway host is left.
            await agent.setSiteUplink(site("nc"))
            try await agent.reconcileGatewayWatch()
            #expect(try await manager.getLogicalRouters().map(\.name) == ["lr-a"])
        }
    }

    /// They share the MAC address as well, and the outside network would see it
    /// on two hosts.
    @Test("Routers that share an uplink address stay together on one host")
    func sharedAddressStaysTogether() async throws {
        try await withNorthbound { northbound in
            let agent = try await northbound.agent()
            let manager = try await northbound.manager()
            await agent.setSiteUplink(site("b", "c", "d", "e", "f"))
            func orders(uplinkAddress: String?) async throws -> Set<[String]> {
                var orders: Set<[String]> = []
                for key in ["p", "q", "r", "s"] {
                    let router = DesiredRouter(
                        name: "lr-\(key)", routerKey: key, ports: [], snatSubnets: [], uplinkAddress: uplinkAddress)
                    try await agent.ensureRouter(router)
                    try await agent.ensureExternalSwitch(for: router, physnet: "physnet-strato")
                    try await agent.ensureGatewayPort(for: router, mac: "0a:00:00:00:00:01", cidrs: ["203.0.113.2/24"])
                    try await agent.ensureGatewayChassis(for: router, networkController: "ovn-nc")
                    orders.insert(try await order(manager, of: router).chassis)
                }
                return orders
            }
            #expect(try await orders(uplinkAddress: nil).count == 1)
            #expect(try await orders(uplinkAddress: "203.0.113.17").count > 1)
        }
    }

    /// The outside network still reaches the others there, or they were moved.
    @Test("A new router that shares an uplink address goes to the host that has the address now")
    func newRouterFollowsSharedAddress() async throws {
        try await withNorthbound { northbound in
            let agent = try await northbound.agent()
            let manager = try await northbound.manager()
            await agent.setSiteUplink(site("nc", "b"))
            func add(_ key: String) async throws -> [String] {
                let router = DesiredRouter(name: "lr-\(key)", routerKey: key, ports: [], snatSubnets: [])
                try await agent.ensureRouter(router)
                try await agent.ensureExternalSwitch(for: router, physnet: "physnet-strato")
                try await agent.ensureGatewayPort(for: router, mac: "0a:00:00:00:00:01", cidrs: ["203.0.113.2/24"])
                try await agent.ensureGatewayChassis(for: router, networkController: "ovn-nc")
                return try await order(manager, of: router).chassis
            }
            // Relative to the clock, which decides about new routers.
            let now = ContinuousClock.now
            func check(_ up: Set<String>, secondsAgo: Int, inUse: Set<String> = []) async throws {
                try await agent.checkGateways(
                    networkController: "ovn-nc", up: up, at: now - .seconds(secondsAgo),
                    inUse: { ports in inUse.intersection(ports.map(\.name)) })
            }
            #expect(try await add("p") == ["ovn-b"])
            try await check(["ovn-b"], secondsAgo: 40)
            try await check([], secondsAgo: 30, inUse: ["lrp-ext-p"])
            // Only the tunnels are gone.
            #expect(try await add("q") == ["ovn-b"])
            try await check([], secondsAgo: 20)
            // The host is back, but not for long.
            try await check(["ovn-b"], secondsAgo: 10)
            #expect(try await add("r") == ["ovn-nc"])
        }
    }

    @Test("The current gateway is what OVN reports, for the networks of that router")
    func currentGateway() async throws {
        try await withNorthbound { northbound in
            let agent = try await northbound.agent()
            try await agent.ensureRouter(router)
            try await agent.ensureExternalSwitch(for: router, physnet: "physnet-strato")
            try await agent.ensureGatewayPort(for: router, mac: "0a:00:00:00:00:01", cidrs: ["203.0.113.17/24"])
            let network = UUID()
            await agent.setUplinkPortNames([network: router.externalRouterPortName, UUID(): "lrp-ext-gone"])
            #expect(await agent.currentGateways().isEmpty)
            // `ovn-northd` writes this one.
            try await northbound.transact(
                #"{"op":"update","table":"Logical_Router_Port","where":[["name","==","\#(router.externalRouterPortName)"]],"#
                    + #""row":{"status":["map",[["hosting-chassis","ovn-b"]]]}}"#)
            #expect(await agent.currentGateways() == [network: "ovn-b"])
        }
    }
}

extension NetworkServiceLinux {
    fileprivate func setSiteUplink(_ settings: DesiredSiteUplink?) { siteUplink = settings }
    fileprivate func setHostUplinkStatus(_ status: HostUplinkStatus) { hostUplinkStatus = status }
    fileprivate func setTopologyEpoch(_ epoch: UInt64) { topologyEpoch = epoch }
    fileprivate func setUplinkPortNames(_ names: [UUID: String]) { uplinkPortNames = names }
}
#endif
