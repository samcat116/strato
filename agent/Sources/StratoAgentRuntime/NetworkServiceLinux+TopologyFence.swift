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
//    the agent writes no topology and reports its networks blocked.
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

extension NetworkServiceLinux {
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

    /// Claim `epoch` in the shared NB before writing any topology.
    func admitTopologyWriter(epoch: UInt64?) async -> TopologyWriterAdmission {
        guard let epoch else { return .unfenced }
        #if os(Linux)
        guard let ovnManager else {
            return .refused(
                ReconcileStepFailure(
                    message: "OVN manager not connected; cannot claim network controller epoch \(epoch)",
                    classification: .transient))
        }
        do {
            switch try await ovnManager.claimWriterEpoch(epoch, key: Self.topologyEpochKey) {
            case .alreadyHeld:
                return .fenced(epoch: epoch)
            case .claimed(let previous):
                logger.notice(
                    "Claimed OVN topology authorship for this network controller tenure",
                    metadata: [
                        "epoch": .stringConvertible(epoch),
                        "previousEpoch": .string(previous.map(String.init) ?? "none"),
                    ])
                return .fenced(epoch: epoch)
            case .superseded(let newer):
                logger.warning(
                    "A newer network controller holds the OVN topology; writing none",
                    metadata: ["epoch": .stringConvertible(epoch), "heldEpoch": .stringConvertible(newer)])
                return .refused(
                    ReconcileStepFailure(
                        message:
                            "OVN topology is held by a newer network controller (epoch \(newer) > \(epoch)); "
                            + "this agent's topology writes are fenced until the control plane hands it a newer epoch. "
                            + "If no controller holds that epoch, see \"Recovering a stuck epoch\" in "
                            + "docs/architecture/networking.md",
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
