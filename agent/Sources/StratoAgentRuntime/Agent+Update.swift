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
        var willSetUpHost: (@Sendable () async -> Bool)?
        if hostSetupPermission != nil, HostSetupInstaller.canChangeThisHost {
            isHostSetupAhead = true
            willSetUpHost = { [weak self] in await self?.beginHostSetup(for: update) ?? false }
        }
        return AgentUpdater(
            logger: logger, download: makeUpdateArtifactDownload(), hostCheck: .forThisProcess(),
            rollback: await .forThisProcess(
                targetVersion: update.targetVersion, previousVersion: BuildInfo.version,
                assignedAtMs: update.optionalAssignedAtMs,
                controlPlane: AgentControlPlaneAccess(
                    httpBase: controlPlaneHTTPBase, agentName: initialAgentID, spiffe: configuration.spiffeConfig),
                vmStoragePath: configuration.vmStoragePath),
            willSetUpHost: willSetUpHost)
    }

    /// Takes the permission from a sync as it arrives. The update holds up the
    /// syncs behind it, and its download can take long enough for an operator to
    /// turn automatic updates off.
    func noteHostSetupPermission(in envelope: MessageEnvelope) {
        guard isHostSetupAhead, envelope.type == .desiredState,
            let message = try? envelope.decode(as: DesiredStateMessage.self)
        else { return }
        hostSetupPermission = message.optionalHostSetupPermission
    }

    /// - Returns: Whether the update may still change this host.
    func beginHostSetup(for update: DesiredAgentUpdate) async -> Bool {
        isHostSetupAhead = false
        guard let hostSetupPermission, hostSetupPermission.assignedAtMs == update.assignedAtMs else {
            logger.notice("This host stays as it is, because automatic changes were turned off during the update")
            return false
        }
        autoUpdateStatus = Self.settingUpHost(for: update.targetVersion, assignedAtMs: update.optionalAssignedAtMs)
        await sendObservedStateReport()
        return true
    }

    private static func settingUpHost(for version: String, assignedAtMs: Int64?) -> ObservedAgentUpdateStatus {
        ObservedAgentUpdateStatus(
            targetVersion: version, disposition: ObservedAgentUpdateStatus.dispositionSettingUpHost,
            reason: "\(version) is making changes on this host first", assignedAtMs: assignedAtMs)
    }

    /// Makes what is left of the changes to this host that nobody notices, once
    /// the control plane lets it (#2134). The version before this one makes them
    /// during the update, if it knows how and may.
    func handleHostSetupPermission(_ permission: HostSetupPermission?, desiredUpdate: DesiredAgentUpdate?) {
        hostSetupPermission = permission
        isHostSetupTurn = permission != nil && desiredUpdate == nil
        isHostSetupAhead = false
        // Whoever withdrew it has seen why it failed.
        if !isHostSetupTurn, hostSetupTask == nil { hostSetupStatus = nil }
        startHostSetupTurn()
    }

    /// Does nothing until this agent has looked at its host.
    func startHostSetupTurn() {
        guard isHostSetupTurn, let permission = hostSetupPermission, hostSetupTask == nil,
            !updateRestartPending, !shutdownRequested,
            hostSetupAttempt.map({ $0 < permission.assignedAtMs }) ?? true,
            let hostSetup, !hostSetup.automaticChanges.isEmpty
        else { return }
        hostSetupAttempt = permission.assignedAtMs
        hostSetupStatus = Self.settingUpHost(for: BuildInfo.version, assignedAtMs: permission.assignedAtMs)
        // On its own, because downloads can take minutes and VMs go on meanwhile.
        hostSetupTask = Task { await self.setUpHost(assignedAtMs: permission.assignedAtMs) }
    }

    private func setUpHost(assignedAtMs: Int64) async {
        await sendObservedStateReport()
        var failure: String?
        do {
            _ = try await makeHostChanges(logger)
        } catch {
            failure = "\(error)"
        }
        hostSetup = await inspectHostSetup()
        // Its turn would never end otherwise.
        if failure == nil, let left = hostSetup?.automaticChanges, !left.isEmpty {
            failure = "it still lacks this afterwards: " + left.map(\.summary).joined(separator: " ")
        }
        hostSetupStatus = failure.map {
            ObservedAgentUpdateStatus(
                targetVersion: BuildInfo.version, disposition: ObservedAgentUpdateStatus.dispositionFailed,
                reason: "couldn't set this host up: \($0)", assignedAtMs: assignedAtMs)
        }
        if let failure { logger.error("Setting this host up failed", metadata: ["error": .string(failure)]) }
        hostSetupTask = nil
        await sendHeartbeat()
        await sendObservedStateReport()
    }
}

/// Finds out what an update would do to this host, before anybody starts it (#2136).
extension Agent {
    /// - Parameter updater: Replaced by tests.
    func handlePreviewedAgentUpdate(_ update: DesiredAgentUpdate?, updater: AgentUpdater? = nil) {
        guard let update else {
            // The control plane has the answer, or stopped waiting for it.
            if updatePreviewTask == nil { updatePreview = nil }
            return
        }
        guard updatePreviewTask == nil, !updateRestartPending, !shutdownRequested,
            updatePreviewAttempt.map({ $0 < update.assignedAtMs }) ?? true
        else { return }
        updatePreviewAttempt = update.assignedAtMs
        updatePreview = nil
        let updater =
            updater
            ?? AgentUpdater(logger: logger, download: makeUpdateArtifactDownload(), hostCheck: .forThisProcess())
        // On its own, because the download can take minutes and VMs go on meanwhile.
        updatePreviewTask = Task { await self.previewUpdate(update, with: updater) }
    }

    private func previewUpdate(_ update: DesiredAgentUpdate, with updater: AgentUpdater) async {
        // A host in the middle of a change says little about what is left to do.
        await hostSetupTask?.value
        var preview = AgentUpdatePreview(targetVersion: update.targetVersion, requestedAtMs: update.assignedAtMs)
        do {
            let result = try await updater.preview(
                artifactURL: update.artifactURL, sha256: update.sha256, artifactKind: update.artifactKind,
                tarballMember: update.optionalTarballMember)
            preview.obstacles = result.obstacles
            if let hostSetup = result.hostSetup { preview.hostSetup = hostSetup }
        } catch {
            preview.failure = "\(error)"
            logger.warning(
                "Could not find out what an agent update would change on this host",
                metadata: ["targetVersion": .string(update.targetVersion), "error": .string("\(error)")])
        }
        updatePreview = preview
        updatePreviewTask = nil
        await sendHeartbeat()
    }
}
