import Foundation
import Logging
import NIOCore
import NIOPosix
import NIOSSL
import StratoShared
import Tracing
import StratoAgentCore
import StratoAgentSPIFFE

#if os(Linux)
// One shared Firecracker client backs both VMs and sandboxes (issue #421).
import SwiftFirecracker
// geteuid(): the jailer needs root, so the start-time jailer resolution
// (issue #425) checks the effective uid.
import Glibc
#endif

// MARK: - Message Handling

extension Agent {
    /// Start the single consumer that drains the ordered inbound stream. Idempotent, so
    /// repeated calls (e.g. across reconnects) reuse the existing consumer.
    func startMessageConsumer() {
        guard !messageConsumerStarted else { return }
        messageConsumerStarted = true
        let stream = inboundMessages
        loops.inboundMessages.start { [weak self] in
            for await frame in stream {
                await self?.routeInboundMessage(frame)
            }
        }
    }

    private func routeInboundMessage(_ frame: ControlPlaneInboundFrame) async {
        let envelope = frame.envelope
        let heardAt = ContinuousClock.now
        noteHostSetupPermission(in: envelope)
        await messageQueue.enqueue(keys: envelope.serializationKeys) { [weak self] in
            guard let self else { return }
            await self.handleMessage(
                envelope,
                heardAt: heardAt,
                sourceGeneration: frame.generation,
                wireByteCount: frame.byteCount)
        }
    }

    /// Route a decoded inbound frame onto its per-resource serial lane. Frames for the same
    /// resource run in arrival order; frames for unrelated resources run concurrently.
    func routeInboundMessage(_ envelope: MessageEnvelope, inventorySessionID: String? = nil) async {
        let heardAt = ContinuousClock.now
        noteHostSetupPermission(in: envelope)
        await messageQueue.enqueue(keys: envelope.serializationKeys) { [weak self] in
            guard let self else { return }
            await self.handleMessage(envelope, heardAt: heardAt, inventorySessionID: inventorySessionID)
        }
    }

    /// An unchanged poll lets this agent keep looking after its site's S3 gateway.
    /// It waits for the syncs before it, one of which may take the gateway away.
    func renewObjectStorage() async {
        let heardAt = ContinuousClock.now
        await messageQueue.enqueue(keys: [MessageEnvelope.reconcileLane]) { [weak self] in
            await self?.objectStorage?.renew(at: heardAt)
        }
    }

    /// Decode once for normal handling, then derive transport metadata from the
    /// typed value. HTTP-polled desired state has no WebSocket byte count and is
    /// deliberately omitted from the WebSocket transport log.
    private func decodeInboundMessage<T: WebSocketMessage>(
        _ envelope: MessageEnvelope,
        as type: T.Type,
        wireByteCount: Int?
    ) throws -> T {
        let message = try envelope.decode(as: type)
        if let wireByteCount {
            WireMessageLogger.log(
                message: message,
                direction: .inbound,
                byteCount: wireByteCount,
                logger: logger)
        }
        return message
    }

    /// `heardAt` is when the message arrived. It may have waited for others since.
    func handleMessage(
        _ envelope: MessageEnvelope,
        heardAt: ContinuousClock.Instant,
        sourceGeneration: ControlPlaneWebSocketState.Generation? = nil,
        wireByteCount: Int? = nil,
        inventorySessionID: String? = nil
    ) async {
        if let sourceGeneration {
            guard await websocketClient?.isCurrentConnection(sourceGeneration) == true else { return }
        }
        if let inventorySessionID {
            guard protocolAgreement?.inventorySessionID == inventorySessionID else { return }
        }
        do {
            if envelope.type != .agentRegisterResponse {
                if let agreement = protocolAgreement {
                    try AgentProtocolCompatibility.require(
                        envelope.requirements, agreement: agreement,
                        offered: AgentProtocolCompatibility.localOffer)
                } else if envelope.type != .error || !envelope.requiredCapabilities.isEmpty {
                    throw AgentProtocolCompatibility.Failure.invalidSession
                }
            }
            switch envelope.type {
            case .agentRegisterResponse:
                let message = try decodeInboundMessage(
                    envelope,
                    as: AgentRegisterResponseMessage.self,
                    wireByteCount: wireByteCount)
                try AgentProtocolCompatibility.require(
                    envelope.requirements, agreement: message.agreement,
                    offered: AgentProtocolCompatibility.localOffer)
                let expectedRegistrationGeneration = registrationGeneration
                if let sourceGeneration {
                    guard await websocketClient?.acceptRegistration(for: sourceGeneration) == true else { return }
                }
                await handleRegistrationResponse(message, registrationGeneration: expectedRegistrationGeneration)
            // No VM frames remain: reboot and restore became edge-nonces on the
            // desired entry at wire v34 (STR-151), joining capture and delete,
            // which became desired artifacts at v33 (STR-150).
            case .desiredState:
                let fabricRegistration = registrationGeneration
                let message = try decodeInboundMessage(
                    envelope,
                    as: DesiredStateMessage.self,
                    wireByteCount: wireByteCount)
                // Realize logical networks (per-project routers, SNAT uplinks)
                // before converging VMs, so a VM's switch and L3 gateway exist
                // before its NIC attaches (issue #342). Level-triggered and
                // idempotent, like the VM reconcile that follows.
                //
                // `metadataNetworks` is declared out here because the
                // guest-facing listeners below are driven from the same list,
                // after the reconciler has run.
                let healthSession = protocolAgreement?.inventorySessionID
                let derivations = try DesiredStateDerivations(
                    message: message,
                    localSandboxes: orphanedSandboxes.merging(managedSandboxes) { _, active in active })
                // Invalidate a stale suspension admission before network or
                // reconciliation work can suspend this message's caller.
                for desired in message.sandboxes.values {
                    await sandboxRuntime?.noteSandboxIdleControlPlane(desired)
                    await sandboxRuntime?.noteSandboxIntent(
                        sandboxId: desired.sandboxID, generation: desired.generation,
                        desiredRunning: desired.desiredStatus == .running)
                }
                let previousHealthSession = backendHealthSession
                let previousHealth = await networkService?.observedLoadBalancers()
                backendHealthSession = nil
                await configureFRR(
                    for: await networkService?.acceptedUplink(
                        message.optionalSiteUplink, networks: message.networks.values,
                        authoritative: message.networksAuthoritative) ?? message.optionalSiteUplink)
                // DNS zones (STR-39): nil means this agent is not the
                // topology authority — leave every managed `DNS` row
                // alone. Only an explicit list is an instruction.
                let dnsZones = message.optionalDnsZones?.values
                // A trace of its own (STR-463): one pass serves every network of
                // the sync, whichever requests changed them.
                let previousMemberships =
                    membershipRegistration == fabricRegistration
                    ? observedNetworkFabric.portMemberships : nil
                observedNetworkFabric = await withSpan("reconcile networks", context: .topLevel) { span in
                    let started = ContinuousClock.now
                    let fabric =
                        await networkService?.reconcileNetworks(
                            message.networks.values, authoritative: message.networksAuthoritative,
                            networkController: NetworkControllerTenure(message),
                            securityGroups: message.optionalSecurityGroups?.values,
                            portMemberships: derivations.portMemberships,
                            metadataNetworks: derivations.metadataNetworkIDs,
                            resolverNetworks: derivations.resolverNetworks,
                            dnsZones: dnsZones, siteUplink: message.optionalSiteUplink) ?? .noOpinion
                    if networkService != nil {
                        AgentTelemetry.recordBackendCall(
                            .network, operation: "reconcile", outcome: fabric.hasFailure ? .error : .ok,
                            elapsed: .now - started)
                    }
                    span.attributes["strato.networks"] = message.networks.values.count
                    if fabric.hasFailure { span.setStatus(.init(code: .error)) }
                    return fabric
                }
                if protocolAgreement?.inventorySessionID == healthSession {
                    backendHealthSession = healthSession
                }
                membershipRegistration = fabricRegistration
                if registrationGeneration == fabricRegistration,
                    inventorySessionID == protocolAgreement?.inventorySessionID
                {
                    await desiredStatePoller?.noteMembershipPass(
                        vms: message.vms.values, observations: observedNetworkFabric.portMemberships ?? [])
                }
                // One belt survives the version gates' retirement inside
                // `apply`: a nil `volumes` field skips the volume half
                // entirely, because misreading silence there destroys the only
                // copy of user data (STR-148). Snapshots carry the same nil
                // contract.
                await verifyMissingInventories(using: message)
                // Before the reconciler, which must already know which VMs a
                // live migration owns (STR-13).
                await applyLiveMigrations(message)
                await reconciler?.apply(message)
                if let healthSession, protocolAgreement?.inventorySessionID == healthSession,
                    let service = networkService as? NetworkServiceLinux
                {
                    await service.onBackendHealthChange { [weak self] ids in
                        await self?.queueBackendHealthReport(ids, session: healthSession)
                    }
                    // A pass may itself have picked up the transition. The
                    // next poll will see no difference in that case.
                    let before = previousHealthSession == healthSession ? previousHealth ?? [] : []
                    let changed = await service.changedBackendHealth(since: before)
                    if !changed.isEmpty { queueBackendHealthReport(changed, session: healthSession) }
                }
                // A membership-only refresh need not enqueue any VM work,
                // so there may be no convergence callback to publish it.
                if observedNetworkFabric.portMemberships != previousMemberships {
                    await observedStateTrigger?.signal()
                }
                // Revocations are durable tombstones. Apply them after this
                // sync's ordinary storage work has been enqueued.
                await applyCephCredentialRevocations(message)
                // The guest-facing listeners, after the reconciler rather than
                // beside the network reconcile above (STR-56). Both orderings
                // are needed and only this one has both: `reconcileNetworks`
                // has already realized the namespaces a listener binds in, and
                // `apply` has already written this sync's metadata to the store
                // the snapshot is built from. Driven off the same
                // `metadataNetworks` list, so there is no second derivation to
                // drift.
                await reconcileMetadataServers(networks: derivations.metadataNetworkIDs)
                // Firecracker has no listener reading `MetadataStore`: MMDS is
                // a snapshot held by each VMM. Refresh managed microVMs from
                // the generation-guarded store after `apply`, including
                // equal-generation metadata-only edits and withdrawals.
                await refreshFirecrackerMetadata(for: message.vms.values)
                await reconcileGuestCertificates(message)
                await cephCluster?.apply(message.optionalCephCluster)
                await cephObserver?.apply(message.optionalCephObserver)
                var gateway = message.optionalObjectStorage
                if let plan = gateway, !plan.canApply(with: protocolAgreement?.capabilities ?? []) {
                    gateway = nil
                    logger.error("Rejected object storage outside the gateway agreement")
                }
                await objectStorage?.apply(gateway, heardAt: heardAt)
                // Declarative agent self-update (issue #434), after the
                // reconciler so freshly enqueued work items are visible to the
                // precondition gate — the update only runs on a sync that
                // arrives with the lanes already drained.
                handleAgentUpdateReview(message.optionalAgentUpdateReview)
                handleHostSetupPermission(
                    message.optionalHostSetupPermission, desiredUpdate: message.optionalDesiredAgentUpdate)
                handlePreviewedAgentUpdate(message.optionalPreviewedAgentUpdate)
                await handleDesiredAgentUpdate(message.optionalDesiredAgentUpdate)
            case .consoleConnect:
                let message = try decodeInboundMessage(
                    envelope,
                    as: ConsoleConnectMessage.self,
                    wireByteCount: wireByteCount)
                await handleConsoleConnect(message)
            case .consoleDisconnect:
                let message = try decodeInboundMessage(
                    envelope,
                    as: ConsoleDisconnectMessage.self,
                    wireByteCount: wireByteCount)
                await handleConsoleDisconnect(message)
            case .consoleData:
                let message = try decodeInboundMessage(
                    envelope,
                    as: ConsoleDataMessage.self,
                    wireByteCount: wireByteCount)
                await handleConsoleData(message)
            // Guest exec sessions (STR-78).
            case .guestExecStart:
                let message = try decodeInboundMessage(
                    envelope,
                    as: GuestExecStartMessage.self,
                    wireByteCount: wireByteCount)
                await handleGuestExecStart(message, sourceGeneration: sourceGeneration)
            case .guestExecInput:
                let message = try decodeInboundMessage(
                    envelope,
                    as: GuestExecInputMessage.self,
                    wireByteCount: wireByteCount)
                await handleGuestExecInput(message)
            case .guestExecResize:
                let message = try decodeInboundMessage(
                    envelope,
                    as: GuestExecResizeMessage.self,
                    wireByteCount: wireByteCount)
                await handleGuestExecResize(message)
            case .guestExecClose:
                let message = try decodeInboundMessage(
                    envelope,
                    as: GuestExecCloseMessage.self,
                    wireByteCount: wireByteCount)
                await handleGuestExecClose(message)
            case .guestExecRecordedAck:
                let message = try envelope.decode(as: GuestExecRecordedAckMessage.self)
                await handleGuestExecRecordedAck(message)
            // Byte streams into sandboxes (STR-318).
            case .sandboxStreamOpen:
                let message = try decodeInboundMessage(
                    envelope, as: SandboxStreamOpenMessage.self, wireByteCount: wireByteCount)
                await handleSandboxStreamOpen(message, sourceGeneration: sourceGeneration)
            case .sandboxStreamData:
                let message = try decodeInboundMessage(
                    envelope, as: SandboxStreamDataMessage.self, wireByteCount: wireByteCount)
                await sandboxStreams.receive(message)
            case .sandboxStreamWindow:
                let message = try decodeInboundMessage(
                    envelope, as: SandboxStreamWindowMessage.self, wireByteCount: wireByteCount)
                await sandboxStreams.receive(message)
            case .sandboxStreamClose:
                let message = try decodeInboundMessage(
                    envelope, as: SandboxStreamCloseMessage.self, wireByteCount: wireByteCount)
                await sandboxStreams.close(message)
            // No sandbox lifecycle frames remain either: `sandbox_restore`
            // became `DesiredSandboxState.restore` at wire v34 (STR-151), and
            // capture/delete/export became desired artifacts at v33 (STR-150).
            // No volume frames remain: create/delete/attach/detach/resize/clone
            // became desired state at wire v31 (STR-148), `volume_info` was
            // deleted at v32 as a read that was never an action (STR-149), and
            // both snapshot verbs became desired artifacts at v33 (STR-150).
            case .success:
                // ACK to an agent-initiated request (including every heartbeat).
                // It needs no action; the transport record already carries its
                // type, request id and size without exposing `message`.
                _ = try decodeInboundMessage(
                    envelope,
                    as: SuccessMessage.self,
                    wireByteCount: wireByteCount)
            case .error:
                let message = try decodeInboundMessage(
                    envelope,
                    as: ErrorMessage.self,
                    wireByteCount: wireByteCount)
                await handleErrorResponse(message)
            default:
                logger.warning("Received unknown message type: \(envelope.type)")
            }
        } catch {
            WireMessageLogger.logMessageHandlingFailure(envelope: envelope, logger: logger)
            if envelope.type == .agentRegisterResponse, let continuation = takeRegistrationContinuation() {
                continuation.resume(
                    throwing: AgentError.registrationRejected(
                        "Control plane registration response has an invalid protocol agreement"))
            }
        }
    }

    /// Applies append-only Ceph credential tombstones from one desired-state
    /// sync. Each cleanup is independent so one failure cannot block unrelated
    /// desired state or a different credential's retry.
    func applyCephCredentialRevocations(_ message: DesiredStateMessage) async {
        guard let storageBackends, !message.cephCredentialRevocations.values.isEmpty else { return }

        let activeStorages =
            message.volumes.values.map(\.storage)
            + message.snapshots.values.compactMap { $0.optionalVolumeStorage }
        let activeAttachments = message.vms.values.flatMap { vm in
            vm.spec.volumes.values.compactMap { $0.optionalAttachment }
        }

        for revocation in message.cephCredentialRevocations.values {
            guard let clusterId = UUID(uuidString: revocation.clusterID),
                let credentialId = UUID(uuidString: revocation.credentialID)
            else { continue }
            guard
                !StorageBackendRegistry.referencesCredential(
                    clusterId: clusterId, credentialId: credentialId,
                    storages: activeStorages, attachments: activeAttachments)
            else {
                logger.warning(
                    "Deferring Ceph credential revocation because this sync still references it",
                    metadata: [
                        "clusterId": .string(clusterId.uuidString),
                        "credentialId": .string(credentialId.uuidString),
                    ])
                continue
            }

            var runtimeCleanupSucceeded = true
            do {
                try await storageBackends.revokeCephCredential(
                    clusterId: clusterId, credentialId: credentialId,
                    activeStorages: activeStorages, activeAttachments: activeAttachments)
            } catch {
                runtimeCleanupSucceeded = false
                logger.error(
                    "Ceph credential cleanup failed and will retry on the next desired-state sync",
                    metadata: [
                        "clusterId": .string(clusterId.uuidString),
                        "credentialId": .string(credentialId.uuidString),
                    ])
            }

            desiredVolumeStates = desiredVolumeStates.filter { _, desired in
                guard case .ceph(let ceph) = desired.storage.value else { return true }
                return ceph.configuration.clusterID != clusterId.uuidString
                    || ceph.configuration.credentialID != credentialId.uuidString
            }

            if snapshotInventoryUnreadable {
                logger.error(
                    "Ceph credential was denied but snapshot records remain unreadable and could not be scrubbed",
                    metadata: [
                        "clusterId": .string(clusterId.uuidString),
                        "credentialId": .string(credentialId.uuidString),
                    ])
                continue
            }
            let scrubbed = SnapshotRecordCredentialScrubber.removing(
                clusterId: clusterId, credentialId: credentialId, from: snapshotRecords)
            if scrubbed != snapshotRecords {
                guard snapshotRecordStore.save(scrubbed) else {
                    logger.error(
                        "Ceph credential was denied but snapshot records could not be scrubbed",
                        metadata: [
                            "clusterId": .string(clusterId.uuidString),
                            "credentialId": .string(credentialId.uuidString),
                        ])
                    continue
                }
                snapshotRecords = scrubbed
            }

            if runtimeCleanupSucceeded {
                logger.info(
                    "Applied permanent Ceph credential revocation",
                    metadata: [
                        "clusterId": .string(clusterId.uuidString),
                        "credentialId": .string(credentialId.uuidString),
                    ])
            }
        }
    }

    /// Resolves VM network attachments before hypervisor drivers run and tears
    /// them down after VMs are deleted. Rebuilt per use because `networkService`
    /// is only set once the agent has started.
    var networkOrchestrator: NetworkOrchestrator {
        NetworkOrchestrator(networkService: networkService, logger: logger)
    }

    /// Get the hypervisor service for a VM based on its type. A missing
    /// registry entry means no driver for that backend runs on this host
    /// (e.g. Firecracker on macOS). No silent fallback to another driver: the
    /// scheduler should never place such a VM here, so surface the mismatch
    /// as an error instead of booting the VM under a different hypervisor
    /// than requested.
    func getHypervisorService(for hypervisorType: HypervisorType) -> (any HypervisorService)? {
        guard let service = hypervisorServices[hypervisorType] else {
            logger.error(
                "No \(hypervisorType.displayName) driver on this host; rejecting request for unsupported hypervisor"
            )
            return nil
        }
        return service
    }

    /// Get the hypervisor service for an existing VM
    func getHypervisorServiceForVM(vmId: String) -> (any HypervisorService)? {
        guard let entry = managedVMs[vmId] ?? orphanedVMs[vmId] else {
            // No silent QEMU fallback: routing a VM to a backend that never created
            // it can only yield misleading vmNotFound errors (or operate on the
            // wrong VM). An unknown vmId means this agent has no record of the VM.
            logger.error(
                "No hypervisor backend recorded for VM; rejecting operation", metadata: ["strato.vm.id": .string(vmId)])
            return nil
        }
        return getHypervisorService(for: entry.hypervisorType)
    }

    /// Persists managed + orphaned workloads (VMs and sandboxes) to the on-disk
    /// manifest so they can be detected as orphaned after an agent restart.
    /// Orphaned entries are carried over (active entries win on ID collision)
    /// so a second restart still knows about them.
    ///
    /// A write failure does not fail the operation that triggered it — the
    /// hypervisor-level change has already happened, so failing the response
    /// would diverge control-plane state from reality worse than a stale
    /// manifest does. Instead the failure is flagged and the write retried on
    /// every heartbeat (each write covers the full VM set, so one success
    /// heals all missed updates). The stale manifest only matters if the agent
    /// restarts before a retry succeeds.
    @discardableResult
    func persistManifest() -> Bool {
        // Never write over a manifest we could not read (STR-138). The first
        // write after a failed load is what turns "unreadable, but the bytes
        // are still there" into an unrecoverable loss — and what it would
        // write is the empty in-memory set, i.e. a confident claim that this
        // host runs nothing. There is nothing worth persisting in that state
        // anyway: the agent converges nothing while quarantined.
        if let failure = manifestReadFailure {
            logger.warning(
                "Refusing to write the VM manifest: the existing file could not be read and must not be overwritten",
                metadata: [
                    "path": .string(failure.path),
                    "preservedCopy": .string(failure.preservedCopyPath ?? "none"),
                ])
            return false
        }

        // One flat map for every workload kind; ids cannot collide across kinds
        // (both sides are UUIDs minted by the control plane), so the only real
        // collisions are orphaned-vs-active within a kind — active wins.
        var manifest = orphanedVMs.merging(managedVMs) { _, active in active }
        manifest.merge(orphanedSandboxes.merging(managedSandboxes) { _, active in active }) { _, sandbox in sandbox }
        // Quarantined entries are re-emitted exactly as they were read: their
        // routing field is what a build that understands them needs, and this
        // one rewriting it in a shape it prefers would destroy that.
        capacityManifestRevision &+= 1
        let saved = manifestStore.save(manifest, preserving: quarantinedWorkloads)
        manifestPersistFailed = !saved
        return saved
    }

    /// Fold a manifest read into the agent's view of the host.
    ///
    /// These outcomes are different facts, and the whole point of
    /// STR-138 is that they stay that way: a fresh host has nothing on it, a
    /// loaded manifest names what a previous incarnation was running, and an
    /// unreadable one means the contents are unknown — which must never be
    /// spelled the same way as "empty".
    func applyManifestLoad(_ load: ManifestLoad) async {
        switch load {
        case .absent:
            manifestAbsent = true
            quarantineMissingManifest("is missing; waiting for independent host and control-plane inventory")

        case .fresh:
            manifestAbsent = false
            manifestReadFailure = nil

        case .loaded(var entries, let quarantined):
            manifestAbsent = false
            manifestReadFailure = nil
            quarantinedWorkloads = quarantined
            // STR-366: an edge intent still on disk means a reboot or restore
            // was in flight, or its acknowledgement never became durable. This
            // agent cannot tell which, so it is read as applied rather than
            // risk rewinding or restarting the guest a second time.
            var recoveredIntents: [String] = []
            for id in entries.keys.sorted() where managedVMs[id] == nil && managedSandboxes[id] == nil {
                guard let recovered = entries[id]?.recoveringEdgeIntent() else { continue }
                entries[id] = recovered
                recoveredIntents.append(id)
            }
            if !recoveredIntents.isEmpty {
                logger.warning(
                    "Treating \(recoveredIntents.count) unacknowledged reboot or restore(s) as applied; they may not have completed before the agent stopped",
                    metadata: ["workloadIds": .string(recoveredIntents.joined(separator: ","))])
            }
            reserveVsockCIDs(entries: entries, quarantined: quarantined)
            await reserveSandboxJailUIDs(entries: entries, quarantined: quarantined)
            // Anything already managed by *this* incarnation stays managed: a
            // recovery re-read must not demote live workloads to orphans.
            var recovered: [String] = []
            for (id, entry) in entries where managedVMs[id] == nil && managedSandboxes[id] == nil {
                if entry.kind == .sandbox {
                    orphanedSandboxes[id] = entry
                } else {
                    orphanedVMs[id] = entry
                }
                recovered.append(id)
            }
            if !recovered.isEmpty {
                logger.warning(
                    "Found \(recovered.count) workload(s) managed before restart; their processes are now unmanaged but their resources stay reserved",
                    metadata: ["workloadIds": .string(recovered.sorted().joined(separator: ","))])
            }

        case .unreadable(let failure):
            manifestAbsent = false
            // The store has already logged this loudly and preserved a copy.
            manifestReadFailure = failure
        }
    }

    /// Restore the whole host UID namespace before any create. Quarantined
    /// entries participate because their process may still be running even
    /// though this build cannot route it.
    func reserveSandboxJailUIDs(
        entries: [String: VMManifestEntry], quarantined: [String: QuarantinedManifestEntry]
    ) async {
        for refusal in sandboxJailUIDs.reserveAll(entries: entries, quarantined: quarantined) {
            logSandboxJailUIDRefusal(
                sandboxId: refusal.sandboxId, uid: refusal.uid, reason: refusal.reason)
        }

        let claims: [(id: String, uid: UInt32)] =
            entries.compactMap { id, entry in entry.jailUID.map { (id, $0) } }
            + quarantined.compactMap { id, entry in entry.jailUID.map { (id, $0) } }

        // On the initial load the concrete runtime does not exist yet and
        // receives `sandboxJailUIDs` by value during construction. This branch
        // covers a later recovery read after an unreadable manifest.
        if let sandboxRuntime {
            for claim in claims.sorted(by: { $0.id < $1.id }) {
                _ = await sandboxRuntime.reserveJailUID(claim.uid, for: claim.id)
            }
        }
    }

    func logSandboxJailUIDRefusal(
        sandboxId: String, uid: UInt32, reason: SandboxJailUIDReservation
    ) {
        switch reason {
        case .conflict(let holder):
            logger.error(
                "Two sandbox manifest claims share one jail UID; the identity remains poisoned until every claimant is removed, and each sandbox must be re-created with its own allocation",
                metadata: [
                    "jailUID": .stringConvertible(uid),
                    "holder": .string(holder),
                    "strato.sandbox.id": .string(sandboxId),
                ])
        case .notAssignable:
            logger.error(
                "Ignoring an unusable root or uid_t(-1) sandbox jail manifest claim",
                metadata: [
                    "jailUID": .stringConvertible(uid),
                    "strato.sandbox.id": .string(sandboxId),
                ])
        case .reserved, .unchanged:
            break
        }
    }

    /// Re-claim every vsock CID the manifest records, so an agent that just
    /// started cannot hand a running VM's CID to a new one (STR-72).
    ///
    /// Quarantined entries are claimed too. This build cannot route them, but
    /// something is running under them, and a CID is exactly the kind of fact
    /// worth honoring from an entry that is otherwise unreadable — the whole
    /// reason the entry is kept is that its workload is still consuming host
    /// resources, and this is one of them.
    ///
    /// A conflict means the manifest itself lists one CID twice, which this
    /// agent cannot repair: both VMs may be running, and a running VM's CID is
    /// programmed into the host kernel, not into anything the agent can
    /// rewrite. It is logged at error and the loser keeps no allocation — the
    /// CID stays reserved by the winner either way, so nothing new can take it,
    /// and the duplicate stays in the manifest (and re-logs on every start)
    /// until that VM is re-created, which is what the message asks for.
    ///
    /// The reserving itself lives in `VsockCIDAllocator.reserveAll`, where it
    /// is unit-testable; this is only the reporting.
    func reserveVsockCIDs(
        entries: [String: VMManifestEntry], quarantined: [String: QuarantinedManifestEntry]
    ) {
        for refusal in vsockCIDs.reserveAll(entries: entries, quarantined: quarantined) {
            switch refusal.reason {
            case .conflict(let holder):
                logger.error(
                    "Two workloads in the VM manifest claim one vsock context ID; the later one keeps no allocation and must be re-created to get its own",
                    metadata: [
                        "vsockCID": .stringConvertible(refusal.cid),
                        "holder": .string(holder),
                        "workloadId": .string(refusal.workloadId),
                    ])
            case .notAssignable:
                logger.error(
                    "Ignoring an unusable vsock context ID in the VM manifest; the workload keeps no allocation",
                    metadata: [
                        "vsockCID": .stringConvertible(refusal.cid),
                        "workloadId": .string(refusal.workloadId),
                    ])
            case .reserved, .unchanged:
                continue  // not a refusal; `reserveAll` never reports these
            }
        }
    }

    /// Give back a vsock CID whose VM is gone from the manifest (STR-72).
    ///
    /// Called from every path that removes a VM's entry, including the ones
    /// that find it already absent: the manifest is what makes an allocation
    /// durable, so an allocation nothing in the manifest refers to is a leak
    /// and releasing it is always right.
    func releaseVsockCID(_ vmId: String) {
        guard let cid = vsockCIDs.release(vmId) else { return }
        if let vmGuestIdentity, let id = UUID(uuidString: vmId) { Task { await vmGuestIdentity.remove(vmID: id) } }
        logger.debug(
            "Released vsock context ID", metadata: ["strato.vm.id": .string(vmId), "vsockCID": .stringConvertible(cid)])
    }

    /// Re-read a manifest that was unreadable, so a transient cause — a
    /// storage volume that mounted late, an EIO, a permissions fix — clears
    /// the quarantine without an agent restart.
    ///
    /// Only a successful *read* clears it. A manifest that has since vanished
    /// reads as `.absent`, and a missing file is not evidence of an empty host:
    /// somebody deleted it. Accepting that would hand every running guest's
    /// capacity straight back to the scheduler, so deciding this host is empty
    /// requires independent corroboration; restarting alone is not proof.
    func retryManifestLoadIfQuarantined() async {
        guard manifestReadFailure != nil else { return }
        let load = manifestStore.load()
        guard case .loaded = load else { return }

        await applyManifestLoad(load)
        logger.warning(
            "VM manifest became readable again; this host is no longer quarantined and will converge and advertise capacity normally"
        )
    }

    /// Self-update (issue #434): converge on the desired agent build carried by
    /// the sync — download, verify, swap, restart — gated on local
    /// preconditions. Since wire v28 this is the only update path there is: an
    /// operator's "update now" reaches the agent as this same field, assigned
    /// by the control plane rather than dispatched as a command, so the
    /// preconditions below hold for it too. Level-triggered: a blocked update
    /// is re-evaluated on every sync and the current reason is reported back on
    /// observed-state reports; a failed artifact is retried only once somebody
    /// assigns the update again.
    func handleDesiredAgentUpdate(
        _ update: DesiredAgentUpdate?, reportWorkloadStatus: Bool = true, updater: AgentUpdater? = nil
    ) async {
        guard let update else {
            // No opinion from the control plane (rollout not reached us,
            // auto-update off, or an older control plane). Clear any stale
            // status so a withdrawn rollout stops surfacing old reasons.
            autoUpdateStatus = nil
            return
        }
        guard !updateRestartPending else { return }
        guard update.targetVersion != BuildInfo.version else {
            // Already converged; the control plane's canonical comparison
            // normally stops the field before this, so this is a cheap no-op
            // guard against redundant syncs racing the restart.
            autoUpdateStatus = nil
            return
        }
        let artifact = update.sha256.lowercased()
        if let attempted = attemptedAutoUpdateArtifacts[artifact], update.assignedAtMs <= attempted {
            // Keep the failure status recorded at attempt time; the control
            // plane halts the rollout on it rather than waiting out silence.
            return
        }

        // Restarting mid-convergence is equally disruptive for either
        // workload kind, so the gate counts VM and sandbox items alike.
        var inFlightReconcileItems = 0
        if let reconciler {
            inFlightReconcileItems += await reconciler.inFlightWorkloads(kind: .vm).count
            inFlightReconcileItems += await reconciler.inFlightWorkloads(kind: .sandbox).count
        }
        let conditions = AutoUpdateGate.Conditions(
            installMode: configuration.installMode,
            inFlightReconcileItems: inFlightReconcileItems,
            liveMigrations: await liveMigrations?.observed.count ?? 0
        )
        if let reason = AutoUpdateGate.blockedReason(conditions) ?? reasonToWaitForLastUpdate() {
            let status = ObservedAgentUpdateStatus(
                targetVersion: update.targetVersion,
                disposition: ObservedAgentUpdateStatus.dispositionBlocked,
                reason: reason,
                assignedAtMs: update.optionalAssignedAtMs
            )
            let changed = autoUpdateStatus != status
            autoUpdateStatus = status
            if changed {
                logger.notice(
                    "Desired agent update is blocked",
                    metadata: [
                        "targetVersion": .string(update.targetVersion),
                        "reason": .string(reason),
                    ])
                if reportWorkloadStatus { await sendObservedStateReport() }
            }
            return
        }

        logger.notice(
            "Converging on desired agent update",
            metadata: [
                "targetVersion": .string(update.targetVersion),
                "currentVersion": .string(BuildInfo.version),
                // Redacted: the URL's query string may be a presigned credential.
                "artifactURL": .string(update.redactedArtifactURL),
            ])
        attemptedAutoUpdateArtifacts[artifact] = update.assignedAtMs

        let outcome: AgentUpdateOutcome
        do {
            let updater = if let updater { updater } else { await makeAgentUpdater(for: update) }
            outcome = try await updater.applyUpdate(
                artifactURL: update.artifactURL,
                sha256: update.sha256,
                artifactKind: update.artifactKind,
                tarballMember: update.optionalTarballMember
            )
        } catch {
            let reason = (error as? AgentUpdateError)?.description ?? "\(error)"
            logger.error(
                "Desired agent update failed",
                metadata: [
                    "targetVersion": .string(update.targetVersion),
                    "error": .string(reason),
                ])
            autoUpdateStatus = ObservedAgentUpdateStatus(
                targetVersion: update.targetVersion,
                disposition: ObservedAgentUpdateStatus.dispositionFailed,
                reason: reason,
                assignedAtMs: update.optionalAssignedAtMs
            )
            // Push the failure immediately so the rollout halts on the real
            // error instead of waiting out its health budget.
            if reportWorkloadStatus { await sendObservedStateReport() }
            return
        }

        updateRestartPending = true
        autoUpdateStatus = nil
        // Shut down from a separate task (this handler runs on the inbound
        // pipeline that the shutdown tears down), then launchAgent exits with
        // the restart code for the supervisor. The new binary proves the update
        // by re-registering with its version.
        logger.notice(
            "Desired agent update applied; shutting down for supervisor restart",
            metadata: [
                "targetVersion": .string(update.targetVersion),
                "binaryPath": .string(outcome.binaryPath),
                "previousBinaryPath": .string(outcome.previousBinaryPath),
            ])
        Task {
            try? await Task.sleep(for: .seconds(1))
            await self.requestShutdown()
        }
    }

    // The agent sends no `success`/`error` frames at all since STR-152.
    // `sendSuccess` had already lost its last caller when the imperative verbs
    // converted, and `sendError`'s two remaining console call sites wrote into
    // a control plane with nothing to correlate against, so both were dropped
    // rather than left as protocol symmetry that delivers nothing. Console
    // failures route as `ConsoleDisconnectedMessage`, keyed by `sessionId`.

    /// Send a VM log message to the control plane for storage in Loki
    func sendVMLog(
        vmId: String,
        level: VMLogLevel,
        eventType: VMEventType,
        message: String,
        operation: String? = nil
    ) async {
        let logMessage = VMLogMessage(
            vmId: vmId,
            level: level,
            source: .agent,
            eventType: eventType,
            message: message,
            operation: operation
        )
        do {
            try await websocketClient?.sendMessage(logMessage)
        } catch {
            logger.error("Failed to send VM log: \(error)")
        }
    }

    // MARK: - Console Message Handlers

    /// Report a console that could not be opened.
    ///
    /// One frame, not two: this used to also send a correlated `ErrorMessage`,
    /// which never reached the browser — console connects are fire-and-forget,
    /// so the control plane had no pending request to match a `requestId`
    /// against and dropped it (and since STR-152 has no correlation at all).
    /// `ConsoleDisconnectedMessage` is a stream event keyed by `sessionId`,
    /// which does route, and is what stops the tab waiting on a console that is
    /// never going to open.
    func failConsoleConnect(_ message: ConsoleConnectMessage, reason: String) async {
        await sendConsoleDisconnected(vmId: message.vmID, sessionId: message.sessionID, reason: reason)
    }

    /// Reported for a serial session evicted by a newer one on the same VM. It
    /// is the same text the control plane shows when it supersedes the session
    /// itself, so whichever notice the browser sees reads the same.
    static let consoleSupersededReason =
        "This console was opened in another session; it is now connected there"

    /// Tell the control plane a console session is over, and why, so it can
    /// close the browser's socket instead of leaving it attached to nothing.
    func sendConsoleDisconnected(vmId: String, sessionId: String, reason: String) async {
        do {
            try await websocketClient?.sendMessage(
                ConsoleDisconnectedMessage(vmId: vmId, sessionId: sessionId, reason: reason))
        } catch {
            logger.error("Failed to send console disconnected message: \(error)")
        }
    }

    func handleConsoleConnect(_ message: ConsoleConnectMessage) async {
        let stream = message.stream
        logger.info(
            "Console connect request received",
            metadata: [
                "strato.vm.id": .string(message.vmID),
                "strato.session.kind": .string("console"), "strato.session.id": .string(message.sessionID),
                "strato.request.id": .string(message.requestID),
                "stream": .string(stream.protocolValue),
            ])

        guard let service = getHypervisorServiceForVM(vmId: message.vmID) else {
            logger.error(
                "Hypervisor service not available for console connect",
                metadata: ["strato.vm.id": .string(message.vmID)])
            await failConsoleConnect(message, reason: "Hypervisor service not available for VM")
            return
        }

        // Try serial socket first, then fall back to virtio-console if connect fails.
        logger.debug("Looking up console endpoint", metadata: ["strato.vm.id": .string(message.vmID)])
        let endpoint: ConsoleEndpoint?
        do {
            endpoint = try await service.consoleEndpoint(vmId: message.vmID)
        } catch {
            logger.error(
                "Console not available",
                metadata: [
                    "strato.vm.id": .string(message.vmID),
                    "error": .string(error.localizedDescription),
                ])
            await failConsoleConnect(
                message,
                reason: "Console not available for VM \(message.vmID): \(error.localizedDescription)")
            return
        }

        // The text console has two candidate sockets and tries them in order;
        // the graphics console has exactly one and no fallback, because serial
        // bytes are not an RFB stream — handing them to noVNC would hang its
        // handshake instead of reporting anything (issue #566).
        let candidatePaths: [String]
        switch stream {
        case .serial:
            candidatePaths = [endpoint?.serialSocketPath, endpoint?.consoleSocketPath].compactMap { $0 }
            guard !candidatePaths.isEmpty else {
                logger.error(
                    "No console socket found (tried serial and virtio-console)",
                    metadata: ["strato.vm.id": .string(message.vmID)])
                await failConsoleConnect(message, reason: "Console socket not found for VM \(message.vmID)")
                return
            }
        case .vnc:
            guard let vncPath = endpoint?.vncSocketPath else {
                logger.error("No VNC socket found", metadata: ["strato.vm.id": .string(message.vmID)])
                // The display device is fixed in the QEMU process's arguments,
                // so this is not something a restart fixes — say so rather than
                // leaving the operator to guess.
                await failConsoleConnect(
                    message,
                    reason: "VM \(message.vmID) has no graphics console: it was created without a display. "
                        + "Recreate the VM with the display enabled.")
                return
            }
            candidatePaths = [vncPath]
        case .unspecified, .UNRECOGNIZED:
            await failConsoleConnect(message, reason: "Unsupported console stream")
            return
        }

        guard let consoleManager = consoleSocketManager else {
            logger.error("Console manager not available")
            await failConsoleConnect(message, reason: "Console manager not available")
            return
        }

        // Clean up existing sessions on *this* stream to prevent stale data
        // routing. Scoped by stream so opening the graphics console does not
        // tear down a serial session on the same VM, or the reverse.
        //
        // Not done for VNC at all: QEMU multiplexes RFB clients on one socket,
        // so two viewers of the same framebuffer is a supported case rather
        // than a stale one.
        //
        // The serial console has one owner (STR-330): the newest session
        // supersedes the rest, and each superseded session is reported as
        // disconnected with the reason, so its browser learns that ownership
        // moved instead of watching a terminal that silently stopped. The
        // control plane removes superseded sessions on its side too; this
        // report reaches it either way, and is harmless when it already has.
        if stream != .vnc {
            let existingSessions = await consoleManager.getSessionsForVM(vmId: message.vmID, stream: stream)
            if !existingSessions.isEmpty {
                logger.info(
                    "Superseding existing console sessions for VM",
                    metadata: [
                        "strato.vm.id": .string(message.vmID),
                        "stream": .string(stream.protocolValue),
                        "sessionCount": .stringConvertible(existingSessions.count),
                    ])
                let superseded = await consoleManager.disconnectAllForVM(vmId: message.vmID, stream: stream)
                for sessionId in superseded where sessionId != message.sessionID {
                    await sendConsoleDisconnected(
                        vmId: message.vmID, sessionId: sessionId, reason: Self.consoleSupersededReason)
                }
            }
        }

        var connectedPath: String?
        var lastError: Error?

        for candidatePath in candidatePaths {
            do {
                try await consoleManager.connect(
                    vmId: message.vmID, sessionId: message.sessionID, stream: stream, socketPath: candidatePath)
                connectedPath = candidatePath
                logger.debug(
                    "Connected to console socket",
                    metadata: ["stream": .string(stream.protocolValue), "socketPath": .string(candidatePath)])
                break
            } catch {
                lastError = error
                logger.warning(
                    "Failed to connect to console socket",
                    metadata: [
                        "strato.vm.id": .string(message.vmID),
                        "strato.session.kind": .string("console"), "strato.session.id": .string(message.sessionID),
                        "socketPath": .string(candidatePath),
                        "error": .string(error.localizedDescription),
                    ])
            }
        }

        guard connectedPath != nil else {
            let errorMessage = "Failed to connect to console: \(lastError?.localizedDescription ?? "unknown error")"
            await failConsoleConnect(message, reason: errorMessage)
            logger.error(
                "Failed to connect to console",
                metadata: [
                    "strato.vm.id": .string(message.vmID),
                    "strato.session.kind": .string("console"), "strato.session.id": .string(message.sessionID),
                    "error": .string(lastError?.localizedDescription ?? "unknown"),
                ])
            return
        }

        // Send connected confirmation
        let connectedMessage = ConsoleConnectedMessage(
            requestId: message.requestID,
            vmId: message.vmID,
            sessionId: message.sessionID
        )
        do {
            try await websocketClient?.sendMessage(connectedMessage)
        } catch {
            logger.error("Failed to send console connected message: \(error)")
        }

        logger.info(
            "Console connected",
            metadata: [
                "strato.vm.id": .string(message.vmID),
                "strato.session.kind": .string("console"),
                "strato.session.id": .string(message.sessionID),
                "socketPath": .string(connectedPath ?? "unknown"),
            ])
    }

    func handleConsoleDisconnect(_ message: ConsoleDisconnectMessage) async {
        logger.info(
            "Console disconnect request",
            metadata: [
                LogMetadata.Key.vmID: .string(message.vmID),
                "sessionId": .string(message.sessionID),
            ])

        guard let consoleManager = consoleSocketManager else {
            // No manager means no session to tear down, so the disconnect the
            // browser asked for has already happened. Confirm it on the stream
            // rather than on a correlated `error` nothing reads (STR-152) —
            // otherwise the tab waits out a socket that will never close.
            await sendConsoleDisconnected(
                vmId: message.vmID, sessionId: message.sessionID, reason: "Console manager not available")
            return
        }

        await consoleManager.disconnect(sessionId: message.sessionID)

        // Send disconnected confirmation
        let disconnectedMessage = ConsoleDisconnectedMessage(
            requestId: message.requestID,
            vmId: message.vmID,
            sessionId: message.sessionID,
            reason: "User requested disconnect"
        )
        do {
            try await websocketClient?.sendMessage(disconnectedMessage)
        } catch {
            logger.error("Failed to send disconnected message: \(error)")
        }

        logger.info(
            "Console disconnected",
            metadata: [
                "strato.vm.id": .string(message.vmID),
                "strato.session.kind": .string("console"), "strato.session.id": .string(message.sessionID),
            ])
    }

    func handleConsoleData(_ message: ConsoleDataMessage) async {
        // User input from frontend - write to console socket
        guard let consoleManager = consoleSocketManager else {
            logger.warning("Console manager not available for data write")
            return
        }

        guard message.hasData else {
            logger.warning("Console data frame omitted bytes")
            return
        }

        do {
            try await consoleManager.write(sessionId: message.sessionID, data: message.data)
        } catch {
            logger.error(
                "Failed to write to console",
                metadata: [
                    "strato.session.kind": .string("console"), "strato.session.id": .string(message.sessionID),
                    "error": .string(error.localizedDescription),
                ])
        }
    }

    /// Called by ConsoleSocketManager when data arrives from VM console
    func sendConsoleData(vmId: String, sessionId: String, data: Data) async {
        let message = ConsoleDataMessage(
            vmId: vmId,
            sessionId: sessionId,
            rawData: data
        )
        do {
            try await websocketClient?.sendMessage(message)
        } catch {
            logger.error("Failed to send console data: \(error)")
        }
    }

    // MARK: - Guest Exec Message Handlers (STR-78)

    /// Start the pumps that drain the runtime's exec events and workload log
    /// lines into outbound WebSocket messages. Idempotent.
    func startSandboxPumps() {
        guard !sandboxPumpsStarted else { return }
        sandboxPumpsStarted = true
        let events = sandboxExecEvents
        loops.sandboxPumps.start { [weak self] in
            for await (sessionId, kind, event) in events {
                await self?.sendGuestExecEvent(
                    sessionId: sessionId, resourceKind: kind, event: event)
            }
        }
        let lines = sandboxLogLines
        loops.sandboxPumps.start { [weak self] in
            for await _ in lines.notifications {
                // One active line outside the byte-bounded queue, even if
                // the WebSocket send stalls. Pressure sheds telemetry only.
                for (sandboxId, stream, line) in lines.drain(maxCount: 1) {
                    guard !Task.isCancelled, let self else { return }
                    await self.sendSandboxLogLine(sandboxId: sandboxId, stream: stream, line: line)
                }
            }
        }
    }

    // MARK: - Hypervisor lifecycle events (STR-135)

    /// Attach to every backend that pushes lifecycle transitions and start it.
    /// Idempotent.
    ///
    /// Routed through the driver registry rather than a downcast to
    /// `LibvirtService`, for the same reason `refreshGuestInfoCacheIfDue` is:
    /// which backend a VM runs under is not this loop's business. A backend
    /// with nothing to push (Firecracker, the mock, and every
    /// backend on macOS) reports nil and is skipped before a task is spawned or
    /// its subscription is ever started.
    func startLifecycleObservation() async {
        if observedStateTrigger == nil {
            observedStateTrigger = CoalescingTrigger(
                interval: CoalescingTrigger.observedStateInterval, logger: logger
            ) { [weak self] in
                await self?.sendObservedStateReport()
            }
        }
        for (type, service) in hypervisorServices {
            guard !lifecyclePumpedTypes.contains(type), let changes = service.lifecycleChanges else { continue }

            // The slot is claimed *before* the first suspension, which is what
            // makes the idempotence above real rather than incidental: the
            // guard is read and written in one actor step, so two concurrent
            // callers cannot both pass it and attach two iterators to one
            // `AsyncStream`, which is single-consumer and would split the
            // events arbitrarily between them. `LibvirtService.connecting`
            // exists for the same reason one file over.
            //
            // Pumping before the subscription starts loses nothing: the stream
            // is created in the driver's `init` and buffered, so anything
            // yielded in the gap either way is held for whoever attaches.
            lifecyclePumpedTypes.insert(type)
            loops.lifecyclePumps.start { [weak self] in
                for await change in changes {
                    await self?.handleLifecycleChange(change, from: type)
                }
            }
            await service.startObservingLifecycle()
            logger.info(
                "Observing hypervisor lifecycle events",
                metadata: ["hypervisor": .string(type.protocolValue)])
        }
    }

    /// Turn one pushed transition into a request for an observed-state report.
    ///
    /// The change itself is never applied to anything: the report the trigger
    /// schedules re-reads every VM, which is what `ObservedStateReport`'s
    /// full-list semantics require and what keeps events an accelerant rather
    /// than a second, racing source of truth.
    func handleLifecycleChange(_ change: VMLifecycleChange, from type: HypervisorType) async {
        // Before registration there is no agent id to send a report under,
        // and the post-registration baseline report covers whatever happened
        // in the meantime.
        guard assignedAgentID != nil else { return }

        // And not while the socket is down. `assignedAgentID` is set once at
        // registration and never cleared, so it does not answer this on its
        // own — without the second check a guest that flaps during a
        // control-plane outage would drive a full O(VMs) re-reading of the host
        // every coalescing window, for a report that can only throw
        // `notConnected`. Reconnection re-registers, and registration sends the
        // baseline report that covers the gap.
        guard await websocketClient?.isConnected == true else { return }

        switch change {
        case .vm(let id, let reason):
            logger.debug(
                "Hypervisor reported a VM lifecycle transition",
                metadata: [
                    "hypervisor": .string(type.protocolValue),
                    "strato.vm.id": .string(id),
                    "event": .string(reason),
                ])
        case .resynchronize(let reason):
            logger.debug(
                "Hypervisor asked for a full re-reading",
                metadata: [
                    "hypervisor": .string(type.protocolValue),
                    "reason": .string(reason),
                ])
        }
        await observedStateTrigger?.signal()
    }

    func handleGuestExecStart(
        _ message: GuestExecStartMessage,
        sourceGeneration: ControlPlaneWebSocketState.Generation?
    ) async {
        if message.sessionKind == .interactive {
            guard let sourceGeneration else {
                logger.debug(
                    "Discarding interactive guest exec start without a control-plane connection generation",
                    metadata: ["sessionId": .string(message.sessionID)])
                return
            }
            guard interactiveSessionFence.accepts(generation: sourceGeneration) else {
                if await websocketClient?.isCurrentConnection(sourceGeneration) == true {
                    await sendGuestExecClosed(
                        sessionId: message.sessionID,
                        reason: "interactive guest exec is unavailable while agent registration completes")
                } else {
                    logger.debug(
                        "Discarding interactive guest exec start from an inactive control-plane connection",
                        metadata: ["sessionId": .string(message.sessionID)])
                }
                return
            }
        }

        logger.info(
            "Guest exec start request received",
            metadata: [
                "resourceKind": .string(message.resourceKind.protocolValue),
                LogMetadata.guestResourceIDKey(for: message.resourceKind): .string(
                    message.resourceID),
                "strato.session.kind": .string("guest_exec"), "strato.session.id": .string(message.sessionID),
                "guestExecSessionKind": .string(message.sessionKind.protocolValue),
                "tty": .stringConvertible(message.tty),
            ])

        let request = SandboxExecRequest(
            command: message.command.values, env: message.optionalEnv?.values,
            workingDir: message.optionalWorkingDir,
            tty: message.tty, rows: message.optionalRows.map(Int.init),
            cols: message.optionalCols.map(Int.init))

        if let existing = guestExecSessions[message.sessionID] {
            if existing.sessionKind == .recorded, message.sessionKind == .recorded,
                let snapshot = await vmExecSessionManager.recordedSessionSnapshot(
                    sessionId: message.sessionID)
            {
                await sendRecordedExecState(snapshot)
                return
            }
            await sendGuestExecClosed(
                sessionId: message.sessionID, reason: "exec session already exists")
            return
        }

        guard message.sessionKind == .interactive || message.resourceKind == .virtualMachine else {
            await sendGuestExecClosed(
                sessionId: message.sessionID,
                reason: "recorded guest exec is supported only for virtual machines")
            return
        }

        // Register the route before starting. A guest can emit exec_started
        // immediately; pre-registration keeps a terminal event racing the
        // handshake from leaving a stale route behind.
        guestExecSessions[message.sessionID] = GuestExecSessionRoute(
            resourceKind: message.resourceKind, sessionKind: message.sessionKind)
        let continuation = sandboxExecEventsContinuation
        let sessionId = message.sessionID
        do {
            switch message.resourceKind {
            case .sandbox:
                guard let runtime = sandboxRuntime else {
                    throw SandboxRuntimeError.runtimeUnavailable
                }
                let sandboxId = message.resourceID
                try await runtime.startExec(
                    sandboxId: sandboxId, sessionId: sessionId, request: request
                ) { event in
                    continuation.yield((sessionId, .sandbox, event))
                }
            case .virtualMachine:
                // Resolve from `managedVMs`, never orphanedVMs. That local
                // placement check is the security boundary that keeps a
                // compromised control-plane replica from choosing an
                // arbitrary fleet CID on this host.
                let placement = try VMGuestExecPlacement.resolve(
                    vmId: message.resourceID, managedVMs: managedVMs)
                let vmId = message.resourceID
                let cid = placement.vsockCID
                try await vmExecSessionManager.startExec(
                    placement: placement, sessionId: sessionId,
                    sessionKind: message.sessionKind, request: request,
                    placementIsCurrent: { [weak self] in
                        await self?.isCurrentVMExecPlacement(vmId: vmId, vsockCID: cid) == true
                    }
                ) { event in
                    continuation.yield((sessionId, .virtualMachine, event))
                }
            case .unspecified, .UNRECOGNIZED:
                throw AgentProtocolDecodeError.invalidField
            }
        } catch {
            logger.error(
                "Failed to start guest exec session",
                metadata: [
                    "resourceKind": .string(message.resourceKind.protocolValue),
                    LogMetadata.guestResourceIDKey(for: message.resourceKind): .string(
                        message.resourceID),
                    "strato.session.kind": .string("guest_exec"), "strato.session.id": .string(sessionId),
                    "error": .string(error.localizedDescription),
                ])
            if message.sessionKind == .recorded {
                let retained = await vmExecSessionManager.retainRecordedStartFailure(
                    sessionId: sessionId, reason: error.localizedDescription)
                if retained {
                    await sendNextRecordedExecTerminalState()
                } else {
                    guestExecSessions.removeValue(forKey: sessionId)
                    await sendGuestExecClosed(
                        sessionId: sessionId, reason: error.localizedDescription)
                }
            } else {
                guestExecSessions.removeValue(forKey: sessionId)
                await sendGuestExecClosed(sessionId: sessionId, reason: error.localizedDescription)
            }
        }
    }

    /// Open a byte stream into a sandbox (STR-318). Streams belong to the
    /// connection that asked for them, so the same fence as for interactive
    /// exec keeps one from outliving it.
    func handleSandboxStreamOpen(
        _ message: SandboxStreamOpenMessage,
        sourceGeneration: ControlPlaneWebSocketState.Generation?
    ) async {
        guard let sourceGeneration else { return }
        guard interactiveSessionFence.accepts(generation: sourceGeneration), let sandboxRuntime else {
            guard await websocketClient?.isCurrentConnection(sourceGeneration) == true else { return }
            try? await websocketClient?.sendMessage(
                SandboxStreamCloseMessage(
                    sessionID: message.sessionID, reason: .unavailable,
                    detail: sandboxRuntime == nil
                        ? "This host does not run sandboxes" : "The host is still connecting. Try again in a moment."))
            return
        }
        await sandboxStreams.open(message, runtime: sandboxRuntime)
    }

    func isCurrentVMExecPlacement(vmId: String, vsockCID: UInt32) -> Bool {
        guard let current = try? VMGuestExecPlacement.resolve(vmId: vmId, managedVMs: managedVMs) else {
            return false
        }
        return current.vsockCID == vsockCID
    }

    func handleGuestExecInput(_ message: GuestExecInputMessage) async {
        if guestExecSessions[message.sessionID]?.sessionKind == .recorded {
            logger.warning(
                "Ignoring interactive input for a recorded guest exec session",
                metadata: ["sessionId": .string(message.sessionID)])
            return
        }
        do {
            switch guestExecSessions[message.sessionID]?.resourceKind {
            case .sandbox:
                guard let runtime = sandboxRuntime else { throw SandboxRuntimeError.runtimeUnavailable }
                try await runtime.sendExecInput(
                    sessionId: message.sessionID, data: message.optionalData, eof: message.eof)
            case .virtualMachine:
                try await vmExecSessionManager.sendExecInput(
                    sessionId: message.sessionID, data: message.optionalData, eof: message.eof)
            case nil, .unspecified, .UNRECOGNIZED:
                throw VMExecBridgeError.sessionNotFound(message.sessionID)
            }
        } catch {
            logger.warning(
                "Failed to write guest exec input",
                metadata: [
                    "strato.session.kind": .string("guest_exec"), "strato.session.id": .string(message.sessionID),
                    "error": .string(error.localizedDescription),
                ])
            await guestExecInputFailed(sessionId: message.sessionID, reason: error.localizedDescription)
        }
    }

    /// A sandbox command usually refuses input because it just ended. Its
    /// output and exit code may still be on their way, and the runtime reports
    /// the end of every session, so nothing is torn down for it here.
    private func guestExecInputFailed(sessionId: String, reason: String) async {
        guard guestExecSessions[sessionId]?.resourceKind != .sandbox else { return }
        await closeGuestExec(sessionId: sessionId)
        await sendGuestExecClosed(sessionId: sessionId, reason: reason)
    }

    func handleGuestExecResize(_ message: GuestExecResizeMessage) async {
        if guestExecSessions[message.sessionID]?.sessionKind == .recorded {
            logger.warning(
                "Ignoring resize for a recorded guest exec session",
                metadata: ["sessionId": .string(message.sessionID)])
            return
        }
        do {
            switch guestExecSessions[message.sessionID]?.resourceKind {
            case .sandbox:
                guard let runtime = sandboxRuntime else { throw SandboxRuntimeError.runtimeUnavailable }
                try await runtime.resizeExec(
                    sessionId: message.sessionID, rows: Int(message.rows), cols: Int(message.cols))
            case .virtualMachine:
                try await vmExecSessionManager.resizeExec(
                    sessionId: message.sessionID, rows: Int(message.rows), cols: Int(message.cols))
            case nil, .unspecified, .UNRECOGNIZED:
                throw VMExecBridgeError.sessionNotFound(message.sessionID)
            }
        } catch {
            logger.warning(
                "Failed to resize guest exec session",
                metadata: [
                    "strato.session.kind": .string("guest_exec"), "strato.session.id": .string(message.sessionID),
                    "error": .string(error.localizedDescription),
                ])
            await guestExecInputFailed(sessionId: message.sessionID, reason: error.localizedDescription)
        }
    }

    func handleGuestExecClose(_ message: GuestExecCloseMessage) async {
        logger.info(
            "Guest exec close request received",
            metadata: [
                "strato.session.kind": .string("guest_exec"), "strato.session.id": .string(message.sessionID),
                "reason": .string(message.optionalReason ?? ""),
            ])
        // Guest-side, this kills the exec process group if exec_exit has not
        // arrived.
        await closeGuestExec(sessionId: message.sessionID, reason: message.optionalReason)
    }

    func closeGuestExec(sessionId: String, reason: String? = nil) async {
        guard let route = guestExecSessions[sessionId] else { return }
        switch route.resourceKind {
        case .sandbox:
            await sandboxRuntime?.closeExec(sessionId: sessionId)
            // The control plane keeps a sandbox awake until it knows that
            // nothing runs in it. The answer goes through the pump, after what
            // the command already printed. If the command had ended by itself,
            // its exit code is ahead of this and removes the route.
            sandboxExecEventsContinuation.yield((sessionId, .sandbox, .closed(reason: reason)))
        case .virtualMachine:
            if route.sessionKind == .interactive {
                guestExecSessions.removeValue(forKey: sessionId)
            }
            await vmExecSessionManager.closeExec(sessionId: sessionId, reason: reason)
            if route.sessionKind == .recorded {
                await sendNextRecordedExecTerminalState()
            }
        case .unspecified, .UNRECOGNIZED:
            guestExecSessions.removeValue(forKey: sessionId)
        }
    }

    /// Translate one runtime exec event into its outbound message. Runs on the
    /// exec pump, so events are sent strictly in the order the runtime
    /// delivered them.
    func sendGuestExecEvent(
        sessionId: String, resourceKind: GuestResourceKind, event: SandboxExecEvent
    ) async {
        guard let route = guestExecSessions[sessionId], route.resourceKind == resourceKind else {
            return
        }

        if route.sessionKind == .recorded {
            switch event {
            case .started:
                if let snapshot = await vmExecSessionManager.recordedSessionSnapshot(
                    sessionId: sessionId)
                {
                    await sendRecordedExecState(snapshot)
                }
            case .exited, .closed:
                await sendNextRecordedExecTerminalState()
            case .output:
                return
            }
            return
        }

        if case .exited = event {
            guestExecSessions.removeValue(forKey: sessionId)
        } else if case .closed = event {
            guestExecSessions.removeValue(forKey: sessionId)
        }
        guard let websocketClient else {
            // No control-plane socket: the event (possibly the session's
            // terminal one) is dropped. The control plane's agent-disconnect
            // cleanup handles the user-facing side; just make the drop
            // observable.
            logger.warning(
                "Dropping sandbox exec event: no control plane connection",
                metadata: [
                    "strato.session.kind": .string("guest_exec"), "strato.session.id": .string(sessionId),
                    "event": .string(
                        {
                            switch event {
                            case .started: return "started"
                            case .output: return "output"
                            case .exited: return "exited"
                            case .closed: return "closed"
                            }
                        }()),
                ])
            return
        }
        do {
            switch event {
            case .started:
                try await websocketClient.sendMessage(GuestExecStartedMessage(sessionId: sessionId))
            case .output(let stream, let data):
                try await websocketClient.sendMessage(
                    GuestExecOutputMessage(sessionId: sessionId, stream: stream, rawData: data))
            case .exited(let code):
                try await websocketClient.sendMessage(GuestExecExitMessage(sessionId: sessionId, exitCode: code))
            case .closed(let reason):
                try await websocketClient.sendMessage(GuestExecClosedMessage(sessionId: sessionId, reason: reason))
            }
        } catch {
            logger.error(
                "Failed to send guest exec message",
                metadata: [
                    "strato.session.kind": .string("guest_exec"), "strato.session.id": .string(sessionId),
                    "error": .string(error.localizedDescription),
                ])
        }
    }

    func sendRecordedExecState(_ snapshot: RecordedVMExecSessionSnapshot) async {
        guard let websocketClient else { return }
        do {
            try await websocketClient.sendMessage(
                GuestExecRecordedStateMessage(
                    sessionId: snapshot.sessionId,
                    revision: snapshot.revision,
                    status: snapshot.status,
                    rawStdout: snapshot.stdout,
                    rawStderr: snapshot.stderr,
                    exitCode: snapshot.exitCode,
                    reason: snapshot.reason,
                    truncated: snapshot.truncated))
        } catch {
            let level: Logger.Level =
                (error as? WebSocketClientError)?.isNotConnected == true ? .debug : .warning
            logger.log(
                level: level,
                "Could not offer recorded VM command state; it remains retained for replay",
                metadata: [
                    "sessionId": .string(snapshot.sessionId),
                    "status": .string(snapshot.status.protocolValue),
                    "error": .string(error.localizedDescription),
                ])
        }
    }

    func replayRecordedExecSessionsAfterRegistration() async {
        let running = await vmExecSessionManager.recordedSessionSnapshots()
            .filter { !$0.isTerminal }
        for snapshot in running {
            await sendRecordedExecState(snapshot)
        }
        await sendNextRecordedExecTerminalState()
    }

    func sendNextRecordedExecTerminalState() async {
        guard let agreement = protocolAgreement else { return }
        guard !recordedResultSendInProgress else { return }
        recordedResultSendInProgress = true
        defer { recordedResultSendInProgress = false }

        while let snapshot = await vmExecSessionManager.recordedTerminalSnapshot(
            after: lastOfferedRecordedResultSessionId)
        {
            guard protocolAgreement?.inventorySessionID == agreement.inventorySessionID else { return }
            lastOfferedRecordedResultSessionId = snapshot.sessionId
            await sendRecordedExecState(snapshot)
            guard
                await vmExecSessionManager.recordedSessionSnapshot(
                    sessionId: snapshot.sessionId) == nil
            else {
                return
            }
        }
        lastOfferedRecordedResultSessionId = nil
    }

    func handleGuestExecRecordedAck(_ message: GuestExecRecordedAckMessage) async {
        guard
            await vmExecSessionManager.acknowledgeRecordedSession(
                sessionId: message.sessionID)
        else {
            logger.debug(
                "Ignoring recorded VM command ACK without retained terminal state",
                metadata: ["sessionId": .string(message.sessionID)])
            return
        }
        guestExecSessions.removeValue(forKey: message.sessionID)
        await sendNextRecordedExecTerminalState()
    }

    func sendGuestExecClosed(sessionId: String, reason: String?) async {
        guard let websocketClient else {
            // Terminal for the session but undeliverable; see
            // `sendGuestExecEvent` for why a warning is enough.
            logger.warning(
                "Dropping guest exec closed message: no control plane connection",
                metadata: [
                    "strato.session.kind": .string("guest_exec"), "strato.session.id": .string(sessionId),
                    "reason": .string(reason ?? ""),
                ])
            return
        }
        do {
            try await websocketClient.sendMessage(
                GuestExecClosedMessage(sessionId: sessionId, reason: reason))
        } catch {
            logger.error(
                "Failed to send guest exec closed message",
                metadata: [
                    "strato.session.kind": .string("guest_exec"), "strato.session.id": .string(sessionId),
                    "error": .string(error.localizedDescription),
                ])
        }
    }

    /// Ship one assembled workload log line. Runs on the log pump, so lines
    /// arrive at the control plane in the order the guest emitted them.
    func sendSandboxLogLine(sandboxId: String, stream: String, line: String) async {
        guard !Task.isCancelled else {
            sandboxLogLines.recordDrop(reason: .shutdown)
            return
        }
        guard let websocketClient else {
            sandboxLogLines.recordDrop(reason: .deliveryFailure)
            return
        }
        let message = SandboxLogMessage(sandboxId: sandboxId, stream: stream, message: line)
        do {
            try await websocketClient.sendMessage(message)
        } catch {
            // Rate-limited reporting is owned by the queue's cumulative drop
            // counter; a broken connection must not produce one error per line.
            sandboxLogLines.recordDrop(reason: Task.isCancelled ? .shutdown : .deliveryFailure)
        }
    }

    // MARK: - Volume frames (none remain)

    // `handleVolumeInfo` is gone with the `volume_info` frame (wire v32, ADR
    // 0001 stage 7, STR-149), and `handleVolumeSnapshot`/`...Delete` with the
    // two artifact verbs (v33, stage 8, STR-150). `StorageBackend.volumeInfo` remains, as the
    // agent's own probe behind `volumeVirtualSize` — the size cache the resize
    // planner reads. Nothing asks the agent to read a volume on the control
    // plane's behalf anymore.
}
