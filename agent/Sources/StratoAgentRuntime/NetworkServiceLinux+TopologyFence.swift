import Foundation
import Logging
import StratoAgentCore
import StratoShared

#if os(Linux)
import SwiftOVN
#endif

// MARK: - Topology writer fencing (STR-378)
//
// A site's shared northbound database must have one effective topology writer
// across a change of network controller, including work the previous
// controller already had in flight. The control plane gives each controller
// tenure a larger epoch (`DesiredStateMessage.network_controller_epoch`); the
// fence is enforced by ovsdb-server, not by the agents agreeing:
//
// 1. Admission. Before writing topology, the controller claims its epoch in
//    `NB_Global.external_ids` with a compare-and-swap that never lowers a
//    stored value. Finding a larger epoch means a successor has taken over:
//    the agent writes no topology and reports its networks blocked. The claim
//    also records the controller's site, and a database that another site has
//    recorded is not claimed at all: epochs are drawn from one sequence for
//    every site, so on their own they would let the controller of one site
//    outrank that of another and tear its topology down. A host that was moved
//    between sites and still points at the old site's database is that case.
// 2. Fencing. Every topology write in the pass carries a `wait` on that same
//    key holding exactly this epoch, in the same transaction. When a successor
//    claims a larger epoch mid-pass, the old controller's remaining writes and
//    deletions are rejected atomically, whatever desired state it computed
//    them from.
//
// What each failure looks like:
//
// - The old controller was paused, partitioned from the control plane, or
//   still finishing a pass: once the successor claims, everything it sends is
//   rejected (`OVNManagerError.writeFenced`), and its later passes are refused
//   at admission until a sync tells it it is no longer the controller.
// - It restarts: it starts with no epoch, takes the one from its first sync,
//   and admission refuses it if that sync is older than the successor's claim.
// - It reconnects to the NB after an outage: same as resuming, because the
//   fence is checked by the server at commit time, not cached by the client.
// - The successor cannot claim (NB unreachable, NB_Global contended): it
//   writes no topology and reports its networks failed. Nothing is written by
//   two controllers in that window: the old one keeps the database until the
//   claim lands, the new one is visibly unavailable until then.
//
// Per-host work keeps its own ownership model and is never fenced: chassis
// service ports, resolvers, and this host's port-group memberships run outside
// the fence, as does binding this host's own VM ports.

/// What makes an agent a site's network controller for one pass: which site it
/// is, and how it ranks among that site's controllers.
struct NetworkControllerTenure: Sendable, Equatable {
    let epoch: UInt64
    /// Nil from a control plane that doesn't name it. The database's site is
    /// then neither checked nor changed.
    var siteID: UUID?
    /// A site without agents, whose database this controller may take over.
    var vacatedSiteID: UUID?
}

extension NetworkControllerTenure {
    /// Nil when `message` doesn't make its receiver a network controller.
    init?(_ message: DesiredStateMessage) {
        guard let epoch = message.optionalNetworkControllerEpoch else { return nil }
        self.init(
            epoch: epoch,
            siteID: message.optionalNetworkSiteID.map(validatedProtocolUUID),
            vacatedSiteID: message.optionalVacatedNetworkSiteID.map(validatedProtocolUUID))
    }
}

/// What a northbound database's `external_ids` say about its topology writer.
struct NorthboundOwner: Equatable {
    let epoch: UInt64?
    let siteID: UUID?

    enum Claim: Equatable {
        case alreadyHeld
        case claim
        case superseded(by: UInt64)
        case otherSite(UUID)
    }

    init(externalIDs: [String: String]) {
        epoch = externalIDs[NetworkServiceLinux.topologyEpochKey].flatMap { UInt64($0) }
        siteID = externalIDs[NetworkServiceLinux.topologySiteKey].flatMap { UUID(uuidString: $0) }
    }

    func claim(by tenure: NetworkControllerTenure) -> Claim {
        if let site = tenure.siteID, let siteID, siteID != site, siteID != tenure.vacatedSiteID {
            return .otherSite(siteID)
        }
        // Also for a vacated site: a host that has joined it since has the
        // larger epoch.
        if let epoch, epoch > tenure.epoch { return .superseded(by: epoch) }
        return epoch == tenure.epoch && (tenure.siteID == nil || siteID == tenure.siteID) ? .alreadyHeld : .claim
    }
}

extension NetworkServiceLinux {
    /// The `NB_Global.external_ids` key holding the site that the database
    /// belongs to.
    static let topologySiteKey = "strato:site-id"

    /// The `NB_Global.external_ids` key holding the epoch of the controller
    /// that last claimed the database.
    static let topologyEpochKey = "strato:network-controller-epoch"

    /// The outcome of claiming topology authorship for one pass.
    enum TopologyWriterAdmission: Equatable {
        /// No epoch was given (a control plane that predates fencing), so the
        /// pass writes unfenced, as before.
        case unfenced
        /// This agent holds `epoch` in the NB; its writes carry the fence.
        case fenced(epoch: UInt64)
        /// This agent may not write topology this pass.
        case refused(ReconcileStepFailure)
    }

    /// Claim the shared NB for `tenure` before writing any topology.
    func admitTopologyWriter(_ tenure: NetworkControllerTenure?) async -> TopologyWriterAdmission {
        guard let tenure else { return .unfenced }
        #if os(Linux)
        let epoch = tenure.epoch
        do {
            switch try await claimNorthbound(for: tenure) {
            case .alreadyHeld, .claim:
                return .fenced(epoch: epoch)
            case .superseded(let newer):
                logger.warning(
                    "A newer network controller holds the OVN topology; writing none",
                    metadata: ["epoch": .stringConvertible(epoch), "heldEpoch": .stringConvertible(newer)])
                return .refused(
                    ReconcileStepFailure(
                        message:
                            "OVN topology is held by a newer network controller (epoch \(newer) > \(epoch)); "
                            + "this agent's topology writes are fenced until the control plane hands it a newer epoch",
                        classification: .blocked))
            case .otherSite(let site):
                logger.error(
                    "The configured OVN northbound database belongs to another site; writing no topology to it",
                    metadata: ["endpoint": .string(ovnNBConnection), "site": .string(site.uuidString)])
                return .refused(
                    ReconcileStepFailure(
                        message:
                            "The OVN northbound database at \(ovnNBConnection) belongs to another site "
                            + "(\(site.uuidString)). Set ovn_northbound and ovn_remote in this host's agent "
                            + "configuration to this site's OVN databases, then restart the agent.",
                        classification: .blocked))
            }
        } catch {
            logger.error(
                "Could not claim OVN topology authorship; writing no topology this pass",
                metadata: ["epoch": .stringConvertible(epoch), "error": .string(error.localizedDescription)])
            return .refused(
                ReconcileStepFailure(
                    message: "Could not claim network controller epoch \(epoch): \(error.localizedDescription)",
                    classification: .transient))
        }
        #else
        return .unfenced
        #endif
    }

    #if os(Linux)
    /// The site that has recorded the configured northbound database as its
    /// own. Nil when none has, or when the database can't be read.
    func networkDatabaseSite() async -> UUID? {
        guard isConnected, let global = try? await ovnManager?.getNBGlobal() else { return nil }
        return NorthboundOwner(externalIDs: global.external_ids ?? [:]).siteID
    }

    /// Record `tenure` in the database if it may be claimed. The epoch and the
    /// site change together, and only if nothing else has changed the map since
    /// the claim was judged. Returns that judgement.
    private func claimNorthbound(for tenure: NetworkControllerTenure) async throws -> NorthboundOwner.Claim {
        guard let ovnManager else { throw NetworkError.notConnected("OVN manager not connected") }
        var entries = [Self.topologyEpochKey: String(tenure.epoch)]
        if let site = tenure.siteID { entries[Self.topologySiteKey] = site.uuidString }

        var lastError: (any Error)?
        for _ in 0..<5 {
            let global = try await ovnManager.getNBGlobal()
            let externalIDs = global?.external_ids ?? [:]
            let owner = NorthboundOwner(externalIDs: externalIDs)
            let claim = owner.claim(by: tenure)
            guard claim == .claim else { return claim }

            let operations: [OVSDBOperation] =
                global == nil
                ? [
                    .wait(OVNTable.nbGlobal, where: [], columns: ["_uuid"], rows: [], until: "==", timeout: 0),
                    .insert(into: OVNTable.nbGlobal, row: ["external_ids": Self.ovsdbMap(entries)]),
                ]
                : [
                    // `NB_Global` has at most one row.
                    .wait(
                        OVNTable.nbGlobal, where: [], columns: ["external_ids"],
                        rows: [["external_ids": Self.ovsdbMap(externalIDs)]], until: "==", timeout: 0),
                    .mutate(
                        OVNTable.nbGlobal, where: [],
                        mutations: OVSDBColumnTransactions.upsertMapEntries(entries, column: "external_ids")),
                ]
            do {
                try await transactNorthbound(operations)
            } catch {
                lastError = error
                continue
            }
            logger.notice(
                "Claimed OVN topology authorship for this network controller tenure",
                metadata: [
                    "epoch": .stringConvertible(tenure.epoch),
                    "previousEpoch": .string(owner.epoch.map(String.init) ?? "none"),
                    "site": .string(tenure.siteID?.uuidString ?? "none"),
                    "previousSite": .string(owner.siteID?.uuidString ?? "none"),
                ])
            return .claim
        }
        throw lastError ?? NetworkError.ovnError("NB_Global kept changing")
    }

    private static func ovsdbMap(_ entries: [String: String]) -> SwiftOVN.JSONValue {
        .array([.string("map"), .array(entries.map { .array([.string($0), .string($1)]) })])
    }

    /// Run several northbound operations as one transaction, which `OVNManager`
    /// has no call for, on a connection of its own. A topology fence around the
    /// call covers it too.
    func transactNorthbound(_ operations: [OVSDBOperation]) async throws {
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
    #endif

    /// Run `body` with every northbound write it makes fenced to `epoch`
    /// (unfenced when `epoch` is nil).
    func withTopologyFence<R>(_ epoch: UInt64?, _ body: () async throws -> R) async rethrows -> R {
        #if os(Linux)
        if let epoch, let ovnManager {
            return try await ovnManager.writerEpochFence(epoch, key: Self.topologyEpochKey).run(body)
        }
        #endif
        return try await body()
    }
}
