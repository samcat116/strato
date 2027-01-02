#if os(Linux)
import Foundation
import NIOPosix
import StratoAgentCore
import StratoShared
import SwiftOVN
import Testing

@testable import StratoAgentRuntime

/// A network pass reads each northbound table once, however many networks the
/// site has, and still notices what changes while it runs. Against a real
/// `ovsdb-server`; skipped without the packages of `OVNTopologyHandoverFenceTests`.
@Suite(
    "OVN network pass reads", .serialized, .timeLimit(.minutes(2)),
    .enabled(if: RealNorthbound.isAvailable, "ovsdb-server and the OVN NB schema are not installed"))
final class OVNPassReadsTests {
    private let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)

    deinit {
        // Never `syncShutdownGracefully()` from a test's deinit.
        group.shutdownGracefully { _ in }
    }

    private func projects(_ count: Int) -> [DesiredNetworkState] {
        (1...count).map { OVNUplinkSwitchTests.Project(key: "p\($0)", octet: $0).network($0 + 20) }
    }

    @Test("A pass without changes reads as many whole tables for eight projects as for two")
    func unchangedPass() async throws {
        var reads: [[String: Int]] = []
        for count in [2, 8] {
            try await RealNorthbound.withServer(on: group) { northbound in
                let agent = try await northbound.agent(uplink: OVNUplinkConfig(externalCIDR: "203.0.113.2/24"))
                let networks = projects(count)
                func pass() async throws {
                    let failures = await agent.withSharedPassReads {
                        var failures = try? await NetworkReconciler.reconcile(
                            networks: networks,
                            actuator: OVNUplinkSwitchTests.Uplink(agent: agent, gatewayHost: "host-a"),
                            logger: .init(label: "test"))
                        failures?.append(contentsOf: await agent.convergeDHCP(for: networks))
                        return failures
                    }
                    #expect(failures?.map(\.message) == [])
                }
                try await pass()
                try await northbound.logRequests()
                try await pass()
                reads.append(try northbound.wholeTableReads())
            }
        }
        #expect(reads[0] == reads[1])
        #expect(reads[1].keys.contains("Logical_Router_Static_Route"))
        #expect(reads[1].values.allSatisfy { $0 <= 3 }, "\(reads[1])")
    }

    @Test("A whole desired state without changes reads as many tables for eight networks as for two")
    func reconcileNetworks() async throws {
        var reads: [[String: Int]] = []
        for count in [2, 8] {
            try await RealNorthbound.withServer(on: group) { northbound in
                let agent = try await northbound.agent()
                let networks = (1...count).map { octet in
                    DesiredNetworkState(
                        networkId: UUID(), name: "n\(octet)", subnet: "10.\(octet).0.0/24",
                        gateway: "10.\(octet).0.1", subnet6: "fd00:\(octet)::/64", gateway6: "fd00:\(octet)::1",
                        routerKey: "n\(octet)", externalAccess: false, dhcpEnabled: octet % 2 == 0, generation: 1)
                }
                func pass() async {
                    let outcome = await agent.reconcileNetworks(
                        networks, authoritative: true, networkController: .init(epoch: 1), securityGroups: nil,
                        portMemberships: [], metadataNetworks: nil, resolverNetworks: nil, dnsZones: nil,
                        siteUplink: nil)
                    #expect(outcome.networks?.map(\.status) == networks.map { _ in .active })
                }
                await pass()
                try await northbound.logRequests()
                await pass()
                reads.append(try northbound.wholeTableReads())
                #expect(await agent.passReads == nil)
            }
        }
        #expect(reads[0] == reads[1])
        #expect(reads[1].keys.contains("DHCP_Options"))
    }

    @Test("Rows that appear during a pass are found instead of created twice")
    func rowsAddedDuringPass() async throws {
        try await RealNorthbound.withServer(on: group) { northbound in
            let agent = try await northbound.agent()
            let other = try await northbound.agent()
            let manager = try await northbound.manager()
            let networks = projects(2)
            await agent.withSharedPassReads {
                #expect(await agent.convergeDHCP(for: [networks[0]]).isEmpty)
                #expect(await other.convergeDHCP(for: [networks[1]]).isEmpty)
                #expect(await agent.convergeDHCP(for: [networks[1]]).isEmpty)
            }
            #expect(try await manager.getDHCPOptions().count == 2)
        }
    }

    @Test("DHCP options that another host changed during the pass are repaired")
    func rowChangedDuringPass() async throws {
        try await RealNorthbound.withServer(on: group) { northbound in
            let agent = try await northbound.agent()
            let manager = try await northbound.manager()
            let networks = projects(1)
            #expect(await agent.convergeDHCP(for: networks).isEmpty)
            let row = try #require(try await manager.getDHCPOptions().first)
            await agent.withSharedPassReads {
                #expect(await agent.convergeDHCP(for: networks).isEmpty)
                do {
                    let older = row.options.merging(["lease_time": "1"]) { _, new in new }
                    try await manager.updateDHCPOptions(
                        uuid: try #require(row.uuid),
                        OVNDHCPOptions(cidr: row.cidr, options: older, external_ids: row.external_ids))
                } catch { Issue.record(error) }
                #expect(await agent.convergeDHCP(for: networks).isEmpty)
            }
            #expect(try await manager.getDHCPOptions().map(\.options) == [row.options])
        }
    }

    @Test("A network with DHCP off loses a row that appeared during the pass")
    func rowOfDisabledNetworkAddedDuringPass() async throws {
        try await RealNorthbound.withServer(on: group) { northbound in
            let agent = try await northbound.agent()
            let other = try await northbound.agent()
            let manager = try await northbound.manager()
            let on = projects(2)
            let off = DesiredNetworkState(
                networkId: validatedProtocolUUID(on[1].networkID), name: on[1].name, subnet: on[1].subnet,
                gateway: on[1].gateway, routerKey: on[1].routerKey, externalAccess: true, dhcpEnabled: false,
                generation: 2)
            await agent.withSharedPassReads {
                #expect(await agent.convergeDHCP(for: [on[0], off]).isEmpty)
                #expect(await other.convergeDHCP(for: [on[1]]).isEmpty)
                #expect(await agent.convergeDHCP(for: [on[0], off]).isEmpty)
            }
            let owners = try await manager.getDHCPOptions().map { DHCPRowIdentity.ownerNetworkID($0.external_ids) }
            #expect(owners == [validatedProtocolUUID(on[0].networkID)])
        }
    }

    @Test("A router port on the wrong router is moved, whatever the pass read before")
    func routerPortMovedDuringPass() async throws {
        try await RealNorthbound.withServer(on: group) { northbound in
            let agent = try await northbound.agent()
            let manager = try await northbound.manager()
            for name in ["lr-a", "lr-b"] { _ = try await manager.createLogicalRouter(OVNLogicalRouter(name: name)) }
            _ = try await manager.createLogicalSwitch(OVNLogicalSwitch(name: "ls"))
            func ensure(on router: String) async throws {
                try await agent.ensureRouterPort(
                    name: "lrp", mac: "0a:00:00:00:00:01", cidrs: ["10.0.0.1/24"], switchName: "ls",
                    switchPortName: "peer", router: router)
            }
            let failure: String? = await agent.withSharedPassReads {
                do {
                    try await ensure(on: "lr-a")
                    try await ensure(on: "lr-a")
                    try await ensure(on: "lr-b")
                    return nil
                } catch { return "\(error)" }
            }
            #expect(failure == nil)
            #expect(try await manager.getLogicalRouterPorts().count == 1)
            #expect(try await manager.getLogicalRouter(named: "lr-a")?.ports ?? [] == [])
            #expect(try await manager.getLogicalRouter(named: "lr-b")?.ports?.count == 1)
        }
    }

    @Test("A gateway that moves during a pass is seen where it is now")
    func gatewayMovedDuringPass() async throws {
        try await RealNorthbound.withServer(on: group) { northbound in
            let agent = try await northbound.agent()
            let manager = try await northbound.manager()
            _ = try await manager.createLogicalRouter(OVNLogicalRouter(name: "lr"))
            _ = try await manager.createLogicalRouterPort(
                OVNLogicalRouterPort(name: "lrp", mac: "0a:00:00:00:00:01", networks: ["10.0.0.1/24"]),
                onRouter: "lr")
            func chassis() async throws -> [String] {
                let port = try #require(try await manager.getLogicalRouterPort(named: "lrp"))
                return try await agent.gatewayChassisBindings(of: port).map(\.target.chassisName)
            }
            let target = GatewayChassisTarget(chassisName: "host-a", priority: 2, isFromSite: true)
            try await agent.apply([.create(target)], toPort: "lrp")
            let seen: [[String]]? = await agent.withSharedPassReads {
                do {
                    let before = try await chassis()
                    let port = try #require(try await manager.getLogicalRouterPort(named: "lrp"))
                    let uuid = try await agent.gatewayChassisBindings(of: port)[0].uuid
                    let moved = GatewayChassisTarget(chassisName: "host-b", priority: 2, isFromSite: true)
                    try await agent.apply([.update(uuid: uuid, moved)], toPort: "lrp")
                    return [before, try await chassis()]
                } catch {
                    Issue.record(error)
                    return nil
                }
            }
            #expect(seen == [["host-a"], ["host-b"]])

            // The gateway watch runs beside a pass and has to see another client's change.
            let beside: [[String]]? = await agent.withSharedPassReads {
                do {
                    let before = try await chassis()
                    let uuid = try #require(try await manager.getGatewayChassis().first?.uuid)
                    try await manager.updateGatewayChassis(
                        uuid: uuid, OVNGatewayChassis(name: "lrp-host-c", chassis_name: "host-c", priority: 2))
                    return [before, try await Task.detached { try await chassis() }.value]
                } catch {
                    Issue.record(error)
                    return nil
                }
            }
            #expect(beside == [["host-b"], ["host-c"]])
        }
    }
}

extension RealNorthbound {
    /// Has the server log every request from now on.
    fileprivate func logRequests() async throws {
        try await control(["vlog/set", "jsonrpc:file:dbg"])
    }

    /// How often each table was read whole since `logRequests()`.
    fileprivate func wholeTableReads() throws -> [String: Int] {
        let log = try String(contentsOfFile: logPath, encoding: .utf8)
        var reads: [String: Int] = [:]
        for line in log.split(separator: "\n") where line.contains("received request") {
            for operation in line.split(separator: "{") where operation.contains(#""op":"select""#) {
                guard operation.contains(#""where":[]"#),
                    let table = operation.split(separator: #""table":""#).last?.prefix(while: { $0 != "\"" })
                else { continue }
                reads[String(table), default: 0] += 1
            }
        }
        return reads
    }
}
#endif
