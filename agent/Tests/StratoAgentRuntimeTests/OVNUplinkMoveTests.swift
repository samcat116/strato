#if os(Linux)
import Foundation
import Logging
import StratoAgentCore
import StratoShared
import SwiftOVN
import Testing

@testable import StratoAgentRuntime

/// STR-439: moving routers from a switch of their own to the uplink switch.
/// OVN itself doesn't run here, so `Path` says which addresses answer.
extension OVNUplinkSwitchTests {
    private struct Path: UplinkPath {
        /// Addresses that stop answering once their router is on the uplink switch.
        var brokenOnUplinkSwitch: Set<String> = []
        var silent: Set<String> = []
        /// VMs whose host serves them. Nil for all of them.
        var boundPorts: Set<String>?
        /// The VLAN that every router is in.
        var vlan: UInt16?
        /// Called when a moved router is checked.
        var whenChecking: @Sendable () async throws -> Void = {}
        let manager: OVNManager

        func waitUntilApplied(for router: DesiredRouter) async throws -> Set<String> {
            if try await isMoved(router.externalSwitchRouterPortName) { try await whenChecking() }
            return boundPorts ?? Set(router.dnatRules.compactMap(\.logicalPort))
        }

        func answering(
            _ targets: [UplinkProbeTarget], bridge: String, vlan: UInt16?
        ) async throws -> Set<UplinkProbeTarget> {
            guard vlan == self.vlan else { return [] }
            var answers = Set(targets.filter { !silent.contains($0.address) })
            for port in ["lsp-ext-a-router", "lsp-ext-b-router"] where try await isMoved(port) {
                answers = answers.filter { !brokenOnUplinkSwitch.contains($0.address) }
            }
            return answers
        }

        private func isMoved(_ port: String) async throws -> Bool {
            guard let uuid = try await manager.getLogicalSwitchPort(named: port)?.uuid else { return false }
            return try await manager.getLogicalSwitch(named: "ls-uplink")?.ports?.contains(uuid) ?? false
        }
    }

    private var ownSwitches: [String: Set<String>] {
        ["ls-ext-a": ["ln-ext-a", "lsp-ext-a-router"], "ls-ext-b": ["ln-ext-b", "lsp-ext-b-router"]]
    }
    private var sharedSwitch: [String: Set<String>] {
        ["ls-uplink": ["ln-uplink", "lsp-ext-a-router", "lsp-ext-b-router"]]
    }

    private func move(
        _ networks: [DesiredNetworkState], agent: NetworkServiceLinux, path: Path,
        failures: [ReconcileStepFailure] = [], protected: ProtectedTopology = ProtectedTopology()
    ) async {
        await agent.moveRoutersToUplinkSwitch(
            networks, protected: protected, failures: failures, path: path, checkTimeout: .milliseconds(300))
    }

    /// Projects a and b on switches of their own, as before STR-436, at a site
    /// that has a range now.
    private func withOldLayout(
        _ body: (RealNorthbound, NetworkServiceLinux, OVNManager) async throws -> Void
    ) async throws {
        try await withNorthbound { northbound in
            let agent = try await northbound.agent(uplink: OVNUplinkConfig(externalCIDR: "203.0.113.2/24"))
            let manager = try await northbound.manager()
            try await reconcile([a.network(nil), b.network(nil)], on: Uplink(agent: agent))
            try await reconcile([a.network(17), b.network(18)], on: Uplink(agent: agent))
            #expect(try await externalSwitches(manager) == ownSwitches)
            try await body(northbound, agent, manager)
        }
    }

    @Test("Every project moves, keeps its addresses, and leaves no old switch behind")
    func moveAll() async throws {
        try await withOldLayout { _, agent, manager in
            let path = Path(manager: manager)
            await move([a.network(17), b.network(18)], agent: agent, path: path)
            #expect(try await externalSwitches(manager) == ownSwitches, "nobody asked for a move")

            func nat() async throws -> Set<[String?]> {
                Set(try await manager.getNATRules().map { [$0.uuid, $0.external_ip, $0.logical_ip, $0.external_mac] })
            }
            let before = try await (nat(), manager.getLogicalSwitchPort(named: "lsp-ext-a-router")?.uuid)
            let networks = [a.network(17, moveAttempt: 1), b.network(18, moveAttempt: 1)]
            await move(networks, agent: agent, path: path)

            #expect(try await externalSwitches(manager) == sharedSwitch)
            #expect(try await nat() == before.0)
            #expect(try await manager.getLogicalSwitchPort(named: "lsp-ext-a-router")?.uuid == before.1)
            #expect(try await manager.getLogicalSwitchPorts().allSatisfy { !$0.name.hasPrefix("ln-ext-") })
            for router in try await manager.getLogicalRouters() {
                #expect(router.options?["dynamic_neigh_routers"] == "true")
            }
            #expect(
                await agent.observeUplinkSwitches(networks)
                    == ["a": ObservedUplinkSwitch(isShared: true), "b": ObservedUplinkSwitch(isShared: true)])
            try await reconcile(networks, on: Uplink(agent: agent))
            #expect(try await externalSwitches(manager) == sharedSwitch)
        }
    }

    @Test("A project that stops answering moves back, and the rest wait for the next attempt")
    func failedMoveGoesBack() async throws {
        try await withOldLayout { _, agent, manager in
            // The floating IP of a, not its uplink address.
            let broken = Path(brokenOnUplinkSwitch: ["203.0.113.101"], manager: manager)
            let networks = [a.network(17, moveAttempt: 1), b.network(18, moveAttempt: 1)]
            await move(networks, agent: agent, path: broken)

            #expect(
                try await externalSwitches(manager) == ownSwitches.merging(["ls-uplink": ["ln-uplink"]]) { $1 })
            let observed = await agent.observeUplinkSwitches(networks)
            #expect(observed["a"]?.optionalFailedMoveAttempt == 1)
            #expect(observed["a"]?.moveError.contains("203.0.113.101") == true)
            #expect(observed["b"]?.optionalFailedMoveAttempt == 1)
            #expect(observed["b"]?.moveError.contains("another project") == true)

            // The same attempt isn't repeated, whatever the path does now.
            try await reconcile(networks, on: Uplink(agent: agent))
            await move(networks, agent: agent, path: Path(manager: manager))
            #expect(try await externalSwitches(manager) == ownSwitches)

            await move(
                [a.network(17, moveAttempt: 2), b.network(18, moveAttempt: 2)], agent: agent,
                path: Path(manager: manager))
            #expect(try await externalSwitches(manager) == sharedSwitch)
        }
    }

    @Test("A project that can't be checked or would lose settings stays, and the others move")
    func refusedMoves() async throws {
        try await withOldLayout { _, agent, manager in
            let networks = [a.network(17, moveAttempt: 1), b.network(18, moveAttempt: 1)]
            let theirs = try await manager.createLogicalSwitchPort(
                OVNLogicalSwitchPort(name: "theirs"), onSwitch: "ls-ext-a")
            // The floating IP of b doesn't answer before either, so it can't be missed.
            await move(networks, agent: agent, path: Path(silent: ["203.0.113.102"], manager: manager))
            #expect(
                try await externalSwitches(manager) == [
                    "ls-ext-a": ["ln-ext-a", "lsp-ext-a-router", "theirs"],
                    "ls-uplink": ["ln-uplink", "lsp-ext-b-router"],
                ])
            #expect(await agent.observeUplinkSwitches(networks)["a"]?.moveError.contains("theirs") == true)

            try await manager.deleteLogicalSwitchPort(uuid: theirs)
            let again = [a.network(17, moveAttempt: 2), b.network(18, moveAttempt: 2)]
            await move(again, agent: agent, path: Path(silent: ["203.0.113.17"], manager: manager))
            #expect(await agent.observeUplinkSwitches(again)["a"]?.optionalFailedMoveAttempt == 2)
            #expect(await agent.observeUplinkSwitches(again)["b"]?.isShared == true)
        }
    }

    @Test("The first project brings its VLAN tag, and one with another tag stays where it is")
    func differentVLAN() async throws {
        try await withOldLayout { _, agent, manager in
            let port = try #require(await manager.getLogicalSwitchPort(named: "ln-ext-a"))
            let uuid = try #require(port.uuid)
            try await manager.updateLogicalSwitchPort(uuid: uuid, OVNLogicalSwitchPort(name: port.name, tag: 7))
            let networks = [a.network(17, moveAttempt: 1), b.network(18, moveAttempt: 1)]
            await move(networks, agent: agent, path: Path(vlan: 7, manager: manager))
            let observed = await agent.observeUplinkSwitches(networks)
            #expect(observed["a"]?.isShared == true)
            #expect(try await manager.getLogicalSwitchPort(named: "ln-uplink")?.tag == 7)
            #expect(observed["b"]?.moveError.contains("VLAN") == true)
        }
    }

    /// An agent can stop at any time. An old switch without its localnet port has
    /// lost the VLAN tag that the check of an unfinished move needs.
    @Test("The old switch and its localnet port go in one transaction")
    func oldSwitchGoesAtOnce() async throws {
        try await withOldLayout { northbound, agent, manager in
            let before = try northbound.deletions().count
            await move(
                [a.network(17, moveAttempt: 1), b.network(18, moveAttempt: 1)], agent: agent,
                path: Path(manager: manager))
            #expect(try await externalSwitches(manager) == sharedSwitch)
            #expect(
                try northbound.deletions().dropFirst(before)
                    == Array(repeating: ["Logical_Switch": 1, "Logical_Switch_Port": 1], count: 2)[...])
        }
    }

    @Test("A VM that stops during the move doesn't count against it")
    func stoppedVM() async throws {
        try await withOldLayout { _, agent, manager in
            await move(
                [a.network(17, moveAttempt: 1), b.network(18, moveAttempt: 1)], agent: agent,
                path: Path(
                    brokenOnUplinkSwitch: ["203.0.113.101", "203.0.113.102"], boundPorts: [], manager: manager))
            let switches = try await externalSwitches(manager)
            #expect(switches == sharedSwitch)
        }
    }

    @Test("Projects whose networks failed or were skipped don't move", arguments: [true, false])
    func unhealthyProjectsWait(failed: Bool) async throws {
        try await withOldLayout { _, agent, manager in
            await move(
                [a.network(17, moveAttempt: 1), b.network(18, moveAttempt: 1)], agent: agent,
                path: Path(manager: manager),
                failures: failed
                    ? [ReconcileStepFailure(message: "no", classification: .transient, affectedNetworkIds: [a.id])]
                    : [],
                protected: failed
                    ? ProtectedTopology() : NetworkReconciler.protectedTopology(forStale: [a.network(17)]))
            let switches = try await externalSwitches(manager)
            #expect(
                switches == [
                    "ls-ext-a": ["ln-ext-a", "lsp-ext-a-router"], "ls-uplink": ["ln-uplink", "lsp-ext-b-router"],
                ])
        }
    }

    /// Stops the agent once project a's port has moved, before it was checked.
    private func stopHalfway(_ agent: NetworkServiceLinux, _ manager: OVNManager) async throws {
        let networks = [a.network(17, moveAttempt: 1), b.network(18, moveAttempt: 1)]
        await move(
            networks, agent: agent, path: Path(whenChecking: { throw CancellationError() }, manager: manager))
        #expect(
            try await externalSwitches(manager) == [
                "ls-ext-a": ["ln-ext-a"], "ls-ext-b": ["ln-ext-b", "lsp-ext-b-router"],
                "ls-uplink": ["ln-uplink", "lsp-ext-a-router"],
            ])
        #expect(await agent.observeUplinkSwitches(networks)["a"] == ObservedUplinkSwitch(isShared: false))
    }

    @Test("Another agent finishes a move that was cut off, or takes it back", arguments: [true, false])
    func resume(works: Bool) async throws {
        try await withOldLayout { northbound, agent, manager in
            try await stopHalfway(agent, manager)

            // No attempt here: a move that has started doesn't need one to end.
            let networks = [a.network(17), b.network(18)]
            let next = try await northbound.agent(uplink: OVNUplinkConfig(externalCIDR: "203.0.113.2/24"))
            try await reconcile(networks, on: Uplink(agent: next))
            #expect(try await externalSwitches(manager)["ls-ext-a"] == ["ln-ext-a"], "the way back must stay")

            let path = Path(brokenOnUplinkSwitch: works ? [] : ["203.0.113.17"], manager: manager)
            await move(networks, agent: next, path: path)
            let switches = try await externalSwitches(manager)
            #expect(switches["ls-ext-a"] == (works ? nil : ["ln-ext-a", "lsp-ext-a-router"]))
            #expect(switches["ls-ext-b"] == ["ln-ext-b", "lsp-ext-b-router"])
            #expect(switches["ls-uplink"] == (works ? ["ln-uplink", "lsp-ext-a-router"] : ["ln-uplink"]))
        }
    }

    @Test("Removing the site's range during a move puts the project back on its own switch")
    func rangeRemovedHalfway() async throws {
        try await withOldLayout { _, agent, manager in
            try await stopHalfway(agent, manager)
            try await reconcile([a.network(nil), b.network(nil)], on: Uplink(agent: agent))
            #expect(try await externalSwitches(manager) == ownSwitches)

            // It can still move later.
            let networks = [a.network(17, moveAttempt: 1), b.network(18, moveAttempt: 1)]
            try await reconcile(networks, on: Uplink(agent: agent))
            await move(networks, agent: agent, path: Path(manager: manager))
            #expect(try await externalSwitches(manager) == sharedSwitch)
        }
    }

    @Test("A project that goes away during its move leaves nothing behind")
    func projectRemovedHalfway() async throws {
        try await withOldLayout { _, agent, manager in
            try await stopHalfway(agent, manager)
            try await reconcile([b.network(18)], on: Uplink(agent: agent))
            #expect(try await externalSwitches(manager) == ["ls-ext-b": ["ln-ext-b", "lsp-ext-b-router"]])
        }
    }

    private func routedPass(
        _ networks: [DesiredNetworkState], agent: NetworkServiceLinux,
        protected: ProtectedTopology = ProtectedTopology()
    ) async throws {
        await agent.becomeRouted()
        try await reconcile(networks, on: Uplink(agent: agent))
        await agent.moveRoutersAtRoutedSite(networks, protected: protected, failures: [])
    }

    @Test("At a routed site projects move without being asked, and nothing checks for answers on a LAN")
    func routedSiteMovesAll() async throws {
        try await withOldLayout { _, agent, manager in
            let networks = [a.network(17), b.network(18)]
            await agent.moveRoutersAtRoutedSite(networks, protected: ProtectedTopology(), failures: [])
            #expect(try await externalSwitches(manager) == ownSwitches, "a LAN site waits for an operator")

            let port = try await manager.getLogicalSwitchPort(named: "lsp-ext-a-router")?.uuid
            try await routedPass(networks, agent: agent)
            #expect(try await externalSwitches(manager) == sharedSwitch)
            #expect(try await manager.getLogicalSwitchPort(named: "lsp-ext-a-router")?.uuid == port)
            #expect(await agent.observeUplinkSwitches(networks)["a"] == ObservedUplinkSwitch(isShared: true))
            try await routedPass(networks, agent: agent)
            #expect(try await externalSwitches(manager) == sharedSwitch)
        }
    }

    @Test("At a routed site a project that would lose settings stays until they are gone")
    func routedSiteRefuses() async throws {
        try await withOldLayout { _, agent, manager in
            let networks = [a.network(17), b.network(18)]
            let theirs = try await manager.createLogicalSwitchPort(
                OVNLogicalSwitchPort(name: "theirs"), onSwitch: "ls-ext-a")
            let port = try #require(await manager.getLogicalSwitchPort(named: "ln-ext-b"))
            try await manager.updateLogicalSwitchPort(
                uuid: try #require(port.uuid), OVNLogicalSwitchPort(name: port.name, tag: 7))
            try await routedPass(networks, agent: agent)
            let observed = await agent.observeUplinkSwitches(networks)
            #expect(observed["a"]?.optionalFailedMoveAttempt == 0)
            #expect(observed["a"]?.moveError.contains("theirs") == true)
            #expect(observed["b"]?.moveError.contains("VLAN") == true)
            // The uplink switch keeps nothing that is set on it until a project is there.
            #expect(observed["b"]?.moveError.contains("Change those of ln-ext-b") == true)
            #expect(try await manager.getLogicalSwitchPort(named: "ln-uplink")?.tag == nil)

            // Nobody has to ask for another attempt.
            try await manager.deleteLogicalSwitchPort(uuid: theirs)
            try await routedPass(networks, agent: agent)
            #expect(await agent.observeUplinkSwitches(networks)["a"] == ObservedUplinkSwitch(isShared: true))
        }
    }

    @Test("A move that was cut off before the site became routed ends there without a check")
    func routedSiteFinishes() async throws {
        try await withOldLayout { _, agent, manager in
            try await stopHalfway(agent, manager)
            let networks = [a.network(17, moveAttempt: 1), b.network(18, moveAttempt: 1)]
            try await routedPass(networks, agent: agent)
            #expect(try await externalSwitches(manager) == sharedSwitch)
        }
    }

    @Test("Projects whose networks failed or were skipped don't move at a routed site", arguments: [true, false])
    func routedSiteSkips(failed: Bool) async throws {
        try await withOldLayout { _, agent, manager in
            await agent.becomeRouted()
            await agent.moveRoutersAtRoutedSite(
                [a.network(17), b.network(18)],
                protected: failed
                    ? ProtectedTopology() : NetworkReconciler.protectedTopology(forStale: [a.network(17)]),
                failures: failed
                    ? [ReconcileStepFailure(message: "no", classification: .transient, affectedNetworkIds: [a.id])]
                    : [])
            let switches = try await externalSwitches(manager)
            #expect(
                switches == [
                    "ls-ext-a": ["ln-ext-a", "lsp-ext-a-router"], "ls-uplink": ["ln-uplink", "lsp-ext-b-router"],
                ])
        }
    }

    /// The port moves over a connection of its own, which the fence has to cover.
    @Test("A replaced controller can't finish a move")
    func fencedMove() async throws {
        try await withOldLayout { northbound, agent, manager in
            let successor = try await northbound.manager()
            let networks = [a.network(17, moveAttempt: 1), b.network(18, moveAttempt: 1)]
            await agent.moveRouters(
                networks, epoch: 1,
                path: Path(
                    brokenOnUplinkSwitch: ["203.0.113.17"],
                    whenChecking: {
                        // Detached: another agent isn't inside this one's fence.
                        _ = try await Task.detached {
                            try await successor.claimWriterEpoch(2, key: NetworkServiceLinux.topologyEpochKey)
                        }.value
                    }, manager: manager))
            #expect(try await externalSwitches(manager)["ls-uplink"] == ["ln-uplink", "lsp-ext-a-router"])
            #expect(await agent.observeUplinkSwitches(networks)["a"] == ObservedUplinkSwitch(isShared: false))
        }
    }
}

extension NetworkServiceLinux {
    fileprivate func becomeRouted() {
        siteUplink = DesiredSiteUplink(
            type: .bgp, gatewayCIDR: "203.0.113.1/24", asNumber: 64512, addressPools: ["203.0.113.0/24"],
            gatewayHosts: [])
    }

    /// The moves of one pass as this site's controller at `epoch`.
    fileprivate func moveRouters(_ networks: [DesiredNetworkState], epoch: UInt64, path: some UplinkPath) async {
        #expect(await admitTopologyWriter(.init(epoch: epoch)) == .fenced(epoch: epoch))
        await withTopologyFence(epoch) {
            await moveRoutersToUplinkSwitch(
                networks, protected: ProtectedTopology(), failures: [], path: path,
                checkTimeout: .milliseconds(300))
        }
    }
}
#endif
