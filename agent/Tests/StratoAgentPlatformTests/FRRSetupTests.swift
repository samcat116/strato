import Foundation
import Logging
import StratoShared
import Testing

@testable import StratoAgentCore

@Suite("FRR setup")
struct FRRSetupTests {
    private func config(asNumber: UInt32 = 64512, pools: [String] = []) throws -> FRRConfig {
        try FRRConfig(
            asNumber: asNumber, addressPools: pools,
            host: HostUplinkConfig(
                loopback: IPv4Address("10.255.0.1"),
                links: [UplinkLink(interface: "eth0"), UplinkLink(interface: "eth1")]))
    }

    private func text(_ config: FRRConfig) -> String {
        FRRConfigRenderer.render(config, version: FRRVersion(major: 10, minor: 5))
    }

    private func run(_ host: FakeFRR, _ config: FRRConfig?) async throws -> FRRSetup.Outcome {
        try await FRRSetup(host: host, logger: Logger(label: "test"), pollInterval: .zero).run(config)
    }

    @Test("Without uplink settings FRR only starts, with the daemons a BGP site needs")
    func daemonsOnly() async throws {
        let host = FakeFRR(saved: "log syslog informational\n")
        #expect(try await run(host, nil) == .ready)
        #expect(await host.enabled == "bgpd=yes\nospfd=no\nbfdd=yes\nvrrpd=yes\n")
        #expect(await host.events == [.start(restart: true)])
    }

    @Test("A second run doesn't restart FRR")
    func secondRun() async throws {
        let host = FakeFRR(saved: nil, enabled: "bgpd=yes\nbfdd=yes\nvrrpd=yes\n")
        #expect(try await run(host, nil) == .ready)
        #expect(await host.events == [.start(restart: false)])
    }

    @Test("The first config announces the host's loopback, and every link's session is reported")
    func firstConfig() async throws {
        let host = FakeFRR(saved: nil, neighbors: [FRRSession(peer: "eth0", state: "Established")])
        let outcome = try await run(host, config())
        #expect(
            outcome
                == .configured([
                    FRRSession(peer: "eth0", state: "Established"), FRRSession(peer: "eth1", state: "Idle"),
                ]))
        let saved = try #require(await host.saved)
        #expect(saved == text(try config()))
        #expect(saved.contains("  network 10.255.0.1/32"))
        #expect(!saved.contains(" ge 32"))
    }

    @Test("A first config can be corrected, but the agent's own is newer than the installer's")
    func rerun() async throws {
        let first = FakeFRR(saved: text(try config(asNumber: 64999)))
        _ = try await run(first, config())
        #expect(await first.saved == text(try config()))

        let agents = text(try config(pools: ["203.0.113.0/24"]))
        let configured = FakeFRR(saved: agents)
        #expect(try await run(configured, config()) == .alreadyConfigured)
        #expect(await configured.saved == agents)
    }

    @Test("An operator's FRR isn't changed or restarted")
    func operatorConfig() async throws {
        let host = FakeFRR(saved: "router ospf\n")
        #expect(try await run(host, config()) == .operatorConfig)
        #expect(await host.events.isEmpty)
        #expect(await host.enabled.contains("bgpd=no"))
    }

    @Test("A config FRR doesn't take is an error")
    func refused() async throws {
        let host = FakeFRR(saved: nil)
        await host.failLoads(containing: "router bgp", with: .refused("line 3"))
        await #expect(throws: FRRError.self) { try await run(host, config()) }
        #expect(await host.saved == nil)
    }

    @Test("The last line for a daemon counts, and a missing one is added")
    func daemonsFile() {
        #expect(FRRDaemons.enabling(["bgpd"], in: "bgpd=yes\nbgpd=no\n") == "bgpd=yes\nbgpd=yes\n")
        #expect(FRRDaemons.enabling(["bfdd"], in: "#bfdd=no\nbgpd=yes\n") == "#bfdd=no\nbgpd=yes\nbfdd=yes\n")
        #expect(FRRDaemons.enabling(["bfdd"], in: "bfdd=yes # on\n") == "bfdd=yes # on\n")
    }

    @Test("Sessions are read from all VRFs and address families")
    func sessions() throws {
        let json = """
            {"default":{"ipv4Unicast":{"as":64512,"peers":{"eth0":{"state":"Established"},"eth1":{"state":"Idle"}},
            "bestPath":{"multiPathRelax":"true"}},"ipv6Unicast":{"peers":{"eth0":{"state":"Established"}}}},
            "blue":{"ipv4Unicast":{"peers":{"192.0.2.1":{"state":"Active"}}}}}
            """
        #expect(
            try FRRSession.parse(Data(json.utf8)) == [
                FRRSession(peer: "192.0.2.1", state: "Active"), FRRSession(peer: "eth0", state: "Established"),
                FRRSession(peer: "eth1", state: "Idle"),
            ])
        #expect(try FRRSession.parse(Data("{\n}\n".utf8)).isEmpty)
    }

    /// Answers `vtysh` commands by their first two words after `show`. Without an
    /// answer it exits as it does when a daemon doesn't reply.
    private struct VTYSH: NodeDependencyCommandExecuting {
        let answers: [String: String]

        func execute(_ command: BoundedHostCommand) async throws -> ProcessResult {
            let answer = answers.first { command.arguments[1].hasPrefix("show \($0.key)") }?.value
            return ProcessResult(
                terminationStatus: answer == nil ? 1 : 0, standardOutput: Data((answer ?? "").utf8),
                standardError: Data())
        }
    }

    @Test(
        "A host has a session, has none, or FRR doesn't say",
        arguments: [
            (
                ["bgp": #"{"default":{"ipv4Unicast":{"peers":{"a":{"state":"Idle"},"b":{"state":"Established"}}}}}"#],
                true
            ),
            (["bgp": #"{"default":{"ipv4Unicast":{"peers":{"a":{"state":"Idle"}}}}}"#], false),
            // FRR or its BGP daemon has stopped.
            ([:], false), (["daemons": "zebra bfdd"], false),
            // It runs and didn't answer in time.
            (["daemons": "zebra bgpd bfdd"], nil),
        ] as [([String: String], Bool?)])
    func hasSession(answers: [String: String], expected: Bool?) async {
        #expect(await FRRHost(executor: VTYSH(answers: answers)).hasSession() == expected)
    }
}

@Suite("FRR dependency")
struct FRRDependencyModuleTests {
    private struct Systemd: SystemdControlling {
        let load: String
        let active: String

        func inspect(unit: String) -> SystemdUnitObservation {
            SystemdUnitObservation(name: unit, loadState: load, activeState: active, subState: "", unitFileState: "")
        }
        func discoverFirst(units: [String]) -> SystemdUnitObservation { inspect(unit: units[0]) }
    }

    private func inspect(
        load: String = "loaded", active: String = "active", version: String? = "10.5.1", required: Bool = true,
        peers: [String] = ["eth0", "eth1"], hosts: Bool = false, failure: String? = nil,
        sessions: [String] = ["eth0", "eth1"], up: [String]? = ["eth0", "eth1"], vrrp: [VRRPGroup] = []
    ) async -> NodeDependencyInspection {
        await FRRDependencyModule(
            systemd: Systemd(load: load, active: active), version: { version },
            expectation: {
                .init(isRequired: required, peers: peers, arePeersHosts: hosts, configurationFailure: failure)
            },
            sessions: {
                guard let up else { throw FRRError.unavailable("no answer") }
                return sessions.map { FRRSession(peer: $0, state: up.contains($0) ? "Established" : "Idle") }
            },
            vrrpGroups: { vrrp }
        ).inspect()
    }

    @Test("FRR is healthy with all of its sessions")
    func healthy() async {
        let inspection = await inspect()
        #expect(inspection.functionalState == .healthy)
        #expect(inspection.reason == nil)
        #expect(inspection.supervisorState == .active)
    }

    @Test("One lost session is a warning, and losing all of them is a failure")
    func lostSessions() async {
        let one = await inspect(up: ["eth0"])
        #expect(one.functionalState == .degraded)
        #expect(one.reason?.message == "No BGP session with eth1")
        #expect(await inspect(up: []).functionalState == .unhealthy)
        #expect(await inspect(up: nil).functionalState == .unhealthy)
    }

    @Test("At a peered site, other hosts that are down or missing don't make this host fail")
    func peeredHosts() async {
        #expect(await inspect(hosts: true, up: []).functionalState == .degraded)
        #expect(await inspect(peers: [], hosts: true, sessions: []).functionalState == .healthy)
        #expect(await inspect(peers: [], hosts: true, failure: "no", sessions: []).functionalState == .unhealthy)
    }

    @Test("A host of a peered site that can't take the shared address isn't healthy")
    func stoppedVRRP() async throws {
        // Two hosts of a real site, where AppArmor stopped vrrpd.
        let json = """
            [{"vrid":10,"interface":"lan0","v4":{"status":"Initialize","addresses":["192.168.50.10"]},
            "v6":{"status":"Backup","addresses":["2001:db8:50::10"]}}]
            """
        let groups = try VRRPGroup.parse(Data(json.utf8))
        #expect(groups == [.init(isIPv6: false, status: "Initialize"), .init(isIPv6: true, status: "Backup")])
        let stopped = await inspect(hosts: true, vrrp: groups)
        #expect(stopped.functionalState == .degraded)
        #expect(stopped.reason?.message.contains("can't take the site's shared IPv4 address") == true)
        // Nothing leads to this host any more.
        #expect(await inspect(hosts: true, up: [], vrrp: groups).functionalState == .unhealthy)
        #expect(await inspect(peers: [], hosts: true, sessions: [], vrrp: groups).functionalState == .unhealthy)

        #expect(await inspect(hosts: true, vrrp: [groups[1]]).functionalState == .healthy)
        #expect(await inspect(vrrp: groups).functionalState == .healthy)
        let onlyIPv4 = """
            [{"v4":{"status":"Master","addresses":["192.0.2.1"]},"v6":{"status":"Initialize","addresses":[]}}]
            """
        #expect(try VRRPGroup.parse(Data(onlyIPv4.utf8)) == [.init(isIPv6: false, status: "Master")])
        #expect(try VRRPGroup.parse(Data("[]".utf8)).isEmpty)
    }

    @Test("A stopped or missing FRR fails a BGP site's host, and is only mentioned elsewhere")
    func stopped() async {
        for required in [true, false] {
            let state: NodeDependencyFunctionalState = required ? .unhealthy : .healthy
            let stopped = await inspect(active: "inactive", required: required)
            #expect(stopped.functionalState == state)
            #expect(stopped.isNeeded == required)
            #expect(stopped.reason?.code == .inactiveUnit)
            #expect(stopped.supervisorState == .inactive)
            let missing = await inspect(load: "not-found", active: "inactive", version: nil, required: required)
            #expect(missing.functionalState == state)
            #expect(missing.reason?.code == .missingBinary)
        }
    }

    @Test("A config the agent couldn't load is reported even while the old one still works")
    func configurationFailure() async {
        let inspection = await inspect(failure: "FRR can't read the new config")
        #expect(inspection.functionalState == .degraded)
        #expect(inspection.reason?.message == "FRR can't read the new config")
    }

    @Test("With an operator's config, the sessions FRR has are the ones that count")
    func operatorManaged() async {
        #expect(await inspect(peers: []).functionalState == .healthy)
        #expect(await inspect(peers: [], up: ["eth1"]).functionalState == .degraded)
    }

    @Test("FRR outside this host's systemd counts when it answers")
    func container() async {
        let inspection = await inspect(load: "unknown", active: "unknown")
        #expect(inspection.functionalState == .healthy)
        #expect(inspection.supervisorState == .notApplicable)
    }
}
