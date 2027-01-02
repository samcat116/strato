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

/// Owns control-plane reconnection, heartbeat assembly, and resource observation.
extension Agent {
    // MARK: - Reconnection

    func handleConnectionLost() async {
        guard !shutdownRequested else { return }

        protocolAgreement = nil
        backendHealthSession = nil
        pendingHealthReports.removeAll()
        let stoppedPoller = desiredStatePoller
        desiredStatePoller = nil

        interactiveSessionFence.quiesce()
        if let continuation = takeRegistrationContinuation() {
            continuation.resume(
                throwing: AgentError.registrationFailed(
                    "control-plane connection closed during registration"))
        }

        guard isRunning else {
            reconnectState.recordStartupConnectionLoss()
            await stoppedPoller?.stop()
            return
        }

        let disposition = reconnectState.recordConnectionLoss()
        switch disposition {
        case .startLoop:
            logger.warning("Lost connection to control plane; beginning reconnection with backoff")
        case .loopAlreadyActive:
            logger.warning(
                "Control-plane connection dropped during reconnect recovery; the active loop will retry")
        }

        await stoppedPoller?.stop()
        await (networkService as? NetworkServiceLinux)?.invalidateBackendWatch()
        await quiesceConnectionScopedState()
        guard disposition == .startLoop else { return }
        guard isRunning else {
            reconnectState.finishLoop()
            return
        }
        let started = loops.controlPlaneReconnect.start { [weak self] in
            await self?.runReconnectLoop()
        }
        // Refused once the loops have been stopped: nothing will reconnect.
        if !started { reconnectState.finishLoop() }
    }

    func quiesceConnectionScopedState() async {
        interactiveSessionFence.quiesce()
        await consoleSocketManager?.disconnectAll()
        await sandboxStreams.closeAll()
        await sandboxRuntime?.controlPlaneDisconnected()
        await vmExecSessionManager.closeInteractive(reason: "control plane disconnected")
        guestExecSessions = guestExecSessions.filter { $0.value.sessionKind == .recorded }
    }

    func restoreConnectionScopedState(
        generation: ControlPlaneWebSocketState.Generation,
        attempt: ControlPlaneReconnectState.Attempt?
    ) async -> Bool {
        guard await connectionRecoveryIsCurrent(generation: generation, attempt: attempt) else {
            await quiesceConnectionScopedState()
            return false
        }
        await sandboxRuntime?.controlPlaneConnected()
        guard await connectionRecoveryIsCurrent(generation: generation, attempt: attempt) else {
            await quiesceConnectionScopedState()
            return false
        }
        await vmExecSessionManager.resumeInteractive()
        guard await connectionRecoveryIsCurrent(generation: generation, attempt: attempt) else {
            await quiesceConnectionScopedState()
            return false
        }
        interactiveSessionFence.activate(generation: generation)
        return true
    }

    func connectionRecoveryIsCurrent(
        generation: ControlPlaneWebSocketState.Generation,
        attempt: ControlPlaneReconnectState.Attempt?
    ) async -> Bool {
        guard !shutdownRequested,
            await websocketClient?.isCurrentConnection(generation) == true
        else { return false }
        if let attempt {
            return isRunning && reconnectState.canFinish(attempt)
        }
        return !reconnectState.connectionWasLostDuringStartup
    }

    func runReconnectLoop() async {
        defer { reconnectState.finishLoop() }

        var backoff = ControlPlaneReconnectBackoff()
        while isRunning {
            do {
                try await Task.sleep(for: backoff.delay())
            } catch {
                return
            }
            guard isRunning else { return }

            let attempt = reconnectState.beginAttempt()
            do {
                guard let websocketClient else {
                    throw WebSocketClientError.notConnected
                }
                try await prepareForWorkloadRegistration()
                let generation = try await websocketClient.connect()
                try await registerWithControlPlane()
                guard
                    await restoreConnectionScopedState(
                        generation: generation, attempt: attempt)
                else {
                    logger.warning(
                        "Control-plane connection dropped before reconnect recovery completed; retrying")
                    continue
                }
                logger.info("Successfully reconnected and re-registered with control plane")
                return
            } catch AgentError.registrationRejected(let reason) {
                logger.error("Registration rejected by control plane: \(reason)")
                updateParticipant?.refuse(reason: "was rejected by the control plane: \(reason)")
                logger.error(
                    "Verify the SPIRE registration entry for this agent's SPIFFE ID, and that the control plane trusts the same trust domain."
                )
                await websocketClient?.disconnect()
                terminalError = AgentError.registrationRejected(reason)
                signalShutdown()
                return
            } catch {
                logger.error("Reconnection attempt failed, will retry: \(error)")
                await websocketClient?.disconnect()
                backoff.recordFailure()
            }
        }
    }

    func sendHeartbeat() async {
        do {
            try await _sendHeartbeat()
        } catch {
            logger.error("Failed to send heartbeat: \(error)")
        }
    }

    func _sendHeartbeat() async throws {
        // Reconnect retains the assigned ID, but the new socket must finish
        // protocol negotiation before any workload messages can be sent.
        guard assignedAgentID != nil, let agreement = protocolAgreement else {
            logger.debug("Skipping heartbeat - not yet registered")
            return
        }

        // Retry a manifest that could not be *read*, so a host quarantined by a
        // transient cause recovers on its own (STR-138).
        await retryManifestLoadIfQuarantined()

        // Retry a failed manifest write so a transient disk error can't leave the
        // on-disk manifest permanently behind the in-memory VM records.
        if manifestPersistFailed {
            persistManifest()
            if !manifestPersistFailed {
                logger.info("VM manifest write recovered on heartbeat retry")
            }
        }

        let resources = await getAgentResources()
        // Host-runtime observations (STR-343) use closed-enum values an older
        // control plane would reject, so they go only where this session's
        // agreement says the control plane understands them.
        let dependencyObservations = NodeDependencyObservation.reportable(
            await dependencyManager?.observations() ?? [], agreedCapabilities: agreement.capabilities)

        let guestIdentityHealth = await guestCertificates?.health()

        let message = AgentHeartbeatMessage(
            agentId: effectiveAgentID,
            resources: resources,
            dependencyObservations: dependencyObservations,
            hostResourceTelemetry: hostResourceTelemetry,
            chassisName: chassisName,
            uplinkReady: uplinkReady,
            nat64Ready: nat64Ready,
            hostAddresses: hostAddresses,
            guestIdentityHealth: guestIdentityHealth,
            networkPorts: networkPorts,
            networkDatabaseSiteId: networkDatabaseSite,
            hostSetup: hostSetup,
            updatePreview: updatePreview
        )

        guard protocolAgreement?.inventorySessionID == agreement.inventorySessionID else { return }
        if let client = websocketClient {
            try await client.sendMessage(message)
            updateParticipant?.recordContact()
        }
        await sendNextRecordedExecTerminalState()
        // The beat is already on the wire before this bounded host probe runs,
        // so a slow lsblk cannot make the control plane mark the agent offline.
        _ = await storageDeviceInventory.refreshForHeartbeat()

        // Refresh the guest-agent view on the slow-poll cadence before the
        // report reads it (issue #563). Throttled and bounded, so most
        // heartbeats skip it and a slow probe can never stall the beat.
        if assignedAgentID != nil {
            await refreshGuestInfoCacheIfDue()
            await refreshGuestAgentCacheIfDue()
        }

        // On the same cadence, re-assert full observed state. The heartbeat
        // keeps liveness/presence; the report is the periodic correctness
        // backstop for VM state (issue #260). Skipped before the first
        // registration completes — there is no agent id to report under.
        if assignedAgentID != nil {
            // Bounded as a whole: the report walks every VM, and it runs on the
            // heartbeat's own task, so an overlong report delays the *next*
            // beat. Skipping one is harmless — it is a periodic backstop and
            // the next round re-drives it (issue #516).
            //
            // `.abandon` despite the report having an effect (it transmits):
            // `sendObservedStateReport` stamps an epoch and re-checks it
            // immediately before sending, so an abandoned report finds itself
            // superseded and drops instead of applying a stale full-list view
            // over a newer one. Remove that guard and this must become
            // `.cancelAndWait`.
            do {
                try await StageBudget.run(
                    seconds: 15, stage: "observed-state-report", onTimeout: .abandon
                ) { [self] in
                    await sendObservedStateReport()
                }
            } catch {
                logger.warning("Observed-state report exceeded its budget; skipping this round")
            }
        }
    }

    /// Refreshes the guest-info and balloon memory-stats caches for running
    /// VMs, but only once the slow-poll interval has elapsed. Probes run
    /// concurrently (each bounded inside its driver), and the whole pass is
    /// bounded here so a fleet of unresponsive guests can't stall the
    /// heartbeat. The caches are replaced wholesale, so VMs that stopped
    /// running or were deleted drop out.
    ///
    /// Routed through the driver registry rather than a downcast to a concrete
    /// service: the guest-agent channel belongs to the guest, not to whoever
    /// launched it, so which backend a VM runs under is not this loop's
    /// business — only whether it has a guest channel at all, which
    /// `observesGuests` answers without a round trip.
    func refreshGuestInfoCacheIfDue() async {
        let now = ContinuousClock.now
        if let last = lastGuestInfoRefresh, now - last < Self.guestInfoRefreshInterval {
            return
        }
        lastGuestInfoRefresh = now

        var byService: [HypervisorType: [String]] = [:]
        for (vmId, entry) in managedVMs
        where hypervisorServices[entry.hypervisorType]?.observesGuests == true {
            byService[entry.hypervisorType, default: []].append(vmId)
        }
        guard !byService.isEmpty else {
            guestInfoCache = [:]
            memoryStatsCache = [:]
            return
        }
        let work = byService.compactMap { type, vmIds in
            hypervisorServices[type].map { (service: $0, vmIds: vmIds) }
        }

        do {
            let observations = try await StageBudget.run(
                seconds: 15, stage: "guest-info-refresh", onTimeout: .abandon
            ) {
                var guestInfo: [String: GuestInfo] = [:]
                var memoryStats: [String: VMMemoryStats] = [:]
                for (service, vmIds) in work {
                    let observed = await Self.probeGuestObservations(vmIds: vmIds, using: service)
                    guestInfo.merge(observed.guestInfo) { _, new in new }
                    memoryStats.merge(observed.memoryStats) { _, new in new }
                }
                return (guestInfo: guestInfo, memoryStats: memoryStats)
            }
            guestInfoCache = observations.guestInfo
            memoryStatsCache = observations.memoryStats
        } catch {
            // A whole-pass timeout leaves the previous caches in place; the
            // next slow poll retries. Individual probes already degrade to nil.
            logger.debug("Guest-info refresh exceeded its budget; keeping the previous cache")
        }
    }

    /// Concurrently probes each VM's guest agent and balloon device (each
    /// probe bounded inside its driver), returning only the VMs that
    /// answered. A VM must be observed running before we probe — a guest agent
    /// on a stopped VM just times out, and a stopped VM has no balloon.
    static func probeGuestObservations(
        vmIds: [String], using service: any HypervisorService
    ) async -> (guestInfo: [String: GuestInfo], memoryStats: [String: VMMemoryStats]) {
        await withTaskGroup(of: (String, GuestInfo?, VMMemoryStats?).self) { group in
            for vmId in vmIds {
                group.addTask {
                    let status = (try? await service.getVMStatus(vmId: vmId)) ?? .unknown
                    guard status == .running else { return (vmId, nil, nil) }
                    return (vmId, await service.guestInfo(vmId: vmId), await service.memoryStats(vmId: vmId))
                }
            }
            var guestInfo: [String: GuestInfo] = [:]
            var memoryStats: [String: VMMemoryStats] = [:]
            for await (vmId, info, stats) in group {
                if let info { guestInfo[vmId] = info }
                if let stats { memoryStats[vmId] = stats }
            }
            return (guestInfo, memoryStats)
        }
    }

    /// Raw CPU, memory, and local-disk accounting, before availability is clamped. Admission
    /// needs to distinguish exact fit from a host that is already overcommitted.
    func rawHostCapacitySnapshot() async -> HostCapacitySnapshot {
        while true {
            let ledgerRevision = capacityAdmissionLedger.revision
            let manifestRevision = capacityManifestRevision
            let snapshot = await assembleRawHostCapacitySnapshot()
            guard ledgerRevision == capacityAdmissionLedger.revision,
                manifestRevision == capacityManifestRevision
            else {
                // Agent actors are reentrant at the backend awaits below. A
                // create can commit its manifest and retire its claim while a
                // different backend is still being queried; retry so the
                // finished workload appears in either durable inventory or an
                // active provisional claim, never in neither.
                continue
            }
            return snapshot
        }
    }

    func assembleRawHostCapacitySnapshot() async -> HostCapacitySnapshot {
        // Host capacity. In simulation mode this is the configured fake capacity
        // — many dummies share one physical machine, so a spawner varies these
        // to give the scheduler a realistic spread of host sizes. Otherwise it
        // is probed live from the machine the agent runs on.
        let totalCPU: Int
        let totalMemory: Int64
        let simulatedDiskBytes: Int64?
        let diskCapacityBefore: (total: Int64, free: Int64)?
        var diskInventoryKnown = true
        var suspensionInventoryKnown = true
        if let simulation = configuration.simulation, simulation.enabled {
            totalCPU = simulation.resolvedCPUCores
            totalMemory = simulation.resolvedMemoryBytes
            simulatedDiskBytes = simulation.resolvedDiskBytes
            diskCapacityBefore = nil
            // Mock volumes write no physical bytes; this figure is the
            // operational media signal, not commitment availability.
        } else {
            totalCPU = HostResources.logicalCoreCount
            totalMemory = HostResources.physicalMemoryBytes
            simulatedDiskBytes = nil
            diskCapacityBefore = HostResources.diskCapacity(forPath: configuration.volumeStoragePath)
        }

        // Resources committed to VMs currently managed on this host. We report
        // available = physical capacity minus admitted commitments. Historical
        // workloads retain 1:1 accounting; class commitments are durable.
        var reserved = HostReservation()
        var workloadReservations: [String: HostReservation] = [:]
        var backendsWithInventory: Set<HypervisorType> = []

        for (type, service) in hypervisorServices {
            // Falls back to the manifest, never to nothing: under-reporting
            // reservations advertises capacity this host does not have and
            // invites the scheduler to over-place. Since STR-196 that covers
            // the case this was always written for — a backend that *answers*
            // without knowing, not merely one that runs out of time. A driver
            // returning a synthesized zero was indistinguishable from an idle
            // host, which is how STR-190 stayed invisible in the field.
            let observed = await observe(type, "reservation-inventory") {
                await service.reservationInventory()
            }
            var durableReservations = orphanedVMs.reduce(into: [String: HostReservation]()) {
                reservations, orphan in
                guard orphan.value.hypervisorType == type else { return }
                reservations[orphan.key] = VMHostReservation.forManifestEntry(
                    orphan.value, architecture: .current, qemuOverheadBytes: configuration.qemuMemoryOverheadBytes)
            }
            if let rawObserved = observed {
                let admitted = managedVMs.merging(orphanedVMs) { managed, _ in managed }
                    .reduce(into: [String: WorkloadAdmittedReservation]()) { result, pair in
                        guard pair.value.hypervisorType == type,
                            pair.value.spec.hasResourceClass, pair.value.spec.resourceClass.policy.kind == .burstable,
                            pair.value.spec.hasAdmittedReservation
                        else { return }
                        result[pair.key] = pair.value.spec.admittedReservation
                    }
                let observed = rawObserved.accountingForAdmittedWorkloads(admitted)
                // A daemon inventory with membership can also prove that a
                // managed manifest entry disappeared out of band. Retain that
                // entry's reservation for the same reason as a missing orphan:
                // re-create diffs from its old spec and claims growth only.
                if observed.workloadIDs != nil {
                    for (vmId, entry) in managedVMs where entry.hypervisorType == type {
                        durableReservations[vmId] = VMHostReservation.forManifestEntry(
                            entry, architecture: .current, qemuOverheadBytes: configuration.qemuMemoryOverheadBytes)
                    }
                }
                reserved = reserved.addingSaturating(
                    observed.includingMissingWorkloads(durableReservations))
                if let exact = observed.workloadReservations {
                    for (id, reservation) in exact { workloadReservations[id] = reservation }
                }
                for (id, durable) in durableReservations {
                    let observed = workloadReservations[id] ?? HostReservation()
                    workloadReservations[id] = HostReservation(
                        memoryBytes: max(observed.memoryBytes, durable.memoryBytes),
                        cpuMicroUnits: max(observed.cpuMicroUnits, durable.cpuMicroUnits))
                }
            } else {
                for (id, entry) in managedVMs where entry.hypervisorType == type {
                    workloadReservations[id] = VMHostReservation.forManifestEntry(
                        entry, architecture: .current,
                        qemuOverheadBytes: configuration.qemuMemoryOverheadBytes)
                }
                workloadReservations.merge(durableReservations) { _, durable in durable }
                let managed = manifestReservations(for: type)
                reserved = reserved.addingSaturating(
                    HostReservation(memoryBytes: managed.memoryBytes, cpuMicroUnits: managed.cpuMicroUnits))
                for orphan in durableReservations.values {
                    reserved = reserved.addingSaturating(orphan)
                }
            }
            backendsWithInventory.insert(type)
        }

        // Preserve orphan reservations even when this build has no service for
        // their backend. They are durable evidence of host consumption, and an
        // unavailable driver is not evidence that the workload disappeared.
        for (id, entry) in orphanedVMs {
            guard !backendsWithInventory.contains(entry.hypervisorType) else { continue }
            let reservation = VMHostReservation.forManifestEntry(
                entry, architecture: .current, qemuOverheadBytes: configuration.qemuMemoryOverheadBytes)
            workloadReservations[id] = reservation
            reserved = reserved.addingSaturating(reservation)
        }

        // The manifest owns normal sandbox sizing. Journaled validation VMMs
        // have separate identities and durable reservations until teardown is
        // proven, even when the sandbox itself is stopped or suspended.
        for (id, entry) in managedSandboxes {
            let reservation =
                entry.sandboxSpec.map { _ in SandboxHostReservation.forManifestEntry(entry) }
                ?? VMHostReservation.forManifestEntry(
                    entry, architecture: .current,
                    qemuOverheadBytes: configuration.qemuMemoryOverheadBytes)
            workloadReservations[id] = reservation
            reserved = reserved.addingSaturating(reservation)
        }
        for (id, entry) in orphanedSandboxes {
            let reservation =
                entry.sandboxSpec.map { _ in SandboxHostReservation.forManifestEntry(entry) }
                ?? VMHostReservation.forManifestEntry(
                    entry, architecture: .current,
                    qemuOverheadBytes: configuration.qemuMemoryOverheadBytes)
            workloadReservations[id] = reservation
            reserved = reserved.addingSaturating(reservation)
        }

        if let proofs = await observeSuspensionValidationReservations(sandboxRuntime) {
            for (id, reservation) in proofs {
                workloadReservations[id] = reservation
                reserved = reserved.addingSaturating(reservation)
            }
        } else {
            suspensionInventoryKnown = false
        }

        // Workloads whose manifest entry this build cannot route (STR-138) are
        // still running; only the routing was lost, not the sizing. They
        // reserve exactly like an orphan — an entry we can't act on is the
        // last thing whose capacity should be handed to a new placement.
        for entry in quarantinedWorkloads.values {
            reserved = reserved.addingSaturating(
                HostReservation(
                    cpus: entry.cpus,
                    memoryBytes: WorkloadMemoryReservation(
                        guestBytes: entry.memoryBytes,
                        backendOverheadBytes: entry.effectiveKind == .sandbox
                            || entry.hypervisorTypeRawValue == HypervisorType.firecracker.protocolValue
                            ? WorkloadMemoryReservation.firecrackerOverheadBytes : configuration.qemuMemoryOverheadBytes
                    ).effectiveBytes,
                    diskBytes: entry.diskBytes))
        }

        // Local volume virtual sizes are the current durable disk promises.
        // They are independent of sparse allocation and include standalone
        // volumes as well as VM boot/data volumes. Legacy VM manifests with no
        // managed-volume identities retain their historical disk reservation;
        // current manifests do not, or their boot volume would be charged twice.
        var managedDiskPaths: Set<String> = []
        if let storageBackends {
            do {
                let inventory = try await storageBackends.localInventory()
                for (volumeId, attachment) in inventory {
                    if configuration.simulation?.enabled != true {
                        if case .file(let file) = attachment.value {
                            managedDiskPaths.insert(file.path)
                        } else {
                            diskInventoryKnown = false
                            logger.warning(
                                "Managed local volume has no measurable filesystem path",
                                metadata: ["volumeId": .string(volumeId)])
                        }
                    }
                    if volumeCommittedSizes[volumeId] == nil {
                        let info = try await storageBackends.localVolumeInfo(attachment: attachment)
                        volumeSizes[volumeId] = info.virtualSize
                        volumeCommittedSizes[volumeId] = max(0, info.virtualSize)
                    }
                }
                volumeCommittedSizes = volumeCommittedSizes.filter { inventory[$0.key] != nil }
                for (id, bytes) in volumeCommittedSizes {
                    workloadReservations["volume:\(id)"] = HostReservation(diskBytes: bytes)
                    reserved = reserved.addingSaturating(HostReservation(diskBytes: bytes))
                }
            } catch {
                diskInventoryKnown = false
                logger.warning(
                    "Unable to inventory committed local volume capacity",
                    metadata: ["error": .string(error.localizedDescription)])
            }
        } else {
            diskInventoryKnown = false
        }

        for entry in managedVMs.values where entry.spec.volumes.values.isEmpty {
            reserved = reserved.addingSaturating(
                HostReservation(diskBytes: entry.spec.hasDiskBytes ? entry.spec.diskBytes : 0))
        }
        for entry in orphanedVMs.values where entry.spec.volumes.values.isEmpty {
            reserved = reserved.addingSaturating(
                HostReservation(diskBytes: entry.spec.hasDiskBytes ? entry.spec.diskBytes : 0))
        }

        // During the initial copy the admission ledger holds the reservation.
        // Reconstruct it from the journal after a restart or interrupted poll.
        do {
            if let backup = try pendingBackup(), initialBackupReservation != backup.snapshot, backup.phase != .failed {
                reserved = reserved.addingSaturating(HostReservation(diskBytes: backup.bytes))
            }
        } catch { diskInventoryKnown = false }

        // An external local qcow2 overlay can eventually consume its parent's
        // whole virtual size. Charge that bound rather than today's tiny file.
        if snapshotInventoryUnreadable {
            diskInventoryKnown = false
        } else {
            for record in snapshotRecords.values where record.kind == .volumeSnapshot {
                let storage = VolumeSnapshotStorageRouting.resolve(
                    desiredStorage: nil,
                    recordedStorage: record.volumeStorage,
                    currentParentStorage: desiredVolumeStates[record.parentId.uuidString]?.storage)
                guard storage == .local else { continue }
                let bytes =
                    record.reservedDiskBytes
                    ?? desiredVolumeStates[record.parentId.uuidString]?.sizeBytes
                    ?? 0
                reserved = reserved.addingSaturating(HostReservation(diskBytes: bytes))
                if configuration.simulation?.enabled != true {
                    if record.facts.hasStoragePath {
                        managedDiskPaths.insert(record.facts.storagePath)
                    } else {
                        diskInventoryKnown = false
                        logger.warning(
                            "Managed local snapshot has no measurable filesystem path",
                            metadata: ["snapshotId": .string(record.snapshotId.uuidString)])
                    }
                }
            }
        }

        // Measure every managed path twice, in opposite orders, and bracket
        // both sweeps with filesystem samples. A sequential sum is not a real
        // point-in-time value: one volume can trim before a later volume grows
        // by the same amount, making the sum larger than managed allocation was
        // at either endpoint. Only subtract an allocation map that is stable
        // across both sweeps and physically possible. Otherwise charge all
        // observed filesystem use as unmanaged for this snapshot; that can
        // temporarily under-admit, but it cannot manufacture free capacity.
        let totalDisk: Int64
        let diskCapacitySamples: [(total: Int64, free: Int64)]
        let managedDiskAllocated: Int64
        if let simulatedDiskBytes {
            totalDisk = simulatedDiskBytes
            diskCapacitySamples = []
            managedDiskAllocated = 0
        } else {
            let orderedPaths = managedDiskPaths.sorted()
            let firstAllocations = HostResources.managedDiskAllocations(
                paths: orderedPaths, measure: SnapshotFootprint.allocatedBytes(at:))
            let diskCapacityBetween = HostResources.diskCapacity(forPath: configuration.volumeStoragePath)
            let secondAllocations = HostResources.managedDiskAllocations(
                paths: Array(orderedPaths.reversed()), measure: SnapshotFootprint.allocatedBytes(at:))
            let diskCapacityAfter = HostResources.diskCapacity(forPath: configuration.volumeStoragePath)
            var samples: [(total: Int64, free: Int64)] = []
            if let diskCapacityBefore { samples.append(diskCapacityBefore) }
            if let diskCapacityBetween { samples.append(diskCapacityBetween) }
            if let diskCapacityAfter { samples.append(diskCapacityAfter) }
            diskCapacitySamples = samples
            if diskCapacityBefore == nil || diskCapacityBetween == nil || diskCapacityAfter == nil {
                logger.warning(
                    "Unable to determine disk capacity for managed volume storage path",
                    metadata: ["path": .string(configuration.volumeStoragePath)])
                diskInventoryKnown = false
            }
            totalDisk = samples.map { $0.total }.min() ?? 0
            if let firstAllocations, let secondAllocations,
                let validated = HostResources.validatedManagedDiskAllocation(
                    first: firstAllocations,
                    second: secondAllocations,
                    capacitySamples: samples)
            {
                managedDiskAllocated = validated
            } else {
                managedDiskAllocated = 0
                if firstAllocations == nil || secondAllocations == nil {
                    diskInventoryKnown = false
                    logger.warning("Unable to measure every managed local disk footprint")
                } else {
                    logger.warning(
                        "Managed local disk allocation changed during capacity sampling; charging all physical use as unmanaged for this snapshot"
                    )
                }
            }
        }

        // Filesystem total includes bytes already occupied by the OS, logs,
        // image caches, and other unmanaged data. Charge those bytes as a
        // baseline reservation. Managed volume and snapshot allocations are
        // excluded because their full virtual sizes are already reserved.
        if !diskCapacitySamples.isEmpty {
            reserved = reserved.addingSaturating(
                HostReservation(
                    diskBytes: HostResources.conservativeUnmanagedDiskUsage(
                        capacitySamples: diskCapacitySamples,
                        managedAllocated: managedDiskAllocated)))
        }

        // An unreadable manifest means this host's contents are unknown, and
        // unknown has to advertise as full rather than empty (STR-138). The
        // alternative is what this replaced: a node running 40 VMs whose
        // manifest failed to decode reported its whole machine as free, and
        // `least_loaded` preferentially filled it — over-committing memory on a
        // host whose guests are all live. The same goes for a host that cannot
        // tell which of its VMs it has handed over, since it converges nothing.
        let workloadsKnown = await presenceIsComplete() && suspensionInventoryKnown
        return HostCapacitySnapshot(
            total: HostReservation(
                cpus: totalCPU, memoryBytes: totalMemory, diskBytes: totalDisk),
            reserved: reserved, inventoryKnown: workloadsKnown,
            diskInventoryKnown: diskInventoryKnown && workloadsKnown,
            hostReservedMemoryBytes: configuration.hostMemoryReserveBytes,
            qemuOverheadBytes: configuration.qemuMemoryOverheadBytes, workloadReservations: workloadReservations)
    }

    func observeSuspensionValidationReservations(
        _ runtime: (any SandboxRuntimeService)?
    ) async -> [String: HostReservation]? {
        let storagePath = configuration.vmStoragePath
        do {
            return try await StageBudget.run(
                seconds: StageBudget.observationSeconds, stage: "suspension-validation-inventory", onTimeout: .abandon
            ) {
                if let runtime { return try await runtime.suspensionValidationReservations() }
                // Disabling the runtime does not prove an old validation VMM
                // disappeared. Its durable reservations survive configuration
                // changes and remain authoritative before runtime construction.
                let records = try SandboxValidationProofStore(
                    directory: storagePath + "/suspension-validation"
                ).loadAll()
                var reservations: [String: HostReservation] = [:]
                for record in records {
                    guard reservations.updateValue(record.reservation, forKey: record.proofId) == nil else {
                        throw SandboxSuspensionGuard.GateError.stale
                    }
                }
                let names: [String]
                do { names = try FileManager.default.contentsOfDirectory(atPath: storagePath) } catch let error
                    as CocoaError where error.code == .fileReadNoSuchFile
                { names = [] }
                guard
                    names.filter({ $0.hasPrefix("warm-template-suspend-proof-") })
                        .allSatisfy({ reservations[$0] != nil })
                else { throw SandboxSuspensionGuard.GateError.stale }
                return reservations
            }
        } catch {
            logger.warning("Suspension validation inventory is unknown; retaining capacity reservations")
            return nil
        }
    }

    func getAgentResources() async -> AgentResources {
        let raw = await rawHostCapacitySnapshot()
        return agentResources(from: raw)
    }

    func agentResources(from raw: HostCapacitySnapshot) -> AgentResources {
        // Provisional claims are not durable reservations yet, but advertising
        // them as free would invite placement into an in-flight create/resize.
        let accounted = HostCapacitySnapshot(
            total: raw.total,
            reserved: raw.reserved.addingSaturating(
                capacityAdmissionLedger.provisionalReservation(excludingObserved: raw.workloadReservations)),
            inventoryKnown: raw.inventoryKnown,
            diskInventoryKnown: raw.diskInventoryKnown, hostReservedMemoryBytes: raw.hostReservedMemoryBytes,
            qemuOverheadBytes: raw.qemuOverheadBytes)
        let available = accounted.available

        let disk = HostResources.diskCapacity(forPath: configuration.volumeStoragePath)
        let physicalFreeDisk = configuration.simulation?.enabled == true ? raw.total.diskBytes : (disk?.free ?? 0)

        return AgentResources(
            totalCPU: raw.total.cpus,
            availableCPU: Int(available.cpuMicroUnits / 1_000_000),
            totalMemory: raw.total.memoryBytes,
            availableMemory: available.memoryBytes,
            totalDisk: raw.total.diskBytes,
            availableDisk: available.diskBytes,
            physicalFreeDisk: physicalFreeDisk,
            memoryAccounting: accounted.memoryAccounting,
            availableCPUMicroUnits: available.cpuMicroUnits
        )
    }

    /// Reservations for `type` from the durable manifest, which carries every
    /// managed VM's sizing — authoritative, not a guess.
    func manifestReservations(for type: HypervisorType) -> (vcpus: Int, memoryBytes: Int64, cpuMicroUnits: Int64) {
        let reserved = managedVMs.values.lazy.filter { $0.hypervisorType == type }.reduce(
            HostReservation()
        ) { partial, entry in
            partial.addingSaturating(
                VMHostReservation.forManifestEntry(
                    entry, architecture: .current, qemuOverheadBytes: configuration.qemuMemoryOverheadBytes))
        }
        return (reserved.cpus, reserved.memoryBytes, reserved.cpuMicroUnits)
    }

    /// Query a hypervisor for reporting purposes under a short budget,
    /// returning nil if it does not answer in time — or answers that it cannot
    /// say.
    ///
    /// These calls exist only to describe the host, but they run on the
    /// hypervisor's actor alongside real work. Before issue #516 the heartbeat
    /// awaited them unbounded, so one stuck hypervisor call stopped every
    /// subsequent heartbeat and the control plane marked a live agent offline.
    /// A stale-but-recent answer is far better than no heartbeat at all.
    ///
    /// Two nils are flattened into one deliberately (STR-196): the budget
    /// overran, or the backend could not find out. The agent's response to both
    /// is the same manifest substitution, and each is already logged by whoever
    /// produced it — so nothing is lost by conflating them, and the caller's
    /// fallback covers a backend that answers *wrongly* rather than only one
    /// that answers *slowly*.
    func observe<T: Sendable>(
        _ type: HypervisorType,
        _ stage: String,
        _ query: @escaping @Sendable () async -> T?
    ) async -> T? {
        do {
            return try await StageBudget.run(
                seconds: StageBudget.observationSeconds, stage: stage, onTimeout: .abandon
            ) {
                await query()
            }
        } catch {
            logger.warning(
                "Hypervisor did not answer an observation query in time; reporting last known state",
                metadata: [
                    "hypervisor": .string(type.protocolValue),
                    "stage": .string(stage),
                ])
            return nil
        }
    }
}
