import Foundation
import Logging
import StratoAgentCore
import StratoShared

#if os(Linux)
import SwiftOVN

/// Moves routers that have an external switch of their own to the site's uplink
/// switch, one at a time (STR-439).
///
/// One transaction moves the port, so a router is always on one of the two
/// switches. Its old switch goes only after the addresses that answered before
/// the move answer again. If they don't, another transaction puts the port back.
///
/// That is for a LAN site. `moveRoutersAtRoutedSite` does it at a routed one.
extension NetworkServiceLinux {
    /// A pass starts no further move after this, so that it also gets to the rest
    /// of the desired state.
    private static let movesPerPass: Duration = .seconds(20)

    /// Finish interrupted moves, and start the ones an operator asked for.
    /// `protected` holds the switches of networks this pass skipped as stale.
    func moveRoutersToUplinkSwitch(
        _ networks: [DesiredNetworkState], protected: ProtectedTopology, failures: [ReconcileStepFailure],
        path: (any UplinkPath)? = nil, checkTimeout: Duration = .seconds(15)
    ) async {
        guard networks.contains(where: { $0.optionalUplinkAddress != nil }),
            !AdvertiserRouter.isNeeded(at: siteUplink)
        else { return }
        let start = ContinuousClock.now
        do {
            repeat {
                let observed = try await observeTopology()
                let routers = NetworkReconciler.plan(
                    networks: networks, routerKeysOnOwnSwitch: observed.routerKeysOnOwnSwitch
                ).routers
                let unfinished = routers.first {
                    $0.usesUplinkSwitch && observed.uplinkMoves[$0.routerKey]?.state == .checking
                }
                let next = UplinkSwitchMove.next(
                    among: routers.filter { router in
                        !protected.externalSwitchNames.contains(router.externalSwitchName)
                            && !failures.contains { $0.affects(router, in: networks) }
                    }, records: observed.uplinkMoves)
                guard let router = unfinished ?? next, let uplink = try resolvedUplink(for: router)?.uplink else {
                    return
                }
                let move = RouterMove(
                    router: router, uplink: uplink, path: try await uplinkPath(or: path),
                    checkTimeout: checkTimeout)
                if let record = observed.uplinkMoves[router.routerKey], unfinished != nil {
                    try await finish(move, record: record)
                } else if let attempt = router.uplinkMoveAttempt {
                    try await self.start(move, attempt: attempt)
                }
            } while ContinuousClock.now - start < Self.movesPerPass
        } catch {
            // The database says how far it got, and the next pass carries on.
            logger.error(
                "Could not complete a move to the uplink switch; retrying on the next sync",
                metadata: ["error": .string(error.localizedDescription)])
        }
    }

    /// Move every router that still has a switch of its own at a routed site, and
    /// finish moves that began while it was a LAN (STR-450).
    ///
    /// Hosts there announce only what is on the uplink switch, so nothing outside
    /// reaches these routers where they are. That is why nobody has to ask for
    /// the move, and why it needs no check: there is no working path to compare
    /// with or to go back to.
    ///
    /// A router with a failure waits: before the site had a range, all routers had
    /// the same address, and one that still has it must not get next to others.
    func moveRoutersAtRoutedSite(
        _ networks: [DesiredNetworkState], protected: ProtectedTopology, failures: [ReconcileStepFailure]
    ) async {
        guard AdvertiserRouter.isNeeded(at: siteUplink),
            networks.contains(where: { $0.optionalUplinkAddress != nil })
        else { return }
        let observed: ObservedNetworkTopology
        do {
            observed = try await observeTopology()
        } catch {
            logger.error(
                "Could not look for routers to move to the uplink switch; retrying on the next sync",
                metadata: ["error": .string(error.localizedDescription)])
            return
        }
        let routers = NetworkReconciler.plan(
            networks: networks, routerKeysOnOwnSwitch: observed.routerKeysOnOwnSwitch
        ).routers
        for router in routers
        where !protected.externalSwitchNames.contains(router.externalSwitchName)
            && !failures.contains(where: { $0.affects(router, in: networks) })
        {
            let record = observed.uplinkMoves[router.routerKey]
            do {
                if router.usesUplinkSwitch {
                    if record?.state == .checking { try await removeOwnSwitch(of: router) }
                } else if router.uplinkAddress != nil, router.needsUplink,
                    observed.switchRouterPortNames.contains(router.externalSwitchRouterPortName)
                {
                    try await moveUnchecked(router, record: record)
                }
            } catch {
                logger.error(
                    "Could not move a router to the uplink switch; retrying on the next sync",
                    metadata: ["router": .string(router.name), "error": .string(error.localizedDescription)])
            }
        }
    }

    private func moveUnchecked(_ router: DesiredRouter, record: UplinkMoveRecord?) async throws {
        guard let physnet = try resolvedUplink(for: router)?.uplink.physnet else { return }
        var shared = router
        shared.usesUplinkSwitch = true
        try await ensureExternalSwitch(for: shared, physnet: physnet)
        let ownSwitch = OVNNaming.externalSwitchName(routerKey: router.routerKey)
        let attempt = router.uplinkMoveAttempt ?? 0
        if let refusal = try await settingsLostByMoving(from: ownSwitch, router: router, takingOverVLAN: false) {
            let refused = UplinkMoveRecord(state: .refused, attempt: attempt, error: "Not moved: \(refusal)")
            guard refused != record else { return }
            logger.warning(
                "Did not move a router to the uplink switch, so the site's hosts don't announce it",
                metadata: ["router": .string(router.name), "reason": .string(refusal)])
            try await recordRefusal(refused, on: ownSwitch)
            return
        }
        try await ensureUplinkSwitchOptions(onRouter: router.name)
        try await movePort(
            of: router, from: ownSwitch, to: OVNNaming.uplinkSwitchName,
            record: UplinkMoveRecord(state: .checking, attempt: attempt))
        try await removeOwnSwitch(of: router)
        logger.info(
            "Moved a router to the uplink switch, so that the site's hosts announce it",
            metadata: ["router": .string(router.name)])
    }

    /// Which switch each router with its own uplink address is on, by router key.
    func observeUplinkSwitches(_ networks: [DesiredNetworkState]) async -> [String: ObservedUplinkSwitch] {
        guard networks.contains(where: { $0.optionalUplinkAddress != nil }),
            let observed = try? await observeTopology()
        else { return [:] }
        let routers = NetworkReconciler.plan(
            networks: networks, routerKeysOnOwnSwitch: observed.routerKeysOnOwnSwitch
        ).routers
        var switches: [String: ObservedUplinkSwitch] = [:]
        for router in routers
        where router.uplinkAddress != nil && router.needsUplink
            && observed.switchRouterPortNames.contains(router.externalSwitchRouterPortName)
        {
            let record = observed.uplinkMoves[router.routerKey]
            if router.usesUplinkSwitch {
                switches[router.routerKey] = ObservedUplinkSwitch(isShared: record == nil)
            } else if let attempt = router.uplinkMoveAttempt, record.map({ $0.attempt < attempt }) ?? true,
                UplinkSwitchMove.isStopped(attempt: attempt, records: observed.uplinkMoves)
            {
                switches[router.routerKey] = ObservedUplinkSwitch(
                    isShared: false, failedMoveAttempt: attempt,
                    moveError: "Not moved, because another project at the site had to be moved back.")
            } else if let record, record.state != .checking {
                switches[router.routerKey] = ObservedUplinkSwitch(
                    isShared: false, failedMoveAttempt: record.attempt, moveError: record.error)
            } else {
                switches[router.routerKey] = ObservedUplinkSwitch(isShared: false)
            }
        }
        return switches
    }

    // MARK: - One router

    private struct RouterMove {
        let router: DesiredRouter
        let uplink: OVNUplinkConfig
        let path: any UplinkPath
        let checkTimeout: Duration

        var ownSwitch: String { OVNNaming.externalSwitchName(routerKey: router.routerKey) }
        var metadata: Logger.Metadata { ["router": .string(router.name)] }
        var targets: [UplinkProbeTarget] {
            uplink.externalIP.map { UplinkSwitchMove.probeTargets(for: router, uplinkAddress: $0) } ?? []
        }
    }

    private func start(_ move: RouterMove, attempt: UInt32) async throws {
        var shared = move.router
        shared.usesUplinkSwitch = true
        try await ensureExternalSwitch(for: shared, physnet: move.uplink.physnet)

        var answering: Set<UplinkProbeTarget> = []
        var refusal: String?
        do {
            refusal = try await settingsLostByMoving(from: move.ownSwitch, router: move.router)
            if refusal == nil {
                _ = try await move.path.waitUntilApplied(for: move.router)
                answering = try await move.path.answering(
                    move.targets, bridge: move.uplink.bridge, vlan: try await uplinkVLAN(of: move.router))
                if move.targets.first.map(answering.contains) != true {
                    refusal =
                        "the router's uplink address does not answer on the provider network now, "
                        + "so a move could not be checked"
                }
            }
        } catch let error where !(error is CancellationError) {
            refusal = error.localizedDescription
        }
        if let refusal {
            logger.warning(
                "Did not move a router to the uplink switch",
                metadata: move.metadata.merging(["reason": .string(refusal)]) { $1 })
            try await recordRefusal(
                UplinkMoveRecord(state: .refused, attempt: attempt, error: "Not moved: \(refusal)"),
                on: move.ownSwitch)
            return
        }

        try await ensureUplinkSwitchOptions(onRouter: move.router.name)
        let record = UplinkMoveRecord(
            state: .checking, attempt: attempt, addresses: Set(answering.map(\.address)))
        try await movePort(of: move.router, from: move.ownSwitch, to: OVNNaming.uplinkSwitchName, record: record)
        logger.info("Moved a router to the uplink switch; checking it", metadata: move.metadata)
        try await finish(move, record: record)
    }

    /// Keep the router on the uplink switch if it works there, or move it back.
    private func finish(_ move: RouterMove, record: UplinkMoveRecord) async throws {
        guard let reason = try await problem(with: move, expecting: record.addresses) else {
            try await removeOwnSwitch(of: move.router)
            logger.info("The router works on the uplink switch; removed its own", metadata: move.metadata)
            return
        }
        var record = record
        record.state = .movedBack
        record.error = "Moved back: \(reason)"
        try await movePort(of: move.router, from: OVNNaming.uplinkSwitchName, to: move.ownSwitch, record: record)
        logger.error(
            "The router did not work on the uplink switch; moved it back to its own",
            metadata: move.metadata.merging(["reason": .string(reason)]) { $1 })
    }

    /// Nil once every address that answered before the move answers again.
    private func problem(with move: RouterMove, expecting addresses: Set<String>) async throws -> String? {
        var deadline = ContinuousClock.now + move.checkTimeout
        var served: Set<String>?
        var problem = ""
        repeat {
            do {
                if served == nil {
                    served = try await move.path.waitUntilApplied(for: move.router)
                    // Traffic stops until this ends, and answers are due within a second now.
                    deadline = min(deadline, .now + .seconds(5))
                }
                // A floating IP whose VM has stopped meanwhile can't answer.
                let expected = move.targets.enumerated().filter { index, target in
                    index == 0
                        || addresses.contains(target.address)
                            && target.logicalPort.map { served?.contains($0) == true } ?? true
                }.map(\.element)
                let missing = Set(expected).subtracting(
                    try await move.path.answering(
                        expected, bridge: move.uplink.bridge, vlan: try await uplinkVLAN(of: move.router)))
                if missing.isEmpty { return nil }
                problem =
                    "no answer from \(missing.map(\.address).sorted().joined(separator: ", ")) on the provider network"
            } catch let error where !(error is CancellationError) {
                problem = error.localizedDescription
            }
            try await Task.sleep(for: .milliseconds(200))
        } while ContinuousClock.now < deadline
        return problem
    }

    /// The VLAN tag that an operator set on the localnet port of the router's own
    /// switch. After a move too: the router has to answer in the same VLAN.
    private func uplinkVLAN(of router: DesiredRouter) async throws -> UInt16? {
        let name = OVNNaming.localnetPortName(routerKey: router.routerKey)
        return try await ovnManager?.getLogicalSwitchPort(named: name)?.tag.flatMap(UInt16.init(exactly:))
    }

    /// What an operator set on a router's own switch that it would lose on the
    /// uplink switch, or nil. With `takingOverVLAN`, the first router to move
    /// brings the VLAN tag along. At a routed site that would cut off the others.
    private func settingsLostByMoving(
        from switchName: String, router: DesiredRouter, takingOverVLAN: Bool = true
    ) async throws -> String? {
        guard let ovnManager, let ownSwitch = try await ovnManager.getLogicalSwitch(named: switchName) else {
            throw NetworkError.ovnError("OVN has no logical switch \(switchName)")
        }
        let ports = try await ovnManager.getLogicalSwitchPorts()
        let names = Set(
            ports.filter { port in port.uuid.map { ownSwitch.ports?.contains($0) == true } ?? false }.map(\.name))
        let extra = names.subtracting([router.localnetPortName, router.externalSwitchRouterPortName])
        guard extra.isEmpty else {
            return "\(switchName) has ports that Strato did not create: \(extra.sorted().joined(separator: ", "))"
        }
        let references: [(String, [String]?)] = [
            ("ACLs", ownSwitch.acls), ("QoS rules", ownSwitch.qosRules), ("DNS records", ownSwitch.dnsRecords),
            ("load balancers", ownSwitch.loadBalancer), ("load balancer groups", ownSwitch.loadBalancerGroup),
            ("forwarding groups", ownSwitch.forwardingGroups), ("a Copp row", ownSwitch.copp.map { [$0] }),
        ]
        let settings =
            references.filter { !($0.1 ?? []).isEmpty }.map(\.0)
            + ((ownSwitch.other_config ?? [:]).isEmpty ? [] : ["other_config"])
        guard settings.isEmpty else {
            return "\(switchName) has settings that Strato did not make: \(settings.joined(separator: ", "))"
        }
        guard let own = ports.first(where: { $0.name == router.localnetPortName }),
            let shared = ports.first(where: { $0.name == OVNNaming.uplinkLocalnetPortName }),
            let sharedID = shared.uuid
        else { throw NetworkError.ovnError("\(switchName) or the uplink switch has no localnet port") }
        if own.tag == shared.tag, own.options ?? [:] == shared.options ?? [:] { return nil }
        guard takingOverVLAN,
            try await ovnManager.getLogicalSwitch(named: OVNNaming.uplinkSwitchName)?.ports == [sharedID]
        else {
            return "the VLAN tag or options of port \(own.name) differ from those of \(shared.name). "
                + (takingOverVLAN ? "Set them the same first" : "Change those of \(own.name) to match first")
        }
        // Nobody uses the uplink switch yet, so it takes them over.
        try await ovnManager.updateLogicalSwitchPort(
            uuid: sharedID, OVNLogicalSwitchPort(name: shared.name, options: own.options, tag: own.tag))
        return nil
    }

    // MARK: - Writes

    private func recordRefusal(_ record: UplinkMoveRecord, on switchName: String) async throws {
        guard let ovnManager, let existing = try await ovnManager.getLogicalSwitch(named: switchName),
            let uuid = existing.uuid
        else { throw NetworkError.ovnError("OVN has no logical switch \(switchName)") }
        let others = (existing.external_ids ?? [:]).filter { !UplinkMoveRecord.externalIDKeys.contains($0.key) }
        try await ovnManager.updateLogicalSwitch(
            uuid: uuid,
            OVNLogicalSwitch(name: switchName, external_ids: others.merging(record.externalIDs) { $1 }))
    }

    /// Remove the switch and its localnet port together: OVSDB deletes a port in
    /// the transaction that deletes its switch. `removeExternalSwitch` deletes the
    /// port first. An agent that stopped after that would leave a `checking` switch
    /// without its VLAN tag, and the next one would check in the wrong VLAN.
    private func removeOwnSwitch(of router: DesiredRouter) async throws {
        guard let ovnManager else { throw NetworkError.notConnected("OVN manager not connected") }
        let name = OVNNaming.externalSwitchName(routerKey: router.routerKey)
        try await deleteConfirmingAbsence(
            "logical switch \(name)",
            delete: { try await ovnManager.deleteLogicalSwitch(named: name) },
            exists: { try await ovnManager.getLogicalSwitch(named: name) != nil })
    }

    /// Move the router's switch port and write `record` to its own switch, in one
    /// transaction. The port row stays the same, so OVN sees it change switches
    /// instead of a removal and a new port.
    private func movePort(
        of router: DesiredRouter, from: String, to: String, record: UplinkMoveRecord
    ) async throws {
        guard let ovnManager,
            let port = try await ovnManager.getLogicalSwitchPort(named: router.externalSwitchRouterPortName)?
                .uuid
        else { throw NetworkError.ovnError("OVN has no port that connects \(router.name) to its uplink") }
        let reference = SwiftOVN.JSONValue.array([.string("uuid"), .string(port)])
        func named(_ name: String) -> OVSDBCondition {
            OVSDBCondition(column: "name", function: "==", value: .string(name))
        }
        func require(_ name: String, _ extra: [OVSDBCondition] = []) -> OVSDBOperation {
            .wait(
                OVNTable.logicalSwitch, where: [named(name)] + extra, columns: ["name"],
                rows: [["name": .string(name)]], timeout: 0)
        }
        let operations: [OVSDBOperation] = [
            require(from, [OVSDBCondition(column: "ports", function: "includes", value: reference)]),
            require(to),
            .mutate(
                OVNTable.logicalSwitch, where: [named(from)],
                mutations: [OVSDBMutation(column: "ports", mutator: "delete", value: reference)]),
            .mutate(
                OVNTable.logicalSwitch, where: [named(to)],
                mutations: [OVSDBMutation(column: "ports", mutator: "insert", value: reference)]),
            .mutate(
                OVNTable.logicalSwitch, where: [named(OVNNaming.externalSwitchName(routerKey: router.routerKey))],
                mutations: [
                    OVSDBColumnTransactions.removeMapEntries(
                        keys: UplinkMoveRecord.externalIDKeys, column: "external_ids")
                ] + OVSDBColumnTransactions.upsertMapEntries(record.externalIDs, column: "external_ids")),
        ]
        // `OVNManager` can't run several operations as one transaction, so this
        // takes a connection of its own. The topology fence covers it too.
        let connection = OVSDBConnection(
            endpoint: try northboundEndpoint(), leaderOnlyDatabase: OVNDatabase.northbound, logger: logger)
        do {
            try await connection.connect()
            _ = try await connection.transact(in: OVNDatabase.northbound, operations: operations)
        } catch {
            try? await connection.disconnect()
            throw error
        }
        try? await connection.disconnect()
    }

    private func uplinkPath(or path: (any UplinkPath)?) async throws -> any UplinkPath {
        if let path { return path }
        try await ensureSouthboundConnection()
        guard let ovnManager, let ovnSouthboundManager else {
            throw NetworkError.notConnected("OVN databases are not connected")
        }
        return OVNUplinkPath(northbound: ovnManager, southbound: ovnSouthboundManager)
    }
}

extension ReconcileStepFailure {
    fileprivate func affects(_ router: DesiredRouter, in networks: [DesiredNetworkState]) -> Bool {
        guard let affectedNetworkIds else { return true }
        return networks.contains {
            OVNNaming.routerName(routerKey: $0.routerKey) == router.name
                && affectedNetworkIds.contains(validatedProtocolUUID($0.networkID))
        }
    }
}
#endif
