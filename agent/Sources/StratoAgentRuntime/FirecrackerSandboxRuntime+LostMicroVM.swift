import Foundation
import Logging
import StratoAgentCore
import StratoShared

#if os(Linux)
import SwiftFirecracker

/// Owns sandboxes whose Firecracker process is gone (STR-474): a crash, an OOM
/// kill, or a host reboot. Their memory is lost and their disk is not, so they
/// are stopped sandboxes, and starting one boots a new microVM from that disk,
/// like a machine after a power cut.
///
/// Nothing here runs until the process is proven gone. An API socket that does
/// not answer is not proof, and two microVMs on one disk would destroy it.
extension FirecrackerSandboxRuntime {
    /// Where a sandbox's disk and config drive are, as the host sees them.
    struct SandboxDiskLocation {
        let rootfsPath: String
        let configPath: String
        /// The uid a jailed sandbox's files belong to.
        let owner: UInt32?
    }

    func keptDisk(sandboxId: String, jailed: Bool) -> SandboxKeptDisk {
        SandboxKeptDisk(
            baseDirectory: jailed ? jailerConfig.chrootBaseDir : sandboxStoragePath, sandboxId: sandboxId)
    }

    func removeKeptDisks(sandboxId: String) throws {
        for jailed in [true, false] {
            try keptDisk(sandboxId: sandboxId, jailed: jailed).remove()
        }
    }

    // MARK: - Proof

    /// Whether this sandbox needs `rebuildSandbox` before it can boot.
    func hasLostMicroVM(sandboxId: String) async -> Bool {
        guard let managed = sandboxes[sandboxId] else { return false }
        if !managed.processConfirmedGone, (try? await managed.manager.getInstanceInfo()) != nil { return false }
        return await confirmMicroVMLost(sandboxId: sandboxId)
    }

    /// The part of `hasLostMicroVM` after the API socket failed to answer.
    func confirmMicroVMLost(sandboxId: String) async -> Bool {
        // A checkpoint, restore or suspension replaces the process on purpose.
        guard let managed = sandboxes[sandboxId], !checkpointing.contains(sandboxId),
            !suspending.contains(sandboxId),
            (try? mayBootFromOwnDisk(sandboxId: sandboxId)) == true
        else { return false }
        if managed.processConfirmedGone { return true }
        guard await isProcessGone(sandboxId: sandboxId, managed: managed),
            let disk = try? bootableDisk(of: managed, sandboxId), disk != nil,
            !checkpointing.contains(sandboxId), !suspending.contains(sandboxId)
        else { return false }
        sandboxes[sandboxId]?.processConfirmedGone = true
        logger.warning(
            "Sandbox has no Firecracker process any more; it will boot from its own disk when started",
            metadata: ["strato.sandbox.id": .string(sandboxId)])
        return true
    }

    /// Whether no process of this sandbox is left, for the microVM `managed`
    /// describes. False when it can't be told.
    func isProcessGone(sandboxId: String, managed: Managed) async -> Bool {
        guard
            (try? await confirmNoSandboxProcessBeforeReportingGone(sandboxId, jailUID: managed.jail?.uid)) != nil
        else { return false }
        return sandboxes[sandboxId]?.manager === managed.manager
    }

    /// A suspended sandbox comes back from its checkpoint, not from its disk,
    /// and one that was interrupted on the way in or out keeps its own recovery.
    /// Once it has resumed, its disk is newer than the checkpoint.
    private func mayBootFromOwnDisk(sandboxId: String) throws -> Bool {
        guard let record = try loadSuspensionRecord(sandboxId: sandboxId) else { return true }
        return record.phase == .resumed && record.guestFence?.blocksWorkloadAdmission != true
    }

    /// The disk a new microVM would boot from: the one an earlier rebuild kept,
    /// or the sandbox's own. Nil when there is none, or when the sandbox was
    /// made under the other `sandbox_jailer_mode`.
    ///
    /// Nil lets the sandbox be created again from its image, which deletes its
    /// files, so a disk that could not be inspected throws instead.
    private func bootableDisk(of managed: Managed, _ sandboxId: String) throws -> SandboxDiskLocation? {
        guard (managed.jail != nil) == jailNewSandboxes else { return nil }
        return try bootableDisk(
            sandboxId: sandboxId,
            own: SandboxDiskLocation(
                rootfsPath: managed.rootfsPath, configPath: managed.configPath, owner: managed.jail?.uid))
    }

    private func bootableDisk(sandboxId: String, own: SandboxDiskLocation) throws -> SandboxDiskLocation? {
        let kept = keptDisk(sandboxId: sandboxId, jailed: own.owner != nil)
        let disk =
            try kept.isComplete
            ? SandboxDiskLocation(rootfsPath: kept.rootfsPath, configPath: kept.configPath, owner: own.owner) : own
        guard try SandboxKeptDisk.isFile(disk.rootfsPath, ownedBy: disk.owner),
            try SandboxKeptDisk.isFile(disk.configPath, ownedBy: disk.owner)
        else { return nil }
        // Failing to read the config drive proves nothing; what it says does.
        let config = try Data(contentsOf: URL(fileURLWithPath: disk.configPath))
        guard (try? SandboxConfigDrive.decode(fromBlockImage: config))?.sandboxId == sandboxId else { return nil }
        return disk
    }

    // MARK: - Rebuild

    /// Give a sandbox whose process is gone a new microVM on the disk it has,
    /// not started yet. A failure keeps the disk, so the next start tries again.
    func rebuildSandbox(sandboxId: String, networkAttachments: [ResolvedNetworkAttachment]) async throws {
        if let jailerBlockedReason {
            throw SandboxRuntimeError.jailerRequiredUnavailable(jailerBlockedReason)
        }
        guard await hasLostMicroVM(sandboxId: sandboxId), let managed = sandboxes[sandboxId] else {
            throw SandboxRuntimeError.jailSetupFailed(
                "sandbox \(sandboxId) can't get a new microVM: its old one isn't proven gone")
        }
        try BurstableRuntimeGate.requireSupport(
            resourceClass: managed.spec.optionalResourceClass, enforcement: burstableEnforcement)
        if managed.spec.resourceClass.policy.kind == .burstable {
            try BurstableCgroupEnforcement.requireDelegatedControllers()
        }
        guard !suspending.contains(sandboxId), checkpointing.insert(sandboxId).inserted else {
            throw SandboxRuntimeError.checkpointInProgress(sandboxId)
        }
        defer { checkpointing.remove(sandboxId) }

        // Everything that can be refused without touching the sandbox.
        let guestImage = try SandboxGuestImage.resolve(atDirectory: guestImagePath)
        guard let disk = try bootableDisk(of: managed, sandboxId) else {
            throw SandboxRuntimeError.jailSetupFailed("sandbox \(sandboxId) has no usable disk left to boot from")
        }
        let configData = try rebuiltConfigDrive(
            from: disk.configPath, network: try guestNetwork(attachments: networkAttachments))
        logger.info(
            "Building a new microVM on the sandbox's own disk", metadata: ["strato.sandbox.id": .string(sandboxId)])

        let kept = keptDisk(sandboxId: sandboxId, jailed: managed.jail != nil)
        try kept.keep(rootfs: disk.rootfsPath, config: disk.configPath, owner: disk.owner)

        await closeExecSessions(sandboxId: sandboxId, reason: "sandbox restarted")
        // The new guest numbers its log records from the start again.
        await stopLogFollow(sandboxId: sandboxId, retire: true)
        await closeIdentityChannel(sandboxId: sandboxId, guestIsLive: false)
        do {
            try await client.destroyVM(vmId: sandboxId)
        } catch FirecrackerError.vmNotFound {
            // Adopted without a process, or left so by an earlier attempt.
        }
        if let plan = managed.jail {
            await removeJailArtifacts(plan, removingNetns: false)
        } else {
            for path in [managed.rootfsPath, managed.configPath, managed.vsockUdsPath] {
                try removeItemIfPresent(atPath: path)
            }
        }

        let vm = try await provisionColdMicroVM(
            vmId: sandboxId, spec: managed.spec, rootfs: .existingDisk(kept.rootfsPath), configData: configData,
            guestImage: guestImage, networkAttachments: networkAttachments)
        sandboxes[sandboxId] = Managed(
            spec: managed.spec, rootfsPath: vm.rootfsPath, configPath: vm.configPath, vsockUdsPath: vm.vsockUdsPath,
            identityNonce: managed.identityNonce, jail: vm.jail, registryCredential: managed.registryCredential,
            networkAttachments: networkAttachments, manager: vm.manager, lastExitCode: nil,
            execSweepEpoch: sandboxes[sandboxId]?.execSweepEpoch ?? managed.execSweepEpoch)
        dropKeptDisk(sandboxId: sandboxId)
    }

    /// The sandbox's own config drive with the network it has now. The nonce
    /// stays, because the sandbox's checkpoints carry it and are restored in
    /// place by it. No guest that could answer with it is left.
    private func rebuiltConfigDrive(
        from path: String, network: SandboxConfigDrive.NetworkConfig?
    ) throws -> Data {
        let image = try Data(contentsOf: URL(fileURLWithPath: path))
        let old = try SandboxConfigDrive.decode(fromBlockImage: image)
        return try SandboxConfigDrive(
            sandboxId: old.sandboxId, identityNonce: old.identityNonce, rootfs: old.rootfs, vsockPort: old.vsockPort,
            imageConfig: old.imageConfig, overrides: old.overrides, hostname: old.hostname, network: network
        ).blockImage(minimumBytes: max(image.count, SandboxConfigDrive.standardBlockImageBytes))
    }

    /// For a sandbox that has a microVM again. A leftover link only holds disk
    /// space back later, so it is not worth failing over.
    func dropKeptDisk(sandboxId: String) {
        do {
            try removeKeptDisks(sandboxId: sandboxId)
        } catch {
            logger.warning(
                "Could not remove the link that kept a sandbox's disk",
                metadata: ["strato.sandbox.id": .string(sandboxId), "error": .string(error.localizedDescription)])
        }
    }

    // MARK: - Adoption

    /// Whether a microVM found at adoption may be one that an earlier agent was
    /// still building when it stopped. Its process answers from the moment it
    /// is spawned, before it has a kernel or drives, and the kept disk is only
    /// let go once it has them. It never ran, so replacing it loses nothing.
    func isUnfinishedRebuild(sandboxId: String, state: InstanceState, jailed: Bool) throws -> Bool {
        guard state == .notStarted, try mayBootFromOwnDisk(sandboxId: sandboxId) else { return false }
        return try keptDisk(sandboxId: sandboxId, jailed: jailed).isComplete
    }

    /// Manage a sandbox whose process did not survive to this agent life, as
    /// after a host reboot, so that starting it boots it from its own disk. Nil
    /// when there is no disk to do that with, or a checkpoint comes first.
    func adoptSandboxWithoutProcess(
        sandboxId: String, spec: SandboxSpec, jailUID: UInt32?, confirmGone: () async throws -> Void
    ) async throws -> SandboxStatus? {
        guard try mayBootFromOwnDisk(sandboxId: sandboxId) else { return nil }
        var plan: SandboxJailPlan?
        let own: SandboxDiskLocation
        let vsockUdsPath: String
        if jailNewSandboxes {
            guard let jailUID, jailUIDs.uid(for: sandboxId) == jailUID else { return nil }
            let jail = try jailPlan(for: sandboxId, recordedUID: jailUID)
            plan = jail
            own = SandboxDiskLocation(
                rootfsPath: jail.hostPath(forInJail: SandboxJailPlan.rootfsPathInJail),
                configPath: jail.hostPath(forInJail: SandboxJailPlan.configPathInJail), owner: jailUID)
            vsockUdsPath = jail.vsockUDSHostPath
        } else {
            let directory = sandboxDirectory(sandboxId)
            own = SandboxDiskLocation(
                rootfsPath: directory + "/rootfs.ext4", configPath: directory + "/config.img", owner: nil)
            vsockUdsPath = vsockUDSPath(sandboxId)
        }
        guard let disk = try bootableDisk(sandboxId: sandboxId, own: own) else { return nil }
        try await confirmGone()

        let options = try plan.map {
            try makeJailerOptions(
                plan: $0, guestMemoryBytes: spec.memoryBytes, resourceClass: spec.optionalResourceClass)
        }
        sandboxes[sandboxId] = Managed(
            spec: spec, rootfsPath: own.rootfsPath, configPath: own.configPath, vsockUdsPath: vsockUdsPath,
            identityNonce: try recoverIdentityNonce(configPath: disk.configPath, expectedSandboxId: sandboxId),
            jail: plan, manager: await client.disconnectedManager(vmId: sandboxId, jail: options), lastExitCode: nil,
            processConfirmedGone: true)
        logger.warning(
            "Orphaned sandbox has no Firecracker process; it will boot from its own disk when started",
            metadata: ["strato.sandbox.id": .string(sandboxId)])
        return .stopped
    }
}

#endif
