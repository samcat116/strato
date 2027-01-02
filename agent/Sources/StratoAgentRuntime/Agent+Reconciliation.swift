import Foundation
import Logging
import NIOCore
import NIOPosix
import NIOSSL
import StratoShared
import StratoAgentCore
import StratoAgentSPIFFE

#if os(Linux)
// One shared Firecracker client backs both VMs and sandboxes (issue #421).
import SwiftFirecracker
// geteuid(): the jailer needs root, so the start-time jailer resolution
// (issue #425) checks the effective uid.
import Glibc
#endif

// MARK: - Reconciliation (issue #260)

/// Runtime side effects for the reconcile loop. VM items do the manifest
/// bookkeeping and route through the driver registry; convergence outcomes
/// are reported via `ObservedStateReport` rather than per-request replies.
/// Sandbox items route to the sandbox runtime seam (issue #417; the driver
/// itself is issue #421) with the same manifest contract.
extension Agent: ReconcileActuator {
    /// Whether the presence snapshots below account for this host at all. False
    /// while the manifest is unreadable: the maps are empty because the agent
    /// has no memory of what it was running, not because the host is idle
    /// (STR-138).
    func presenceIsComplete() async -> Bool {
        guard manifestReadFailure == nil else { return false }
        // Without the journal there is no telling which of the VMs here have
        // been handed to another host and must not be started (STR-13).
        return await liveMigrations?.journalUnreadable != true
    }

    func liveMigrationFreeze() async -> LiveMigrationFreeze { await liveMigrations?.freeze ?? .none }

    func observedPresence() async -> [String: VMPresence] {
        var presence: [String: VMPresence] = [:]
        for (vmId, entry) in managedVMs {
            guard let service = hypervisorServices[entry.hypervisorType] else { continue }
            presence[vmId] = .managed(await probedStatus(vmId: vmId, using: service))
        }
        for vmId in orphanedVMs.keys where presence[vmId] == nil {
            presence[vmId] = .orphaned
        }
        for (vmId, entry) in quarantinedWorkloads
        where entry.effectiveKind == .vm && presence[vmId] == nil {
            presence[vmId] = .quarantined
        }
        return presence
    }

    /// A managed VM's status for planning (STR-486).
    ///
    /// A probe that fails is `.unknown`, which the planner leaves alone: the
    /// VM is most likely running behind a slow daemon, and planning a boot for
    /// it would run the whole boot path against a live guest. A hypervisor
    /// that answers "no such VM" is not a failed probe, though. That is
    /// `.error`, which still plans the step that reports the VM as missing.
    private func probedStatus(vmId: String, using service: any HypervisorService) async -> VMStatus {
        do {
            let status = try await service.getVMStatus(vmId: vmId)
            if status == .unknown {
                logger.warning(
                    "VM status is unreadable; planning nothing for it until it can be read",
                    metadata: ["strato.vm.id": .string(vmId)])
            }
            return status
        } catch HypervisorServiceError.vmNotFound {
            return .error
        } catch {
            logger.warning(
                "VM status check failed; planning nothing for it until it can be read",
                metadata: ["strato.vm.id": .string(vmId), "error": .string(error.localizedDescription)])
            return .unknown
        }
    }

    /// The sizing each managed VM is running with, from the manifest entry —
    /// which is written from the spec the VM was created (or last resized)
    /// with, so it is exactly the figure a new spec must be diffed against.
    /// Orphans are omitted: an unadopted VM has no control session to resize
    /// over, and adoption is planned for it first anyway.
    func observedSizing() async -> [String: VMSizing] {
        managedVMs.mapValues {
            VMSizing(
                cpus: Int($0.spec.cpus), memoryBytes: $0.spec.memoryBytes,
                balloonTargetBytes: $0.spec.optionalBalloonTargetBytes)
        }
    }

    func observedNetworkSpecs() async -> [String: [NetworkSpec]] {
        managedVMs.mapValues { $0.spec.networks.values }
    }

    func observedFirecrackerMMDSInterfaces() async -> [String: [String]] {
        managedVMs.compactMapValues { entry in
            guard entry.hypervisorType == .firecracker else { return nil }
            if let interfaces = entry.firecrackerMMDSInterfaces { return interfaces }
            // STR-67 builds predating the exact allow-list field configured
            // every network-enabled Firecracker NIC, independent of the VM
            // kill switch. Preserve that realized policy so this upgrade can
            // reconcile a disabled VM instead of assuming it already has none.
            guard entry.firecrackerMMDSPolicyApplied == true else { return [] }
            return FirecrackerMMDSInterfacePlan.interfaceIDs(for: entry.spec.networks.values)
        }
    }

    /// What this host has already applied for each workload's edges (STR-151),
    /// read from the manifest entries — the same durable record that survives
    /// the restart the nonces exist to be safe across.
    ///
    /// Orphans are included alongside managed workloads. They are exactly the
    /// case the invariant is written for: an orphan carries a record from a
    /// previous incarnation of the agent, and omitting it would read as "no
    /// record" the moment the workload matters most.
    func observedEdgeNonces() async -> [String: AppliedEdgeNonces] {
        var nonces: [String: AppliedEdgeNonces] = [:]
        // Managed entries first, so an id somehow in both maps resolves to the
        // live one. Assigning a nil `appliedEdges` through the subscript stores
        // nothing, which is exactly the contract the planner reads: an entry
        // that has no record is *absent* from this map, never present-and-empty.
        for map in [managedVMs, managedSandboxes, orphanedVMs, orphanedSandboxes] {
            for (id, entry) in map where nonces[id] == nil {
                nonces[id] = entry.appliedEdges
            }
        }
        return nonces
    }

    /// Write the edge nonces the planner decided this item applied into its
    /// manifest entry.
    ///
    /// Cheap when nothing moved — this runs for every converged workload of
    /// every sync, and the manifest write is a whole-file atomic replace, so an
    /// unconditional `persistManifest()` here would rewrite it once per workload
    /// per sync forever. The equality check is also what bounds the one-time
    /// adoption sweep after an upgrade to a single write per workload.
    ///
    /// The same write settles any edge intent (STR-366). If it fails, the
    /// in-memory record is still right for this process and the heartbeat
    /// retries the write; the intent already on disk is what keeps a restart
    /// before that retry from replaying the edge.
    func recordAppliedEdges(_ item: ReconcileWorkItem, _ applied: AppliedEdgeNonces) async {
        guard
            updateEdgeRecord(
                item,
                { entry in
                    // Even a no-step acknowledgement may have been planned
                    // before a preceding item finished on the workload lane.
                    let merged = applied.merging(entry.appliedEdges)
                    guard entry.appliedEdges != merged || entry.pendingEdges != nil else { return false }
                    entry.appliedEdges = merged
                    entry.pendingEdges = nil
                    return true
                })
        else { return }
        if !persistManifest() {
            logger.warning(
                "Edge record not yet durable; the manifest write will be retried, and a restart before then reads any in-flight edge as applied",
                metadata: [
                    "kind": .string(item.kind.protocolValue),
                    "workloadId": .string(item.id),
                    "generation": .stringConvertible(item.generation),
                ])
        }
    }

    /// Write the edge intent ahead of a reboot or restore (STR-366). On a
    /// failed write the intent is dropped from memory too, so the heartbeat's
    /// retry cannot later persist an intent for an edge that never ran.
    func recordEdgeIntent(_ item: ReconcileWorkItem, _ intent: AppliedEdgeNonces) async -> Bool {
        let previous = edgeEntry(item)?.pendingEdges
        guard
            updateEdgeRecord(
                item,
                { entry in
                    entry.pendingEdges = intent
                    return true
                })
        else {
            // No manifest entry means no record to protect; the step itself
            // will fail against a workload this host does not manage.
            return true
        }
        if persistManifest() { return true }
        _ = updateEdgeRecord(item) { entry in
            entry.pendingEdges = previous
            return true
        }
        logger.error(
            "Not performing an edge: its intent could not be written to the workload manifest",
            metadata: [
                "kind": .string(item.kind.protocolValue),
                "workloadId": .string(item.id),
                "generation": .stringConvertible(item.generation),
            ])
        return false
    }

    private func edgeEntry(_ item: ReconcileWorkItem) -> VMManifestEntry? {
        switch item.kind {
        case .vm: return managedVMs[item.id]
        case .sandbox: return managedSandboxes[item.id]
        case .volume, .volumeSnapshot, .vmCheckpoint, .sandboxSnapshot, .unspecified, .UNRECOGNIZED: return nil
        }
    }

    /// Mutate the managed manifest entry carrying `item`'s edge record; true
    /// when `body` changed it. Bytes have no edges, and the reconciler never
    /// records any for them.
    private func updateEdgeRecord(
        _ item: ReconcileWorkItem, _ body: (inout VMManifestEntry) -> Bool
    ) -> Bool {
        switch item.kind {
        case .vm:
            guard var entry = managedVMs[item.id], body(&entry) else { return false }
            managedVMs[item.id] = entry
        case .sandbox:
            guard var entry = managedSandboxes[item.id], body(&entry) else { return false }
            managedSandboxes[item.id] = entry
        case .volume, .volumeSnapshot, .vmCheckpoint, .sandboxSnapshot, .unspecified, .UNRECOGNIZED:
            return false
        }
        return true
    }

    func adoptVM(_ item: ReconcileWorkItem) async throws -> VMStatus {
        guard let entry = orphanedVMs[item.id] else {
            // A replayed sync may race re-adoption; if the VM is already
            // managed, adoption is satisfied.
            if let managed = managedVMs[item.id],
                let service = hypervisorServices[managed.hypervisorType]
            {
                return try await service.getVMStatus(vmId: item.id)
            }
            throw HypervisorServiceError.vmNotFound(item.id)
        }
        guard let service = getHypervisorService(for: entry.hypervisorType) else {
            throw HypervisorServiceError.hypervisorNotInstalled(entry.hypervisorType.protocolValue)
        }

        // The manifest spec is what the surviving process was actually built
        // from; prefer the sync's spec only as metadata for future operations.
        let spec = item.desired?.spec ?? entry.spec
        let status: VMStatus
        do {
            status = try await StageBudget.run(
                seconds: StageBudget.adoptionSeconds,
                stage: "adopt VM \(item.id)",
                onTimeout: .abandon
            ) {
                try await service.adoptVM(vmId: item.id, spec: entry.spec)
            }
        } catch HypervisorServiceError.adoptionTargetGone(let reason) {
            // The orphan's hypervisor process is gone, so there is nothing to
            // re-attach — but its disks persist and materialization reuses an
            // existing disk, so a fresh create rebuilds the same VM in the
            // "exists, not running" state. The next sync plans any remaining
            // power-state steps from `.created`.
            logger.warning(
                "Orphaned VM has no live process; re-creating it from the manifest spec",
                metadata: ["strato.vm.id": .string(item.id), "reason": .string(reason)])
            try await reconcileCreate(item)
            return .created
        }

        // Builds before STR-67 persisted the network policy but never sent
        // Firecracker's pre-boot `/mmds/config`. A spec diff cannot identify
        // those VMMs, and the API cannot repair the allow-list after boot, so
        // replace the process once while its manifest is still orphaned. If
        // replacement fails, the next sync can adopt/recreate from that same
        // durable entry instead of mistaking a partial upgrade for convergence.
        if entry.hypervisorType == .firecracker,
            entry.firecrackerMMDSPolicyApplied != true
        {
            guard let desired = item.desired else {
                throw HypervisorServiceError.invalidConfiguration(
                    "Firecracker adoption for \(item.id) has no desired VM state")
            }
            let metadata = await metadataForHypervisorCreate(desired)
            let desiredInterfaces = FirecrackerMMDSInterfacePlan.interfaceIDs(
                for: desired.spec.networks.values,
                metadataServiceEnabled: metadata?.isServiceEnabled ?? false)
            if !desiredInterfaces.isEmpty {
                let realization = try await replaceFirecrackerMMDSPolicy(
                    item: item, desired: desired, entry: entry, service: service)
                managedVMs[item.id] = entry.with(spec: realization.spec)
                    .applyingFirecrackerMMDSPolicy(interfaces: realization.interfaces)
                orphanedVMs.removeValue(forKey: item.id)
                persistManifest()
                await sendVMLog(
                    vmId: item.id, level: .info, eventType: .operation,
                    message: "Firecracker VM recreated after upgrade to enable MMDS",
                    operation: "metadata-upgrade")
                // The replacement is configured but not started. Returning
                // `.created` makes adoptAndReplan restore desired power state.
                return .created
            }
        }

        // `with(spec:)`, not a fresh entry: re-adoption rewrites what the VM is
        // running, never the vsock CID it holds (STR-72) nor the record of what
        // has been applied to it (STR-151).
        var adoptedEntry = entry.recordingAdoption(of: spec)
        if entry.hypervisorType == .firecracker,
            entry.firecrackerMMDSPolicyApplied != true
        {
            // The only legacy path that reaches here had no configured MMDS
            // interfaces and still wants none. Record that realized empty
            // policy without projecting newer desired state onto the VMM.
            adoptedEntry = adoptedEntry.applyingFirecrackerMMDSPolicy(interfaces: [])
        }
        managedVMs[item.id] = adoptedEntry
        orphanedVMs.removeValue(forKey: item.id)
        persistManifest()

        // A surviving Firecracker process also kept its MMDS store, but an
        // older process may have no data and the agent's durable metadata copy
        // may be newer. Refresh immediately after adoption rather than waiting
        // for another desired-state sync; failure is retried by that next sync.
        if entry.hypervisorType == .firecracker {
            let interfaces =
                adoptedEntry.firecrackerMMDSInterfaces
                ?? FirecrackerMMDSInterfacePlan.interfaceIDs(for: adoptedEntry.spec.networks.values)
            await service.restoreMetadataInterfaceInventory(
                vmId: item.id, interfaces: interfaces)
            await refreshFirecrackerMetadata(vmId: item.id, using: service)
        }

        logger.info(
            "Orphaned VM re-adopted and managed again",
            metadata: [
                "strato.vm.id": .string(item.id),
                "status": .string(status.protocolValue),
            ])
        await sendVMLog(
            vmId: item.id, level: .info, eventType: .operation,
            message: "VM re-adopted after agent restart", operation: "adopt")
        return status
    }

    func observedSandboxPresence() async -> [String: SandboxPresence] {
        var presence: [String: SandboxPresence] = [:]
        for sandboxId in managedSandboxes.keys {
            guard let runtime = sandboxRuntime else {
                // Not a failed probe: there is nothing here to ask. `.error`
                // keeps the step planned that says so (STR-486).
                presence[sandboxId] = .managed(.error)
                continue
            }
            do {
                let record = try await runtime.suspensionRecord(sandboxId: sandboxId)
                if record?.requiresOriginalGuestRollback == true {
                    // The VMM may still run while its workload is frozen. Keep
                    // Start level-triggered until original-guest rollback has
                    // durably released the interrupted preparation fence.
                    presence[sandboxId] = .managed(.starting)
                } else {
                    let status = try await runtime.getSandboxStatus(sandboxId: sandboxId)
                    presence[sandboxId] = .managed(status)
                }
            } catch SandboxRuntimeError.sandboxNotFound {
                // An answer, not a failed probe: the runtime has no such
                // sandbox. Still planned, so the step that hits it reports it.
                presence[sandboxId] = .managed(.error)
            } catch {
                // The planner leaves an unread status alone (STR-486).
                logger.warning(
                    "Sandbox status check failed; planning nothing for it until it can be read",
                    metadata: [
                        "strato.sandbox.id": .string(sandboxId), "error": .string(error.localizedDescription),
                    ])
                presence[sandboxId] = .managed(.unknown)
            }
        }
        for sandboxId in orphanedSandboxes.keys where presence[sandboxId] == nil {
            presence[sandboxId] = .orphaned
        }
        for (sandboxId, entry) in quarantinedWorkloads
        where entry.effectiveKind == .sandbox && presence[sandboxId] == nil {
            presence[sandboxId] = .quarantined
        }
        return presence
    }

    func adoptSandbox(_ item: ReconcileWorkItem) async throws -> SandboxStatus {
        guard let entry = orphanedSandboxes[item.id] else {
            // A replayed sync may race re-adoption; if the sandbox is already
            // managed, adoption is satisfied.
            if managedSandboxes[item.id] != nil {
                return try await requireSandboxRuntime().getSandboxStatus(sandboxId: item.id)
            }
            throw SandboxRuntimeError.sandboxNotFound(item.id)
        }
        let runtime = try requireSandboxRuntime()
        guard let spec = entry.sandboxSpec else {
            // A sandbox-kind entry without its spec cannot be reattached; only
            // deletion can release it.
            throw SandboxRuntimeError.sandboxNotFound(item.id)
        }

        // Jailed adoption is allowed only with the durable identity this
        // process was created under. An explicitly unjailed entry has no host
        // identity to reserve and must remain usable after restart.
        let jailUID = entry.jailUID
        if entry.jailerUsed != false {
            guard let jailUID else {
                throw SandboxRuntimeError.jailIdentityUnavailable(
                    "sandbox \(item.id) has no persisted jail uid/gid assignment")
            }
            switch await runtime.reserveJailUID(jailUID, for: item.id) {
            case .reserved, .unchanged:
                break
            case .conflict(let holder):
                // Both processes may already exist under this legacy collision.
                // Keep the uid poisoned against every new create, but use the
                // manifest value to reconnect this particular existing jail.
                logger.warning(
                    "Re-adopting a legacy sandbox whose jail uid/gid is duplicated",
                    metadata: [
                        "strato.sandbox.id": .string(item.id),
                        "uid": .stringConvertible(jailUID),
                        "otherSandboxId": .string(holder),
                    ])
            case .notAssignable:
                throw SandboxRuntimeError.jailIdentityUnavailable(
                    "manifest uid/gid \(jailUID) is not a usable jail identity")
            }
        }

        let status: SandboxStatus
        do {
            status = try await StageBudget.run(
                seconds: StageBudget.adoptionSeconds,
                stage: "adopt sandbox \(item.id)",
                onTimeout: .abandon
            ) {
                try await runtime.adoptSandbox(
                    sandboxId: item.id, spec: spec, jailUID: jailUID)
            }
        } catch SandboxRuntimeError.adoptionTargetGone(let reason) {
            guard item.desiredSandbox != nil else { throw SandboxRuntimeError.sandboxNotFound(item.id) }
            guard entry.sandboxSuspension == nil, item.desiredSandbox?.hasSuspensionCheckpointID != true else {
                throw ConvergenceError.sourceNotReady(
                    "checkpoint-backed guest state cannot be replaced by an OCI create")
            }
            try await runtime.prepareJailUIDRelease(for: item.id, jailUID: jailUID)
            logger.warning(
                "Orphaned sandbox has no live process; re-creating it from the desired entry",
                metadata: ["strato.sandbox.id": .string(item.id), "reason": .string(reason)])
            try await sandboxReconcileCreate(item)
            return .stopped
        }
        var adoptedEntry = entry
        adoptedEntry.sandboxSuspension = try await runtime.suspensionRecord(sandboxId: item.id)
        managedSandboxes[item.id] = adoptedEntry
        orphanedSandboxes.removeValue(forKey: item.id)
        guard persistManifest() else {
            managedSandboxes.removeValue(forKey: item.id)
            orphanedSandboxes[item.id] = entry
            throw SandboxRuntimeError.snapshotIOFailed("could not persist adopted suspension reservations")
        }

        logger.info(
            "Orphaned sandbox re-adopted and managed again",
            metadata: [
                "strato.sandbox.id": .string(item.id),
                "status": .string(status.protocolValue),
            ])
        return status
    }

    /// Every volume whose data this host holds, with the attachment the agent
    /// durably records for it (STR-148).
    ///
    /// Presence comes from the storage backend's own durable inventory, so
    /// there is no hypervisor session to adopt and every entry is `.managed`.
    /// Attachment comes from the VM manifest entries, *not* from a live
    /// hypervisor query: a powered-off guest has no device list, and reading
    /// that silence as "detached" would plan an attach against a dead control
    /// channel on every sync.
    func observedVolumePresence() async -> [String: VolumePresence]? {
        // No storage backend is an *answer*: such a host holds no volumes, and
        // the control plane never places one on it.
        guard let storageBackends else { return [:] }
        let inventory: [String: DiskAttachment]
        do {
            inventory = try await storageBackends.inventory(
                desiredVolumes: Array(desiredVolumeStates.values))
        } catch {
            // Nil, not `[:]`. An empty inventory is authoritative to everything
            // downstream — the reconciler would plan a create for every volume
            // the control plane wants here, and the observed report's full-list
            // semantics would confirm deletions that never happened. "I cannot
            // answer" is the only honest thing to say, and it costs one sync.
            logger.error(
                "Cannot enumerate the volume store; reporting no volume inventory at all this sync",
                metadata: ["error": .string(error.localizedDescription)])
            return nil
        }

        let attachments = recordedVolumeAttachments()
        var presence: [String: VolumePresence] = [:]
        for (volumeId, disk) in inventory {
            let attachment = attachments[volumeId]
            let sizeBytes = await volumeVirtualSize(
                volumeId: volumeId, attachment: disk, vmId: attachments[volumeId]?.vmId)
            let appliedLimits: VolumeIOLimits?
            var observedRate: VolumeIOObservedRate?
            let attachedHypervisor = attachment.flatMap {
                (managedVMs[$0.vmId] ?? orphanedVMs[$0.vmId])?.hypervisorType
            }
            if let attachment, attachedHypervisor == .qemu,
                let service = getHypervisorServiceForVM(vmId: attachment.vmId)
            {
                if let volumeUUID = UUID(uuidString: volumeId) {
                    await recoverBlockPolicy(vmId: attachment.vmId, volumeId: volumeUUID)
                }
                // Read-back is the source of the applied echo. A failure stays
                // nil so the planner re-drives `.throttle`; copying desired
                // state here would recreate the false-convergence bug this
                // feature closes.
                appliedLimits = try? await service.diskIOLimits(
                    vmId: attachment.vmId, volumeId: volumeId)

                if let sample = await service.diskIOCounterSample(
                    vmId: attachment.vmId, volumeId: volumeId)
                {
                    let now = ContinuousClock.now
                    if let previous = volumeIOCounterSamples[volumeId] {
                        let elapsed = previous.sampledAt.duration(to: now).components
                        let elapsedSeconds =
                            Double(elapsed.seconds) + Double(elapsed.attoseconds) / 1e18
                        observedRate = sample.rate(
                            since: previous.sample, elapsedSeconds: elapsedSeconds)
                    }
                    volumeIOCounterSamples[volumeId] = (sample, now)
                } else {
                    // Do not average across a stopped interval or a QEMU
                    // counter reset. The next live read establishes a new
                    // baseline and intentionally reports no rate once.
                    volumeIOCounterSamples.removeValue(forKey: volumeId)
                }
            } else if attachedHypervisor != .qemu {
                // Detached, or attached to a VM whose driver cannot install
                // limits: an authoritative "nothing is throttled", unlike a
                // failed read. Reporting nil here would plan a `.throttle` that
                // such a driver always refuses, even when no limits are wanted.
                appliedLimits = VolumeIOLimits()
                volumeIOCounterSamples.removeValue(forKey: volumeId)
            } else {
                appliedLimits = nil
                volumeIOCounterSamples.removeValue(forKey: volumeId)
            }
            var restoredGeneration: Int64?
            if let desired = desiredVolumeStates[volumeId], desired.hasRestore {
                restoredGeneration = await volumeRestoredGeneration(desired)
            }
            presence[volumeId] = .managed(
                ObservedVolumeFacts(
                    attachment: disk,
                    sizeBytes: sizeBytes,
                    attachedVMId: attachment?.vmId,
                    deviceName: attachment?.deviceName,
                    ioLimits: appliedLimits,
                    ioObservedRate: observedRate,
                    restoredGeneration: restoredGeneration))
        }
        // Sizes for volumes that no longer exist would leak across a long
        // uptime; the inventory is authoritative, so prune to it.
        volumeSizes = volumeSizes.filter { inventory[$0.key] != nil }
        volumeIOCounterSamples = volumeIOCounterSamples.filter { inventory[$0.key] != nil }
        return presence
    }

    /// What the start of a VM needs to know about its volumes, read from their
    /// own storage. Nothing else on the host is asked, so a Ceph cluster that
    /// does not answer holds back only the VMs with a disk on it. A volume that
    /// is not there is left out; one that can't be read makes the VM wait.
    private func bootVolumeFacts(
        vmId: String, volumeIds: Set<String>
    ) async throws -> [String: ObservedVolumeFacts] {
        let attachments = recordedVolumeAttachments()
        var facts: [String: ObservedVolumeFacts] = [:]
        for volumeId in volumeIds {
            guard let desired = desiredVolumeStates[volumeId] else { continue }
            let found: DiskAttachment?
            do {
                found = try await requireStorageBackend(desired: desired).inspectVolume(volumeId: volumeId)
            } catch {
                throw ConvergenceError.sourceNotReady(
                    "managed volume \(volumeId) of VM \(vmId) can't be read, so the VM stays stopped until it can: "
                        + error.localizedDescription)
            }
            guard let disk = found else { continue }
            let sizeBytes = await volumeVirtualSize(
                volumeId: volumeId, attachment: disk, vmId: attachments[volumeId]?.vmId)
            let restoredGeneration = desired.hasRestore ? await volumeRestoredGeneration(desired) : nil
            facts[volumeId] = ObservedVolumeFacts(
                attachment: disk, sizeBytes: sizeBytes, attachedVMId: attachments[volumeId]?.vmId,
                deviceName: attachments[volumeId]?.deviceName, restoredGeneration: restoredGeneration)
        }
        return facts
    }

    /// Nil when the record can't be read. The planner then asks for the restore
    /// again, which reads the record itself and reports why it can't.
    private func volumeRestoredGeneration(_ desired: DesiredVolumeState) async -> Int64? {
        guard let backend = try? await storageBackends?.backend(for: desired.storage) else { return nil }
        return try? await backend.restoredGeneration(volumeId: desired.volumeID)
    }

    func prepareManagedVolumeInventory(
        from desiredVMs: [DesiredVMState], desiredVolumes: [DesiredVolumeState]
    ) async {
        volumeAdoptionFailures = [:]
        desiredVolumeStates = Dictionary(
            desiredVolumes.map { (validatedProtocolUUID($0.volumeID).uuidString, $0) },
            uniquingKeysWith: { first, _ in first })
        hasReceivedDesiredVolumes = true
        desiredVMVolumeSpecs = Dictionary(
            desiredVMs.map { (validatedProtocolUUID($0.vmID).uuidString, $0.spec.volumes.values) },
            uniquingKeysWith: { first, _ in first })
        guard let storageBackend else { return }
        var formats: [UUID: DiskFormat] = [:]
        for volume in desiredVolumes {
            formats[validatedProtocolUUID(volume.volumeID)] = DiskFormat(rawValue: volume.format)
        }

        var recoveredManifest = false
        for desiredVM in desiredVMs {
            let vmId = validatedProtocolUUID(desiredVM.vmID).uuidString
            guard let quarantined = quarantinedWorkloads[vmId],
                quarantined.effectiveKind == .vm,
                let recovered = quarantined.recoveringManagedVolumeIdentities(
                    from: desiredVM.spec)
            else { continue }
            quarantinedWorkloads.removeValue(forKey: vmId)
            orphanedVMs[vmId] = recovered
            recoveredManifest = true
            logger.warning(
                "Recovered historical path-only VM manifest with managed volume identities",
                metadata: ["strato.vm.id": .string(vmId)])
        }
        if recoveredManifest { persistManifest() }

        var inventory: [String: DiskAttachment]
        do {
            // Only local disks are adopted, so Ceph has no say here.
            inventory = try await storageBackend.listVolumes()
        } catch {
            // `observedVolumePresence` will report the authoritative inventory
            // as unreadable and skip this half of convergence.
            return
        }

        for desiredVM in desiredVMs {
            for volume in desiredVM.spec.volumes.values where inventory[volume.volumeID] == nil {
                guard case .file(let file) = volume.attachment.value else { continue }
                let existingPath = file.path
                let volumeId = volume.volumeID
                guard desiredVolumeStates[volumeId]?.storage == .local else { continue }
                guard let format = formats[validatedProtocolUUID(volume.volumeID)] else {
                    volumeAdoptionFailures[volumeId] =
                        "managed volume \(volumeId) has no supported desired format"
                    continue
                }

                do {
                    let adopted = try await storageBackend.adoptVolume(
                        volumeId: volumeId, existingPath: existingPath, format: format)
                    inventory[volumeId] = adopted
                } catch {
                    volumeAdoptionFailures[volumeId] = error.localizedDescription
                    logger.error(
                        "Failed to adopt historical VM disk as a managed volume",
                        metadata: [
                            "strato.vm.id": .string(validatedProtocolUUID(desiredVM.vmID).uuidString),
                            "volumeId": .string(volumeId),
                            "path": .string(existingPath),
                            "error": .string(error.localizedDescription),
                        ])
                }
            }
        }
    }

    /// Which VM each volume is plugged into, from the VM manifest entries'
    /// `spec.volumes.values` — the durable attachment record. Orphans are included:
    /// their disks are still presented to a process this agent has not
    /// re-adopted yet, so reporting them detached would plan a duplicate
    /// attach.
    func recordedVolumeAttachments() -> [String: (vmId: String, deviceName: String)] {
        var attachments: [String: (vmId: String, deviceName: String)] = [:]
        for (vmId, entry) in managedVMs.merging(orphanedVMs, uniquingKeysWith: { managed, _ in managed }) {
            for volume in entry.spec.volumes.values {
                attachments[volume.volumeID] = (
                    vmId: vmId, deviceName: volume.deviceName
                )
            }
        }
        return attachments
    }

    /// A volume's virtual size, cached in memory.
    ///
    /// Every write path records the size it produced, so the steady state runs
    /// no subprocess at all; the probe below only fires for a volume this
    /// process has not seen written — one created by a previous incarnation of
    /// the agent — and then once per volume, not once per sync.
    ///
    /// A probe that fails yields nil, and nil never grows anything: the planner
    /// and the resize actuator both read this, and both treat an unreadable
    /// size as a `blocked` convergence naming the image rather than a resize on
    /// a guess. What nil must *not* do is pass silently — an item that runs no
    /// steps records its generation as applied, which is how an unreadable
    /// volume used to report a grow it never attempted as converged (STR-199).
    func volumeVirtualSize(volumeId: String, attachment: DiskAttachment, vmId: String?) async -> Int64? {
        if let cached = volumeSizes[volumeId] { return cached }
        guard let storageBackends else { return nil }
        do {
            let storage = desiredVolumeStates[volumeId]?.storage ?? .local
            let storageBackend = try await storageBackends.backend(for: storage)
            let info = try await storageBackend.volumeInfo(attachment: attachment)
            let size: Int64
            if let vmId, let service = getHypervisorServiceForVM(vmId: vmId) as? LibvirtService {
                size = try await service.confirmedDiskSize(
                    vmId: vmId, volumeId: volumeId, attachment: attachment, backing: info.virtualSize)
            } else {
                size = info.virtualSize
            }
            volumeSizes[volumeId] = size
            return size
        } catch {
            logger.debug(
                "Could not read volume size; leaving its size unconverged",
                metadata: ["volumeId": .string(volumeId), "error": .string(error.localizedDescription)])
            return nil
        }
    }

    /// Every snapshot artifact this host holds (STR-150), from the durable
    /// record store.
    ///
    /// The record is the inventory, not the filesystem — which is a real
    /// tradeoff and worth naming. Two of the three families cannot be
    /// enumerated cheaply (a qcow2 internal snapshot costs a `qemu-img info`
    /// subprocess per VM) and none of them can be *described* by their bytes at
    /// all: a Firecracker checkpoint's fork-layout version and CPU template are
    /// not recoverable from the files. So the agent remembers what it captured,
    /// exactly as `VMManifestStore` remembers what it runs, and inherits the
    /// same caveat — an artifact deleted out of band still reports present
    /// until something tries to use it. Deletion is idempotent on every
    /// backend, so converging over it costs nothing.
    func observedSnapshotPresence() async -> [String: SnapshotPresence]? {
        // Nil, not `[:]`. An empty inventory is authoritative downstream: the
        // control plane reads omission from a full list as confirmation that an
        // artifact's bytes are gone and reaps the row, so a host that could not
        // read its record file must say it does not know.
        guard !snapshotInventoryUnreadable else { return nil }

        var presence: [String: SnapshotPresence] = [:]
        for (snapshotId, record) in snapshotRecords {
            presence[snapshotId.uuidString] = .managed(
                ObservedSnapshotArtifact(
                    kind: record.kind, parentId: record.parentId,
                    facts: record.facts, exported: record.exported))
        }
        return presence
    }

    func perform(_ step: ReconcileStep, item: ReconcileWorkItem) async throws {
        guard !shutdownRequested else { throw ConvergenceInterrupted() }
        do {
            try await performStep(step, item: item)
        } catch {
            // A step that fails while the agent is stopping failed because of
            // the stop, as far as anyone can tell: its connections and backends
            // are being closed under it. Reporting that as the workload's
            // outcome is how a SIGTERM during a guest-config exchange became a
            // permanent guest-config failure (STR-488).
            if shutdownRequested { throw ConvergenceInterrupted() }
            throw error
        }
    }

    private func performStep(_ step: ReconcileStep, item: ReconcileWorkItem) async throws {
        if item.kind.isSnapshotArtifact {
            try await performSnapshot(step, item: item)
            return
        }
        if item.kind == .volume {
            try await performVolume(step, item: item)
            return
        }
        if item.kind == .sandbox {
            try await performSandbox(step, item: item)
            return
        }
        do {
            try requireBurstableSupport(
                for: step, resourceClass: item.desired?.spec.optionalResourceClass,
                backend: item.desired?.hypervisorType == .qemu ? .qemuVM : nil)
            switch step {
            case .adopt:
                // Adoption flows through adoptVM (the reconciler needs the
                // observed status back to plan the remaining steps).
                _ = try await adoptVM(item)
            case .create:
                try await reconcileCreate(item)
            case .boot:
                try await reconcileBoot(item)
            case .pause:
                try await reconcileService(for: item.id).pauseVM(vmId: item.id)
            case .resume:
                try await reconcileService(for: item.id).resumeVM(vmId: item.id)
            case .resize:
                try await reconcileResize(item)
            case .convergeGuestConfig:
                try await reconcileGuestConfig(item)
            case .reconfigureNetworks:
                try await reconcileNetworks(item)
            case .shutdown:
                try await reconcileService(for: item.id).shutdownVM(vmId: item.id)
            case .delete:
                try await reconcileDelete(item)
            case .reboot:
                try await reconcileReboot(item)
            case .restore:
                try await reconcileRestore(item)
            case .attach, .detach, .throttle, .export:
                // Volume- and snapshot-only steps; both kinds were handled above
                // and the planner never emits these for a VM or sandbox.
                throw HypervisorServiceError.invalidConfiguration(
                    "step \(step) is not applicable to a \(item.kind.protocolValue) workload")
            }
        } catch {
            if let claim = bootCapacityClaims.removeValue(forKey: item.id) {
                capacityAdmissionLedger.release(claim)
            }
            throw error
        }
    }

    /// Starts a VM, first giving its backend the chance to update whatever
    /// stored configuration the boot is about to read (STR-187, STR-308).
    ///
    /// This is where "a VM's hot-plug slots and memory headroom are fixed at
    /// create time" stops being true of the libvirt driver. A boot is the one
    /// moment a stopped VM's configuration can be rewritten safely — nothing is
    /// holding a port, a memory region or a vCPU — and it is also the moment the
    /// remedy those ceilings name ("stop and start the VM") has to actually take
    /// effect for the advice to be worth giving.
    ///
    /// Two steps in the same item make the widening pointless, and both are
    /// skipped rather than spent. A `.create` built the configuration from the
    /// very spec below moments ago, so there is nothing to find. A `.restore`
    /// runs *after* the boot (`Reconciliation.edgeSteps` plans edges after the
    /// status steps) and converges through `virDomainRevertToSnapshot`, which
    /// replaces the definition with the one recorded in the checkpoint — so the
    /// widening would be defined, immediately overwritten, and paid for again on
    /// every boot forever. A VM being restored keeps the ceilings its checkpoint
    /// was captured with; "stop and start it to widen" holds for its *next*
    /// boot, the one with no restore outstanding.
    ///
    /// A capacity update that *fails* is logged rather than thrown — that
    /// backend contract is best effort, because a VM that comes up with the
    /// ceiling it already had is the status quo. Persistent disk boot order is
    /// converged separately and is required before `bootVM`.
    func reconcileBoot(_ item: ReconcileWorkItem) async throws {
        let service = try reconcileService(for: item.id)
        guard let desired = item.desired,
            var current = managedVMs[item.id] ?? orphanedVMs[item.id]
        else {
            throw HypervisorServiceError.invalidConfiguration("boot work item without a managed VM spec")
        }

        // A VM start is downstream of its managed boot volume, not merely of a
        // path with that volume's id (STR-242). Image-backed creation produces
        // the source image's native virtual size first and grows it in a later
        // volume step. Re-check this VM's volumes and their durable attachment at
        // the last possible moment so a failed or slow grow cannot be followed
        // by a successful boot just because both items were in one sync.
        // A disk that is still in the stored configuration counts too: a libvirt
        // domain starts with it until its detach has run.
        let observedVolumes = try await bootVolumeFacts(
            vmId: item.id,
            volumeIds: Set((desired.spec.volumes.values + current.spec.volumes.values).map(\.volumeID)))
        if let reason = VMBootVolumeDependency.pendingReason(
            vmId: item.id,
            spec: desired.spec,
            desiredVolumes: desiredVolumeStates,
            observedVolumes: observedVolumes)
        {
            throw ConvergenceError.sourceNotReady(reason)
        }

        // Firecracker has no stopped domain to start again: its process exits
        // with the guest. Build a new one from the same disks, then boot it.
        if desired.hypervisorType == .firecracker, !item.steps.contains(.create),
            try await service.getVMStatus(vmId: item.id) == .shutdown
        {
            try await reconcileCreate(item)
            if let recreated = managedVMs[item.id] { current = recreated }
        }

        // A surviving stopped domain may have been defined under a kernel,
        // QEMU, filesystem, or backend that no longer supports its recorded
        // direct-I/O policy. Probe the concrete attachments again before this
        // boot reads the persistent XML. Running/paused adoption never reaches
        // this path, so its live policy remains unchanged.
        let reprobedQEMUSpec: VMSpec?
        if desired.hypervisorType == .qemu, !item.steps.contains(.create) {
            reprobedQEMUSpec = try await specWithRealizedVolumeAttachments(
                current.spec, vmId: item.id, hypervisorType: .qemu)
        } else {
            reprobedQEMUSpec = nil
        }
        if desired.hypervisorType == .qemu {
            try await prepareQEMUStorageAttachments(reprobedQEMUSpec ?? current.spec)
        }

        let raw = await rawHostCapacitySnapshot()
        let currentReservation = VMHostReservation.forManifestEntry(
            current, architecture: .current, qemuOverheadBytes: configuration.qemuMemoryOverheadBytes)
        let desiredReservation = VMHostReservation.forSpec(
            desired.spec, hypervisorType: desired.hypervisorType, architecture: .current,
            qemuOverheadBytes: configuration.qemuMemoryOverheadBytes)
        let growth = HostReservation.positiveDelta(from: currentReservation, to: desiredReservation)
        try capacityAdmissionLedger.validateExistingReservation(
            currentReservation, snapshot: raw, agentName: initialAgentID)
        let claim = try capacityAdmissionLedger.claim(
            growth, desiredWorkloadReservation: desiredReservation,
            snapshot: raw, agentName: initialAgentID, workloadID: item.id)

        if !item.steps.contains(.create), !item.steps.contains(.restore), let spec = item.desired?.spec {
            do {
                try await service.redefineVM(vmId: item.id, spec: spec)
                if current.hypervisorType == .qemu,
                    desiredReservation.memoryBytes > currentReservation.memoryBytes,
                    let entry = managedVMs[item.id] ?? orphanedVMs[item.id]
                {
                    let widened = entry.reservingMemory(
                        atLeast: max(0, desiredReservation.memoryBytes - configuration.qemuMemoryOverheadBytes))
                    if managedVMs[item.id] != nil {
                        managedVMs[item.id] = widened
                    } else {
                        orphanedVMs[item.id] = widened
                    }
                    // The persistent domain may already be wider even if the
                    // boot below fails, so record the reservation immediately.
                    persistManifest()
                }
            } catch {
                logger.warning(
                    """
                    Could not update this VM's stored configuration before booting it; it starts with the \
                    hot-plug slots and size ceilings it already had
                    """,
                    metadata: [
                        "strato.vm.id": .string(item.id), "error": .string(error.localizedDescription),
                    ])
            }
        }
        var appleBootSpec: VMSpec?
        do {
            if let reprobedQEMUSpec {
                // This rewrite is required. Persisting the new applied echo
                // before libvirt accepts it would recreate the same false
                // state as a failed hot attach.
                try await service.convergeDiskBlockPolicies(
                    vmId: item.id, volumes: reprobedQEMUSpec.volumes.values)
                if let entry = managedVMs[item.id] ?? orphanedVMs[item.id] {
                    let updated = entry.with(spec: reprobedQEMUSpec)
                    if managedVMs[item.id] != nil {
                        managedVMs[item.id] = updated
                    } else {
                        orphanedVMs[item.id] = updated
                    }
                    persistManifest()
                }
            }

            // A domain created by an older agent may have no persistent disk
            // boot metadata even though its desired volumes are ordered. This
            // migration must succeed before boot; otherwise libvirt can start
            // the VM from the wrong volume while reconciliation reports success.
            if !item.steps.contains(.create) {
                try await service.convergeDiskBootOrder(
                    vmId: item.id, volumes: desired.spec.volumes.values)
                try await service.convergeCPUType(vmId: item.id, spec: desired.spec)
            }

            // Existing IMDS VMs may carry a seed and persistent definition
            // created before the NoCloudNet bootstrap repair. Re-realizing the
            // NICs is idempotent and gives the provisioner the current guest
            // network document. Treat this migration as required: a VM that
            // merely starts while cloud-init falls back is not converged.
            if !item.steps.contains(.create),
                desired.spec.metadataSource == .imds || desired.hypervisorType == .appleVirtualization
            {
                let attachments = try await networkOrchestrator.prepareAttachments(
                    vmId: item.id, networks: desired.spec.networks.values,
                    metadataDenied: desired.hasMetadata && !desired.metadata.isServiceEnabled)
                let bootSpec =
                    desired.hypervisorType == .appleVirtualization
                    ? try await specWithRealizedVolumeAttachments(
                        desired.spec, vmId: item.id, hypervisorType: desired.hypervisorType)
                    : desired.spec
                try await service.convergeGuestBootstrap(
                    vmId: item.id, spec: bootSpec,
                    networkAttachments: attachments, metadata: desired.optionalMetadata)
                if desired.hypervisorType == .appleVirtualization { appleBootSpec = bootSpec }
            }
            try await service.ensureMemoryCeiling(vmId: item.id, spec: desired.spec)
            try await service.bootVM(vmId: item.id)
        } catch {
            capacityAdmissionLedger.release(claim)
            throw error
        }

        if let entry = managedVMs[item.id] ?? orphanedVMs[item.id] {
            var booted = entry.reservingPositiveSizingGrowth(toward: desired.spec)
            if let appleBootSpec { booted = booted.with(spec: appleBootSpec) }
            if entry.hypervisorType == .qemu {
                booted = booted.reservingMemory(
                    atLeast: max(
                        0,
                        max(currentReservation.memoryBytes, desiredReservation.memoryBytes)
                            - configuration.qemuMemoryOverheadBytes))
            }
            if managedVMs[item.id] != nil {
                managedVMs[item.id] = booted
            } else {
                orphanedVMs[item.id] = booted
            }
            // The larger domain is running now. Make its reservation durable
            // before retiring the provisional claim; the separate drift
            // resize item may not arrive until the next desired-state sync.
            persistManifest()
        }

        if let claim, item.steps.contains(.resize) {
            bootCapacityClaims[item.id] = claim
        } else {
            capacityAdmissionLedger.release(claim)
        }
    }

    /// Applies persistent disk boot metadata before asking the backend to
    /// restart. Libvirt deliberately restarts from the persistent definition,
    /// because its live hot-plug fragments cannot change the boot metadata of a
    /// guest that has already started.
    func reconcileReboot(_ item: ReconcileWorkItem) async throws {
        guard let desired = item.desired else {
            throw HypervisorServiceError.invalidConfiguration("reboot work item without a desired VM spec")
        }
        let service = try reconcileService(for: item.id)
        try await service.convergeDiskBootOrder(
            vmId: item.id, volumes: desired.spec.volumes.values)
        try await service.rebootVM(vmId: item.id)
        await sendVMLog(
            vmId: item.id, level: .info, eventType: .operation,
            message: "VM restarted by reconciliation", operation: "reboot")
    }

    /// Load a checkpoint back into an existing VM (STR-151).
    ///
    /// Reached only while the VM's desired `restore` nonce outranks the one this
    /// host recorded, and only for a VM the agent is managing — so unlike the
    /// RPC it replaces, a replayed or re-driven sync cannot rewind the guest a
    /// second time. The checkpoint lives inside the VM's own disks, so there is
    /// nothing to stage and nothing that can expire in the entry.
    func reconcileRestore(_ item: ReconcileWorkItem) async throws {
        guard let desired = item.desired, desired.hasRestore else {
            throw HypervisorServiceError.invalidConfiguration("restore work item without a restore nonce")
        }
        let service = try reconcileService(for: item.id)
        try await service.restoreVM(vmId: item.id, snapshotId: desired.restore.snapshotID)
        await sendVMLog(
            vmId: item.id, level: .info, eventType: .operation,
            message: "VM restored from checkpoint \(desired.restore.snapshotID)",
            operation: "restore")
        // The guest runs by now, so nothing here makes the restore fail: trying it
        // again would rewind the guest a second time.
        if case .notSet(let reason) = await setGuestClock(vmId: item.id, service: service) {
            await sendVMLog(
                vmId: item.id, level: .warning, eventType: .operation,
                message: "The VM's clock is behind after the restore, because no guest agent could set it "
                    + "(\(reason)). It stays behind until the guest synchronizes its time",
                operation: "restore")
        }
    }

    /// The Strato guest agent comes first: where a VM should have one it answers at
    /// once, and it can set the clock in every guest. QEMU's can't in all of them.
    private func setGuestClock(vmId: String, service: any HypervisorService) async -> GuestClockSync.Outcome {
        guard let placement = try? VMGuestExecPlacement.resolve(vmId: vmId, managedVMs: managedVMs) else {
            return await service.setGuestClock(vmId: vmId)
        }
        let strato = await GuestClockSync.run(window: GuestClockSync.stratoAgentWindow) {
            var now = Date()
            try await GuestCommand.run(
                in: placement, timeout: GuestClockSync.stratoAgentWindow, logger: logger
            ) {
                now = Date()
                return GuestClockSync.command(for: now)
            }
            return now
        }
        guard case .notSet(let first) = strato else { return .set }
        guard case .notSet(let second) = await service.setGuestClock(vmId: vmId) else { return .set }
        return .notSet("\(first); QEMU guest agent: \(second)")
    }

    func convergenceDidChange() async {
        await sendObservedStateReport()
    }
}
