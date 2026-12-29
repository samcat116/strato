import Foundation
import Logging
import StratoAgentCore
import StratoAgentSPIFFE
import StratoShared

/// Owns this agent's part in the update that installed it (#2132).
extension Agent {
    /// Tells the guard that this version got through its config and its saved
    /// state, or finds out that this is the previous version again.
    func joinAgentUpdate() {
        var participant = AgentUpdateParticipant(vmStoragePath: configuration.vmStoragePath, logger: logger)
        participant.recordStart()
        updateParticipant = participant
        guard let failure = participant.failure else { return }
        logger.error(
            "The last agent update didn't work",
            metadata: ["targetVersion": .string(failure.targetVersion), "reason": .string(failure.reason)])
        // Only somebody who assigns the update again makes this agent try it again.
        attemptedAutoUpdateArtifacts[failure.artifactSHA256.lowercased()] = failure.assignedAtMs ?? 0
        autoUpdateStatus = ObservedAgentUpdateStatus(
            targetVersion: failure.targetVersion, disposition: ObservedAgentUpdateStatus.dispositionFailed,
            reason: failure.reason, assignedAtMs: failure.assignedAtMs)
    }

    /// What the control plane thinks of this version. One from before this
    /// message says nothing, and the guard then lets time decide.
    func handleAgentUpdateReview(_ review: AgentUpdateReview?) {
        switch review?.verdict {
        case .keep: updateParticipant?.accept()
        case .goBack:
            updateParticipant?.refuse(reason: "failed its health check: \(review?.reason ?? "no reason given")")
        case .pending, .unspecified, .UNRECOGNIZED, nil: break
        }
    }

    /// Why another update has to wait for the last one, if it does.
    func reasonToWaitForLastUpdate() -> String? {
        // Whoever wants another version instead of this one doesn't want the
        // previous one back either.
        updateParticipant?.accept()
        return updateParticipant?.reasonToWait()
    }

    /// The updater of an ordinary update: checks the host for the new version,
    /// and can undo the update if systemd runs this agent.
    func makeAgentUpdater(for update: DesiredAgentUpdate) async -> AgentUpdater {
        AgentUpdater(
            logger: logger, download: makeUpdateArtifactDownload(), hostCheck: .forThisProcess(),
            rollback: await .forThisProcess(
                targetVersion: update.targetVersion, previousVersion: BuildInfo.version,
                assignedAtMs: update.optionalAssignedAtMs,
                controlPlane: AgentControlPlaneAccess(
                    httpBase: controlPlaneHTTPBase, agentName: initialAgentID, spiffe: configuration.spiffeConfig),
                vmStoragePath: configuration.vmStoragePath))
    }
}
