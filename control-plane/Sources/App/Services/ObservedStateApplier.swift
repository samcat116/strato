import Fluent
import Foundation
import SQLKit
import StratoShared
import Vapor

/// Applies an agent's full observed-state report to the database (issue
/// #260): updates observed status and generation, completes pending
/// operations whose target state is now observed, confirms deletions by
/// absence, releases placement reservations the report proves stale, and
/// surfaces drift.
///
/// This is the workload half of report handling. The connection half —
/// decoding the envelope, the authenticated-connection ownership check, the
/// agent row's resource/liveness refresh, and per-agent ordering — stays with
/// the socket owner (`AgentService`), which calls `apply` once per report in
/// the agent's own send order.
struct ObservedStateApplier {
    let app: Application

    struct ResourceKey: Hashable {
        let kind: OperationResourceKind
        let id: UUID
    }

    enum ConvergenceSettlement {
        case unchanged
        case changed
        case failed(ResourceConvergence.WriteOutcome)
    }

    /// Persists progress or records the terminal convergence verdict shared by
    /// every finalizable resource family. Callers retain only family-specific
    /// status transitions around this bookkeeping.
    func settleConvergence<R: FinalizableResource>(
        _ resource: R,
        wasConverged: Bool,
        changed: Bool,
        reportedError: String?,
        reportedFailedGeneration: Int64?,
        previousFailureGeneration: Int64?,
        defaultMutation: VMOperationKind,
        at instant: ClusterInstant,
        prepareFailure: (R) -> Void = { _ in },
        on db: any Database
    ) async throws -> ConvergenceSettlement {
        let settles =
            !resource.isTerminating
            && ((!wasConverged && resource.isConverged)
                || (reportedError != nil && reportedFailedGeneration == resource.generation))
        guard settles else {
            if changed { try await resource.save(on: db) }
            return .unchanged
        }

        if !wasConverged, resource.isConverged {
            _ = try await ResourceConvergence.recordSuccess(resource, on: db)
            return .changed
        }

        guard let reportedError, reportedFailedGeneration == resource.generation else {
            return .unchanged
        }
        let mutation =
            try await ResourceEvent.latest(
                .requested,
                resourceKind: R.operationResourceKind,
                resourceID: try resource.requireID(),
                on: db
            )?.mutation ?? defaultMutation
        prepareFailure(resource)
        let outcome = try await ResourceConvergence.recordFailure(
            resource,
            mutation: mutation,
            reason: reportedError,
            telemetryReason: "convergence_failed",
            context: .observedReport(
                previousFailureGeneration: previousFailureGeneration,
                hadActiveDeadline: resource.convergenceDeadline != nil),
            at: instant,
            on: db)
        if outcome == .alreadyRecorded, changed {
            try await resource.save(on: db)
        }
        return .failed(outcome)
    }

    /// Clears the common agent-absence finalizer and emits the family-specific
    /// operator message. Returns false for a live resource so the caller can
    /// continue with missing-resource handling.
    func confirmTeardown<R: FinalizableResource>(
        _ resource: R,
        removedMessage: String,
        heldMessage: String? = nil,
        metadata: Logger.Metadata,
        on db: any Database
    ) async throws -> Bool {
        guard resource.isTerminating else { return false }
        var outcome = try await ResourceFinalizerService.clear(
            .agentAbsent, from: resource, on: db, app: app)
        // A VM absence says nothing about its boot volume. Keep the offline
        // cleanup authorization until the volume is gone, even if the host
        // repeatedly reports VM absence without a volume inventory.
        if resource is VM, case .held(let remaining) = outcome,
            remaining.contains(ResourceFinalizer.offlineReap.rawValue),
            !remaining.contains(ResourceFinalizer.bootVolumeAbsent.rawValue)
        {
            outcome = try await ResourceFinalizerService.clear(
                .offlineReap, from: resource, on: db, app: app)
        }
        switch outcome {
        case .reaped:
            app.logger.info("\(removedMessage)", metadata: metadata)
        case .held(let remaining):
            if let heldMessage {
                var heldMetadata = metadata
                heldMetadata["finalizers"] = .string(remaining.joined(separator: ","))
                app.logger.debug("\(heldMessage)", metadata: heldMetadata)
            }
        case .alreadyGone, .notTerminating:
            break
        }
        return true
    }

    /// Immutable report-level projection used to gate VM convergence without
    /// issuing one boot-volume query per VM.
    struct BootVolumeDependency {
        let id: UUID
        let vmID: UUID
        let desiredSize: Int64
        let observedSize: Int64?
        let generation: Int64
        let degradedReason: String?
        let converged: Bool
        let status: VolumeStatus
        let attachedAgentID: String?

        init(_ volume: Volume) throws {
            guard let attachedVMID = volume.$vm.id else {
                throw Abort(.internalServerError, reason: "Boot volume is missing its VM relationship")
            }
            id = try volume.requireID()
            vmID = attachedVMID
            desiredSize = volume.size
            observedSize = volume.observedSizeBytes
            generation = volume.generation
            degradedReason = volume.conditions.degraded.flatMap {
                $0.sinceGeneration == volume.generation ? $0.reason : nil
            }
            converged = volume.isConverged
            status = volume.status
            attachedAgentID = volume.attachedAgentId
        }
    }

    /// What one report's teardown bookkeeping produced (STR-98), for the
    /// caller — which holds the agent row this needs to be reported against.
    struct UnrecognizedOutcome: Sendable {
        /// A teardown was newly authorized (or its generation advanced), so
        /// the agent should get a sync now rather than at the next period.
        var authorizedTeardown = false
        /// Applying an observation changed desired state, by normalizing it or
        /// by abandoning what a failed mutation asked for, so the reporting agent
        /// needs a fresh sync instead of waiting for the periodic one.
        var desiredStateChanged = false
        /// Other agents whose desired state changed with it (STR-13), or whose
        /// volumes may have waited for this report (STR-160).
        var peersToSync: Set<String> = []
        /// Held claims bucketed by reason, for a gauge recorded on every
        /// report. Both buckets are always present, including at zero, so the
        /// series falls back to 0 when the condition clears instead of going
        /// stale at its last non-zero value.
        var heldByReason: [String: Int] = [
            AgentWorkloadClaim.heldRowPresentReason: 0,
            AgentWorkloadClaim.heldOtherAgentBucket: 0,
        ]
    }

    /// Revalidates one row selected by the report's bulk prefetch before the
    /// report can write it. The bulk query is only an index of candidates; the
    /// row lock and refresh establish the authoritative desired state and
    /// placement at the moment this entry is applied.
    func withLockedCurrent<R: ConvergingResource, Result: Sendable>(
        _ resource: R,
        reportedBy agentId: String,
        on db: any Database,
        applying body: @escaping @Sendable (R, any Database) async throws -> Result
    ) async throws -> Result? {
        try await db.finalizingTransaction(app: app) { tx -> Result? in
            guard try await resource.lockAndRefresh(on: tx) else { return nil }
            let resourceID = try resource.requireID()
            let placementAgentIDs = try await resource.placementAgentIDs(on: tx)
            guard placementAgentIDs.contains(agentId) else {
                app.logger.debug(
                    "Ignoring an observed-state entry after the resource moved to another agent",
                    metadata: [
                        "resourceKind": .string(R.operationResourceKind.rawValue),
                        "resourceId": .string(resourceID.uuidString),
                        "strato.agent.reporting.id": .string(agentId),
                        "strato.agent.current.ids": .array(
                            placementAgentIDs.sorted().map { .string($0) }),
                    ])
                return nil
            }
            return try await body(resource, tx)
        }
    }

    func logSupersededFailureReport<R: ConvergingResource>(
        _ resource: R, reportedGeneration: Int64?
    ) throws {
        guard let reportedGeneration, reportedGeneration < resource.generation else { return }
        let resourceID = try resource.requireID()
        app.logger.debug(
            "Observed failure belongs to a superseded desired-state generation",
            metadata: [
                "resourceKind": .string(R.operationResourceKind.rawValue),
                "resourceId": .string(resourceID.uuidString),
                "reportedGeneration": .stringConvertible(reportedGeneration),
                "currentGeneration": .stringConvertible(resource.generation),
            ])
    }

    /// Apply one report, returning what the caller should do about the
    /// workloads the agent holds that no sync accounted for.
    ///
    /// Without `memory` every entry is applied, settled or not.
    @discardableResult
    func apply(
        _ report: ObservedStateReport,
        at instant: ClusterInstant,
        remembering memory: ReportMemory? = nil,
        on database: (any Database)? = nil
    ) async throws -> UnrecognizedOutcome {
        try report.validateProtocol()
        var normalized = report
        try normalized.normalizeProtocolValues()
        let report = normalized
        let db = database ?? app.db

        // Network observations are independent of the workload manifest. A
        // host can fail to enumerate its local VM store while its site's OVN
        // author still has a valid view of shared load-balancer rows.
        if report.hasLoadBalancers {
            let loadBalancers = report.loadBalancers.values
            try await applyObservedLoadBalancers(loadBalancers, reportedBy: report.agentID, on: db)
        }
        if report.hasNetworks {
            let networks = report.networks.values
            try await applyObservedNetworks(
                networks, reportedBy: report.agentID, at: instant, on: db)
        }
        if report.hasSecurityGroups {
            let securityGroups = report.securityGroups.values
            try await applyObservedSecurityGroups(
                securityGroups, reportedBy: report.agentID, at: instant, on: db)
        }
        let reported = Dictionary(
            try report.vms.values.map { (try UUID(protocolString: $0.vmID), $0) },
            uniquingKeysWith: { first, _ in first }
        )

        if report.hasPortMemberships {
            try await applyObservedPortMemberships(
                report.portMemberships.values, reportedBy: report.agentID,
                vms: report.hasManifestStatus && !report.manifestStatus.inventoryComplete ? [:] : reported,
                at: instant, on: db)
        }

        // A report from an agent that cannot read its own workload manifest
        // carries no inventory (STR-138). Its `vms`/`sandboxes` lists are
        // empty because the host's contents are unknown, not because it is
        // idle — and everything below reads meaning into absence: a missing VM
        // whose desired state is `.absent` clears the `agent.absent`
        // finalizer, which *deletes the row* for a guest that is still
        // running, and a missing VM in any live status is escalated to
        // `.error`. Nothing here may run against a blind report; the agent's
        // resources and the condition itself are folded in by the caller,
        // which is the whole useful content of such a report.
        if report.hasManifestStatus, !report.manifestStatus.inventoryComplete {
            let manifest = report.manifestStatus
            app.logger.warning(
                "Ignoring the workload half of an observed-state report: the agent cannot enumerate its own workloads",
                metadata: [
                    "strato.agent.id": .string(report.agentID),
                    "reason": .string(manifest.reason),
                ])
            return UnrecognizedOutcome()
        }

        // First of all, because an arrived guest changes who owns the VM and
        // its volumes (STR-13). What is left over from a move, or on its way,
        // must not be read as lost, stopped or stray by anything below.
        let migrationOutcome = try await applyObservedMigrations(report, at: instant, on: db)
        let migrating = try await VMMigrationFreeze.forAgent(report.agentID, on: db)
        var strays = report
        if !migrating.expectedLeftovers.isEmpty {
            strays.unrecognized.values.removeAll { entry in
                entry.kind == .vm
                    && UUID(uuidString: entry.workloadID).map(migrating.expectedLeftovers.contains) == true
            }
        }

        // Decide what the agent is holding that no sync accounted for
        // (STR-98) before touching the workloads themselves: a claim recorded
        // here is what authorizes — or permanently withholds — a teardown, and
        // the loud path below reads whether the same report also observed the
        // workload.
        var unrecognizedOutcome = try await applyUnrecognizedWorkloads(strays, on: db)
        unrecognizedOutcome.desiredStateChanged = migrationOutcome.changed
        unrecognizedOutcome.peersToSync = migrationOutcome.peers

        // What this report only repeats needs neither its row nor a lock.
        let due = try memory?.due(in: report, reportedVMs: reported)
        let hostVMs = VM.query(on: db).filter(\.$hypervisorId == report.agentID)
        if let due { hostVMs.filter(\.$id ~~ Array(due.vms)) }
        let dbVMs = (due?.vms.isEmpty == true ? [] : try await hostVMs.all())
            .filter { !migrating.covers($0) }

        // Sandboxes apply with the same shape as VMs: settled observations
        // update the row and resolve pending operations; absence either
        // confirms a deletion or escalates a lost sandbox.
        let reportedSandboxes = Dictionary(
            try report.sandboxes.values.map { (try UUID(protocolString: $0.sandboxID), $0) },
            uniquingKeysWith: { first, _ in first }
        )

        let dbSandboxes = try await Sandbox.query(on: db)
            .filter(\.$hypervisorId == report.agentID)
            .all()

        // Placement charges move from coordination to PostgreSQL at
        // assignment and are reconciled by ResourceAdmissionService.accept.
        // In-flight and failed creates also appear in these inventory lists.

        // Guest NIC state is another report-level batch. Only VMs whose
        // observation can read or clear guest data participate, so agents
        // without QGA payloads pay no NIC query at all.
        let interfaceVMIDs = dbVMs.compactMap { vm -> UUID? in
            guard let vmID = vm.id, let observed = reported[vmID] else { return nil }
            if observed.hasAppliedNetworkInterfaceIds { return vmID }
            if observed.hasGuestInfo {
                return vmID
            }
            if Self.guestInfoClearedByStatus.contains(observed.status),
                vm.qgaAvailable != nil || vm.observedHostname != nil
            {
                return vmID
            }
            return nil
        }
        let interfacesByVMID: [UUID: [VMNetworkInterface]]
        if interfaceVMIDs.isEmpty {
            interfacesByVMID = [:]
        } else {
            let interfaces = try await VMNetworkInterface.query(on: db)
                .filter(\.$vm.$id ~~ interfaceVMIDs)
                .with(\.$observedAddresses)
                .all()
            interfacesByVMID = Dictionary(grouping: interfaces) { $0.$vm.id }
        }

        // Volumes are dependencies of VM convergence (STR-242), so apply this
        // report's volume facts before its VM facts. A single report can then
        // make a boot volume healthy and let the dependent VM settle; doing the
        // VM half first would leave it waiting on the previous volume state
        // until a second otherwise-identical heartbeat.
        //
        // `guard let` on the field, not on a version lookup: an agent below v31
        // omits `volumes` entirely, and treating that silence as an empty,
        // authoritative inventory would reap terminating rows and error live
        // ones.
        if report.hasVolumes {
            let reportedVolumeList = report.volumes.values
            let reportedVolumes = Dictionary(
                try reportedVolumeList.map { (try UUID(protocolString: $0.volumeID), $0) },
                uniquingKeysWith: { first, _ in first }
            )
            let dbVolumes = try await VolumeService.volumes(onAgent: report.agentID, only: due?.volumes, on: db)
                .filter { !migrating.covers($0) }
            let accountedVolumeReservationIDs = dbVolumes.compactMap { volume -> String? in
                guard let id = volume.id, volume.observedGeneration == 0,
                    let observed = reportedVolumes[id]
                else { return nil }
                let terminalCreateFailure =
                    observed.hasLastError
                    && observed.failedGeneration == volume.generation
                    && (!observed.hasFailureClassification
                        || observed.failureClassification == .permanent)
                guard observed.present || terminalCreateFailure else { return nil }
                return VolumeService.volumeReservationID(id)
            }
            if !accountedVolumeReservationIDs.isEmpty {
                await app.coordination.releaseReservations(
                    agentId: report.agentID,
                    vmIds: accountedVolumeReservationIDs)
            }
            for volume in dbVolumes {
                guard let volumeID = volume.id else { continue }
                if let observed = reportedVolumes[volumeID] {
                    let result = try await withLockedCurrent(
                        volume, reportedBy: report.agentID, on: db
                    ) {
                        volume, tx in
                        let generation = volume.generation
                        let normalized = try await applyObservedVolumeState(
                            volume: volume, observed: observed, agentId: report.agentID,
                            at: instant, on: tx)
                        return (
                            changed: normalized || volume.generation != generation,
                            settled: memory != nil && SettledObservations.settles(volume, observed)
                                ? try await InventoryVersions.current(of: volume, on: tx) : nil
                        )
                    }
                    if result?.changed == true { unrecognizedOutcome.desiredStateChanged = true }
                    if let version = result?.settled {
                        try memory?.settle(.volume, volumeID, at: version, SettledObservations.digest(of: observed))
                    }
                } else {
                    let abandonedCreate = try await withLockedCurrent(
                        volume, reportedBy: report.agentID, on: db
                    ) {
                        volume, tx in
                        let wasTerminating = volume.isTerminating
                        try await handleReportedVolumeAbsence(
                            volume: volume, agentId: report.agentID, on: tx)
                        return wasTerminating
                    }
                    if abandonedCreate == true {
                        await app.coordination.releaseReservation(
                            agentId: report.agentID,
                            vmId: VolumeService.volumeReservationID(volumeID))
                    }
                }
            }
        }

        unrecognizedOutcome.peersToSync.formUnion(
            try await CephImageBaseService(app: app).apply(report, on: db))

        // One dependency query per report, not per VM. It runs after volume
        // application so the snapshot includes this heartbeat's observed size,
        // phase, and attachment.
        let bootVolumesByVMID: [UUID: [BootVolumeDependency]]
        if report.hasVolumes {
            let vmIDs = dbVMs.compactMap(\.id)
            if vmIDs.isEmpty {
                bootVolumesByVMID = [:]
            } else {
                let bootVolumes = try await Volume.query(on: db)
                    .filter(\.$vm.$id ~~ vmIDs)
                    .filter(\.$volumeType == .boot)
                    .all()
                bootVolumesByVMID = Dictionary(
                    grouping: try bootVolumes.map(BootVolumeDependency.init),
                    by: \.vmID)
            }
        } else {
            bootVolumesByVMID = [:]
        }

        for vm in dbVMs {
            guard let vmID = vm.id else { continue }
            if let observed = reported[vmID] {
                let interfaces = interfacesByVMID[vmID] ?? []
                let result = try await withLockedCurrent(
                    vm, reportedBy: report.agentID, on: db
                ) { vm, tx in
                    let generation = vm.generation
                    let transitions = try await applyObservedVMState(
                        vm: vm, observed: observed, interfaces: interfaces,
                        bootVolumes: !report.hasVolumes ? nil : bootVolumesByVMID[vmID] ?? [],
                        at: instant, on: tx)
                    return (
                        changed: vm.generation != generation, transitions: transitions,
                        settled: memory != nil && SettledObservations.settles(vm, observed)
                            ? try await InventoryVersions.current(of: vm, on: tx) : nil
                    )
                }
                if let result {
                    if let version = result.settled {
                        try memory?.settle(
                            .vm, vmID, at: version,
                            SettledObservations.digest(of: observed, withVolumes: report.hasVolumes),
                            telemetry: VMTelemetry(vm))
                    }
                    if result.changed { unrecognizedOutcome.desiredStateChanged = true }
                    // Best-effort webhook failures must not abort the observation transaction.
                    for transition in result.transitions {
                        await WebhookEvents.emitVMStateChanged(
                            vm: vm, previous: transition.previous, current: transition.current,
                            on: db, logger: app.logger)
                    }
                }
            } else {
                try await withLockedCurrent(vm, reportedBy: report.agentID, on: db) { vm, tx in
                    try await handleReportedAbsence(
                        vm: vm, agentId: report.agentID, at: instant, on: tx)
                }
            }
        }

        try await memory?.recordTelemetry(
            of: due?.settledVMs.filter { !migrating.vmIDs.contains($0) } ?? [], in: reported,
            from: report.agentID, at: instant, on: db)

        try await ObjectStorageRoles.recordProblems(
            reported.compactMapValues(\.optionalBucketCredentialsProblem), from: report.agentID, on: db)

        for sandbox in dbSandboxes {
            guard let sandboxID = sandbox.id else { continue }
            if let observed = reportedSandboxes[sandboxID] {
                let desiredStateChanged = try await withLockedCurrent(
                    sandbox, reportedBy: report.agentID, on: db
                ) { sandbox, tx in
                    let generation = sandbox.generation
                    try await applyObservedSandboxState(
                        sandbox: sandbox, observed: observed, at: instant, on: tx)
                    return sandbox.generation != generation
                }
                if desiredStateChanged == true { unrecognizedOutcome.desiredStateChanged = true }
            } else {
                try await withLockedCurrent(sandbox, reportedBy: report.agentID, on: db) {
                    sandbox, tx in
                    try await handleReportedSandboxAbsence(
                        sandbox: sandbox, agentId: report.agentID, at: instant, on: tx)
                }
            }
        }

        // Snapshot artifacts (STR-150). `guard let` on the field for exactly
        // the volume reason above, one step more expensive to get wrong: an
        // empty list the control plane believed would reap every checkpoint row
        // it holds for this agent, and a checkpoint is a point in time nothing
        // can recreate.
        if report.hasSnapshots {
            let reportedSnapshotList = report.snapshots.values
            let reported = Dictionary(
                try reportedSnapshotList.map { (try UUID(protocolString: $0.snapshotID), $0) },
                uniquingKeysWith: { first, _ in first }
            )
            try await applyObservedSnapshots(
                VolumeSnapshot.self, reported: reported, agentId: report.agentID,
                at: instant, remembering: memory, on: db)
            try await applyObservedSnapshots(
                VMSnapshot.self, reported: reported, agentId: report.agentID,
                at: instant, remembering: memory, on: db)
            try await applyObservedSnapshots(
                SandboxSnapshot.self, reported: reported, agentId: report.agentID,
                at: instant, remembering: memory, on: db)
        }

        return unrecognizedOutcome
    }

    func applyObservedLoadBalancers(
        _ observations: [ObservedLoadBalancerState], reportedBy agentId: String, on db: any Database
    ) async throws {
        guard !observations.isEmpty else { return }
        // Use the same authority and network closure as desired-state assembly,
        // once per report rather than querying every site's workloads per LB.
        let networkIDs: Set<UUID>
        let authority: (siteID: UUID, agentID: UUID)?
        if let reporterID = UUID(uuidString: agentId),
            let agent = try await Agent.find(reporterID, on: db),
            let site = try await Site.find(agent.$site.id, on: db)
        {
            let scope = try await DesiredStateAssembler(app: app).networkAssemblyScope(
                agent: agent, site: site, on: db)
            networkIDs = scope.networkIDs
            authority = (agent.$site.id, reporterID)
        } else {
            networkIDs = []
            authority = nil
        }

        guard let authority, !networkIDs.isEmpty else {
            for observed in observations {
                recordUnauthorizedLoadBalancerObservation((try UUID(protocolString: observed.id)), reportedBy: agentId)
            }
            return
        }
        // Reject out-of-scope IDs without acquiring their row locks. Keep
        // missing rows distinct: a recently deleted LB is ordinary stale
        // inventory, not evidence of an unauthorized reporter.
        let candidates = try await LoadBalancer.query(on: db)
            .filter(\.$id ~~ (try observations.map { try UUID(protocolString: $0.id) }))
            .field(\.$id)
            .field(\.$logicalNetwork.$id)
            .all()
        let candidateNetworks = try Dictionary(
            uniqueKeysWithValues: candidates.map { (try $0.requireID(), $0.$logicalNetwork.id) })

        for observed in observations {
            guard let networkID = candidateNetworks[(try UUID(protocolString: observed.id))] else { continue }
            guard networkIDs.contains(networkID) else {
                recordUnauthorizedLoadBalancerObservation(
                    (try UUID(protocolString: observed.id)), logicalNetworkID: networkID, reportedBy: agentId)
                continue
            }
            try await db.transaction { tx in
                guard
                    let loadBalancer = try await LoadBalancer.lockAndFetch(
                        (try UUID(protocolString: observed.id)), on: tx)
                else {
                    return
                }
                // The scope is a report-level candidate set, not a lease on
                // authority. A controller can be demoted while this report
                // waits on the LB lock. Recheck its designation under a shared
                // site lock and retain that lock until the writes commit.
                guard networkIDs.contains(loadBalancer.$logicalNetwork.id),
                    let epoch = try await loadBalancerControllerEpoch(authority, on: tx)
                else {
                    recordUnauthorizedLoadBalancerObservation(
                        (try UUID(protocolString: observed.id)), logicalNetworkID: loadBalancer.$logicalNetwork.id,
                        reportedBy: agentId)
                    return
                }
                // A delayed report may describe a superseded desired row; it
                // must not make the current generation look converged. A value
                // ahead of the database indicates a rollback/split-brain and
                // is equally unsafe to apply.
                guard observed.observedGeneration <= loadBalancer.generation,
                    observed.observedGeneration >= loadBalancer.observedGeneration
                else { return }

                loadBalancer.observedGeneration = observed.observedGeneration
                loadBalancer.observedState =
                    switch observed.status {
                    case .pending: .pending
                    case .active: .active
                    case .error: .error
                    case .unspecified, .UNRECOGNIZED:
                        throw Abort(.unprocessableEntity, reason: "Unknown load balancer status")
                    }
                loadBalancer.lastError = observed.optionalLastError
                try await loadBalancer.save(on: tx)

                // The convergence cursor can lag desired state. A health result
                // for old listeners or port mappings cannot describe the new ones.
                guard observed.observedGeneration == loadBalancer.generation else { return }
                let lbID = try loadBalancer.requireID()
                // Read only existing windows. A missing backend in a partial
                // report breaks its streak without changing its health verdict.
                let windows = try await LoadBalancerBackend.query(on: tx)
                    .filter(\.$loadBalancer.$id == lbID).filter(\.$offlineSince != nil).all()
                var byID = try Dictionary(uniqueKeysWithValues: windows.map { (try $0.requireID(), $0) })
                for backendObservation in observed.backends.values {
                    let backendID = try UUID(protocolString: backendObservation.id)
                    let previous = byID.removeValue(forKey: backendID)
                    let health: LoadBalancerBackendHealth =
                        switch backendObservation.healthStatus {
                        case .unknown: .unknown
                        case .online: .online
                        case .offline: .offline
                        case .error: .error
                        case .unspecified, .UNRECOGNIZED:
                            throw Abort(.unprocessableEntity, reason: "Unknown backend health")
                        }
                    let sample = backendObservation.optionalLastCheckedAt?.date
                    var start: Date?
                    if loadBalancer.observedState == .active, loadBalancer.lastError == nil,
                        health == .offline, let sample
                    {
                        start = previous?.offlineStart(
                            for: loadBalancer.generation, epoch: epoch, sample: sample) ?? sample
                    }
                    // Health reports own only these columns. Keep that
                    // ownership explicit and scope the write to this LB;
                    // missing or concurrently deleted backends stay absent.
                    try await LoadBalancerBackend.query(on: tx)
                        .filter(\.$id == backendID)
                        .set(\.$offlineSince, to: start)
                        .set(\.$offlineThrough, to: start == nil ? nil : sample)
                        .set(\.$offlineControllerEpoch, to: start == nil ? nil : epoch)
                        .set(\.$offlineGeneration, to: start == nil ? nil : loadBalancer.generation)
                        .filter(\.$loadBalancer.$id == lbID)
                        .set(\.$healthStatus, to: health)
                        .set(\.$lastHealthCheckAt, to: sample)
                        .update()
                }
                if !byID.isEmpty {
                    try await LoadBalancerBackend.query(on: tx)
                        .filter(\.$loadBalancer.$id == lbID).filter(\.$id ~~ Array(byID.keys))
                        .set(\.$offlineSince, to: nil).set(\.$offlineGeneration, to: nil)
                        .set(\.$offlineThrough, to: nil).set(\.$offlineControllerEpoch, to: nil).update()
                }
            }
        }
    }

    private func recordUnauthorizedLoadBalancerObservation(
        _ id: UUID, logicalNetworkID: UUID? = nil, reportedBy agentId: String
    ) {
        var metadata: Logger.Metadata = [
            "resourceId": .string(id.uuidString),
            "strato.agent.reporting.id": .string(agentId),
        ]
        if let logicalNetworkID {
            metadata["logicalNetworkId"] = .string(logicalNetworkID.uuidString)
        }
        app.logger.debug(
            "Ignoring a load-balancer observation outside the reporting agent's topology authority",
            metadata: metadata)
        Telemetry.recordUnauthorizedLoadBalancerObservation()
    }

    private func loadBalancerControllerEpoch(
        _ authority: (siteID: UUID, agentID: UUID), on db: any Database
    ) async throws -> Int64? {
        let sql = try db.requireSQL()
        return try await sql.raw(
            """
            SELECT network_controller_epoch FROM sites
            WHERE id = \(bind: authority.siteID) AND network_controller_agent_id = \(bind: authority.agentID)
            FOR SHARE
            """
        ).first()?.decode(column: "network_controller_epoch", as: Int64.self)
    }

    func applyObservedNetworks(
        _ observations: [ObservedNetworkState],
        reportedBy agentId: String,
        at instant: ClusterInstant,
        on db: any Database
    ) async throws {
        guard let reporterID = UUID(uuidString: agentId) else { return }
        for observed in observations {
            try await db.transaction { tx in
                guard
                    case .applied = try await DesiredStateGenerationWriter.lockCurrent(
                        schema: LogicalNetwork.schema, id: (try UUID(protocolString: observed.id)), on: tx)
                else { return }
                guard
                    let network = try await LogicalNetwork.query(on: tx)
                        .filter(\.$id == (try UUID(protocolString: observed.id)))
                        .with(\.$site)
                        .first(),
                    network.site.$networkControllerAgent.id == reporterID
                else { return }
                if let uplinkSwitch = observed.optionalUplinkSwitch {
                    try await SiteUplinkAddressService.record(
                        uplinkSwitch, siteID: network.$site.id, projectID: network.$project.id, on: tx)
                }
                // Not a part of convergence: OVN moves a gateway by itself, also
                // while the network's own state is old or failed.
                let placementGeneration =
                    observed.status == .active && observed.observedGeneration == network.generation
                    ? network.generation : nil
                if network.gatewayChassis != observed.optionalGatewayChassis
                    || network.gatewayObservedGeneration != placementGeneration
                {
                    network.gatewayObservedGeneration = placementGeneration
                    network.gatewayChassis = observed.optionalGatewayChassis
                    try await network.save(on: tx)
                }
                guard observed.observedGeneration <= network.generation else { return }
                if observed.status == .active {
                    guard observed.observedGeneration >= network.observedGeneration else { return }
                } else {
                    guard
                        observed.failedGeneration == network.generation
                            || observed.observedGeneration >= network.observedGeneration
                    else { return }
                }
                applyFabricObservation(
                    observedGeneration: observed.observedGeneration,
                    status: observed.status,
                    lastError: observed.optionalLastError,
                    failedGeneration: observed.optionalFailedGeneration,
                    failureClassification: observed.optionalFailureClassification,
                    at: instant,
                    to: network)
                try await network.save(on: tx)
            }
        }
    }

    func applyObservedSecurityGroups(
        _ observations: [ObservedSecurityGroupState],
        reportedBy agentId: String,
        at instant: ClusterInstant,
        on db: any Database
    ) async throws {
        guard let reporterID = UUID(uuidString: agentId) else { return }
        // Only a currently designated site topology authority can make an ACL
        // claim. Non-authority agents send nil, but this guard also closes the
        // stale/malicious-report path at persistence.
        guard
            let site = try await Site.query(on: db)
                .filter(\.$networkControllerAgent.$id == reporterID)
                .first(),
            let siteID = site.id
        else { return }

        for observed in observations {
            try await SecurityGroupSiteConvergence.apply(
                observed, siteID: siteID, at: instant, on: db)
        }
    }

    private func applyFabricObservation<R: NetworkFabricConvergingResource>(
        observedGeneration: Int64,
        status: ObservedNetworkFabricStatus,
        lastError: String?,
        failedGeneration: Int64?,
        failureClassification: ObservedFailureClassification?,
        at instant: ClusterInstant,
        to resource: R
    ) {
        resource.observedGeneration = max(resource.observedGeneration, observedGeneration)
        let activeAtCurrentGeneration =
            status == .active && resource.observedGeneration >= resource.generation
        let preservesCurrentFailure =
            !(status == .error && failedGeneration == resource.generation)
            && resource.failedGeneration == resource.generation
            && resource.lastError != nil
            && !activeAtCurrentGeneration
        if preservesCurrentFailure {
            // A superseded report is not recovery from a timeout or
            // explicit failure at the current desired generation. Keep the
            // resource degraded until this authority actually acknowledges it.
            return
        }
        let error = status == .error ? lastError : nil
        let failed = status == .error ? failedGeneration : nil
        let previousError = resource.lastError
        let previousFailed = resource.failedGeneration
        _ = resource.recordConvergence(phase: nil, lastError: error, failedGeneration: failed)
        if error == nil {
            resource.lastErrorAt = nil
            if resource.observedGeneration >= resource.generation {
                resource.convergenceDeadline = nil
            }
        } else if previousError != error || previousFailed != failed {
            resource.lastErrorAt = instant.date
        }
        if error != nil,
            failureClassification != .blocked,
            failed == resource.generation
        {
            // The authority did answer; the resource is already explicitly
            // degraded rather than silently stuck, so the silence deadline has
            // served its purpose. A blocked result retains the deadline while
            // the missing dependency remains retryable. A superseded failure
            // also retains it because the authority has not answered for the
            // resource's newer generation yet.
            resource.convergenceDeadline = nil
        }
    }

    func applyObservedPortMemberships(
        _ observations: [ObservedPortMembershipState],
        reportedBy agentId: String,
        vms: [UUID: ObservedVMState],
        at instant: ClusterInstant,
        on db: any Database
    ) async throws {
        for observed in try await newPortMemberships(among: observations, on: db) {
            let interfaceID = try UUID(protocolString: observed.interfaceID)
            try await db.transaction { tx in
                try await SecurityGroupService.lockMembership(interfaceID: interfaceID, on: tx)
                if let nic = try await VMNetworkInterface.query(on: tx)
                    .filter(\.$id == interfaceID)
                    .with(\.$vm)
                    .first()
                {
                    guard nic.vm.hypervisorId == agentId else { return }
                    guard nic.detachGeneration == nil else { return }
                    if let attach = nic.attachGeneration {
                        // A port name can be reused. Only a current manifest
                        // for this exact NIC may carry its membership verdict.
                        let vmID = nic.$vm.id
                        let suffix = nic.orderIndex == 0 ? "" : "-\(nic.orderIndex)"
                        guard let vm = vms[vmID], vm.observedGeneration == nic.vm.generation,
                            vm.observedGeneration >= attach, vm.optionalFailedGeneration != vm.observedGeneration,
                            vm.hasAppliedNetworkInterfaceIds,
                            vm.appliedNetworkInterfaceIds.values.contains(interfaceID.uuidString),
                            observed.portName == "vm-\(vmID.uuidString)\(suffix)"
                        else { return }
                    }
                    let current = try await VMInterfaceSecurityGroup.query(on: tx)
                        .filter(\.$interface.$id == interfaceID)
                        .all()
                        .map { $0.$securityGroup.id }
                        .sorted { $0.uuidString < $1.uuidString }
                    guard current == (try observed.securityGroupIds.values.map { try UUID(protocolString: $0) }) else {
                        return
                    }
                    let membership = PortMembership(observed, readsPortBack: true)
                    nic.securityGroupStatus = membership.status
                    nic.securityGroupLastError = membership.lastError
                    nic.securityGroupLastErrorAt = membership.lastError == nil ? nil : instant.date
                    try await nic.save(on: tx)
                    // The reporting agent re-fetches on applied NIC evidence.
                    // This observation does not change desired state or its ETag.
                    return
                }
                if let nic = try await SandboxNetworkInterface.query(on: tx)
                    .filter(\.$id == interfaceID)
                    .with(\.$sandbox)
                    .first()
                {
                    guard nic.sandbox.hypervisorId == agentId else { return }
                    let current = try await SandboxInterfaceSecurityGroup.query(on: tx)
                        .filter(\.$interface.$id == interfaceID)
                        .all()
                        .map { $0.$securityGroup.id }
                        .sorted { $0.uuidString < $1.uuidString }
                    guard current == (try observed.securityGroupIds.values.map { try UUID(protocolString: $0) }) else {
                        return
                    }
                    let membership = PortMembership(observed, readsPortBack: false)
                    nic.securityGroupStatus = membership.status
                    nic.securityGroupLastError = membership.lastError
                    nic.securityGroupLastErrorAt = membership.lastError == nil ? nil : instant.date
                    try await nic.save(on: tx)
                }
            }
        }
    }

    /// What an interface's row says after a membership observation was recorded.
    private struct PortMembership: Equatable {
        var status: String
        var lastError: String?

        init(status: String) { self.status = status }

        /// A VM's agent reads its port back. A blocked readback has no actuator
        /// error. Recognize the old agent's cached pre-create diagnostic too.
        init(_ observed: ObservedPortMembershipState, readsPortBack: Bool) {
            let isWaiting =
                readsPortBack && observed.status == .error && observed.optionalFailureClassification == .blocked
                && (!observed.hasLastError
                    || observed.lastError == "logical switch port \(observed.portName) does not exist yet")
            status = isWaiting ? "pending" : observed.status.protocolValue
            lastError = isWaiting ? nil : observed.optionalLastError
        }
    }

    /// Leaves out the observations that are on their interface's row already.
    /// Recording one again changes nothing, whatever the checks under the
    /// interface's lock say. An error is always recorded, for its time.
    private func newPortMemberships(
        among observations: [ObservedPortMembershipState], on db: any Database
    ) async throws -> [ObservedPortMembershipState] {
        guard !observations.isEmpty else { return [] }
        let ids = try observations.map { try UUID(protocolString: $0.interfaceID) }
        let vmInterfaces = try await VMNetworkInterface.query(on: db)
            .filter(\.$id ~~ ids)
            .filter(\.$securityGroupLastError == nil)
            .filter(\.$securityGroupLastErrorAt == nil)
            .field(\.$id).field(\.$securityGroupStatus)
            .all()
        let sandboxInterfaces = try await SandboxNetworkInterface.query(on: db)
            .filter(\.$id ~~ ids)
            .filter(\.$securityGroupLastError == nil)
            .filter(\.$securityGroupLastErrorAt == nil)
            .field(\.$id).field(\.$securityGroupStatus)
            .all()
        var vmStatus: [UUID: String] = [:]
        for nic in vmInterfaces { vmStatus[try nic.requireID()] = nic.securityGroupStatus }
        var sandboxStatus: [UUID: String] = [:]
        for nic in sandboxInterfaces { sandboxStatus[try nic.requireID()] = nic.securityGroupStatus }
        return zip(ids, observations).compactMap { id, observed in
            let recorded = (vmStatus[id] ?? sandboxStatus[id]).map(PortMembership.init(status:))
            return recorded == PortMembership(observed, readsPortBack: vmStatus[id] != nil) ? nil : observed
        }
    }

    // MARK: - Unrecognized workloads (STR-98)

    /// Decide what to do about the workloads an agent holds that its last sync
    /// did not list, and record each verdict as an `AgentWorkloadClaim`.
    ///
    /// This is the control-plane half of taking omission out of the
    /// destructive path. The agent no longer destroys what a sync forgot; it
    /// holds it and asks. Only one answer authorizes teardown:
    ///
    /// * **No row at all** — the workload really is a stray (its project was
    ///   deleted, its row was removed out of band). Tombstoned, at a
    ///   generation that outranks whatever the agent last applied.
    /// * **A row that maps to this very agent** — the sync that omitted it is
    ///   the bug. Never tombstoned, however many times it is reported.
    /// * **A row placed on another agent** — the node is very likely the same
    ///   host under a new `Agent` row (a re-enrollment, or a trust-domain
    ///   migration). Never tombstoned either: the fix is to re-point the
    ///   placement, which `AgentController.adoptWorkloads` does once an
    ///   operator confirms.
    ///
    /// Returns whether a tombstone was newly authorized or advanced, so the
    /// caller can nudge a sync rather than waiting a full period for it.
    func applyUnrecognizedWorkloads(
        _ report: ObservedStateReport,
        on db: Database
    ) async throws -> UnrecognizedOutcome {
        let existingClaims = try await AgentWorkloadClaim.query(on: db)
            .filter(\.$agentId == report.agentID)
            .all()

        // Everything this report mentions at all: an id that has dropped out
        // of both lists is gone from the host, which retires its claim.
        var mentioned: Set<ResourceKey> = []
        for vm in report.vms.values {
            mentioned.insert(ResourceKey(kind: .virtualMachine, id: try UUID(protocolString: vm.vmID)))
        }
        for sandbox in report.sandboxes.values {
            mentioned.insert(ResourceKey(kind: .sandbox, id: try UUID(protocolString: sandbox.sandboxID)))
        }
        for entry in report.unrecognized.values {
            mentioned.insert(ResourceKey(kind: entry.kind.resourceKind, id: try UUID(protocolString: entry.workloadID)))
        }

        var claimsByKey = Dictionary(
            existingClaims.map { (ResourceKey(kind: $0.resourceKind, id: $0.resourceID), $0) },
            uniquingKeysWith: { first, _ in first }
        )

        // Retire claims for workloads the host no longer has: the tombstoned
        // ones because the teardown converged, the held ones because whatever
        // was holding them is over.
        var staleClaims = claimsByKey.filter { !mentioned.contains($0.key) }

        // Also retire a tombstone whose record has come back — a restored
        // database, an operator re-creating the row. The workload is described
        // again, so this sync lists it and the agent's own diff would ignore
        // the tombstone anyway; leaving the claim would ship a contradictory
        // "keep this / destroy this" pair on every sync forever.
        let reportedUnrecognized = Set(
            try report.unrecognized.values.map {
                ResourceKey(kind: $0.kind.resourceKind, id: try UUID(protocolString: $0.workloadID))
            })
        let revivable = claimsByKey.filter {
            $0.value.disposition == .tombstoned && !reportedUnrecognized.contains($0.key)
                && !staleClaims.keys.contains($0.key)
        }
        if !revivable.isEmpty {
            var revived: Set<ResourceKey> = []
            let vmCandidates = revivable.keys.filter { $0.kind == .virtualMachine }.map(\.id)
            if !vmCandidates.isEmpty {
                for id in try await VM.query(on: db).filter(\.$id ~~ vmCandidates).all().compactMap(\.id) {
                    revived.insert(ResourceKey(kind: .virtualMachine, id: id))
                }
            }
            let sandboxCandidates = revivable.keys.filter { $0.kind == .sandbox }.map(\.id)
            if !sandboxCandidates.isEmpty {
                for id in try await Sandbox.query(on: db).filter(\.$id ~~ sandboxCandidates).all()
                    .compactMap(\.id)
                {
                    revived.insert(ResourceKey(kind: .sandbox, id: id))
                }
            }
            for (key, claim) in revivable where revived.contains(key) {
                staleClaims[key] = claim
            }
        }

        // One delete for the whole set: a database restored from backup makes
        // a 500-VM host report 500 strays at once, and this runs on every
        // report, ahead of the reconciliation it precedes.
        if !staleClaims.isEmpty {
            try await AgentWorkloadClaim.query(on: db)
                .filter(\.$id ~~ staleClaims.values.compactMap(\.id))
                .delete()
            for (key, claim) in staleClaims {
                claimsByKey.removeValue(forKey: key)
                app.logger.info(
                    "Agent no longer holds a workload it claimed; claim retired",
                    metadata: [
                        "strato.agent.id": .string(report.agentID),
                        "resourceKind": .string(key.kind.rawValue),
                        "resourceId": .string(key.id.uuidString),
                        "disposition": .string(claim.disposition.rawValue),
                    ])
            }
        }

        // Held claims this report doesn't re-decide keep the disposition they
        // already have; the loop below adds the ones it decides. Counted so
        // the gauge answers "is this still happening", which the transition
        // counter cannot.
        var outcome = UnrecognizedOutcome()
        for (key, claim) in claimsByKey
        where claim.disposition == .held && !reportedUnrecognized.contains(key) {
            outcome.heldByReason[claim.reasonBucket, default: 0] += 1
        }
        guard !report.unrecognized.values.isEmpty else { return outcome }

        // One query per kind for the rows behind the reported ids — including
        // rows placed on *other* agents, which is the whole re-point signal.
        let vmIDs = try report.unrecognized.values.filter { $0.kind == .vm }.map {
            try UUID(protocolString: $0.workloadID)
        }
        let sandboxIDs = try report.unrecognized.values.filter { $0.kind == .sandbox }.map {
            try UUID(protocolString: $0.workloadID)
        }
        var vmPlacements: [UUID: WorkloadPlacement] = [:]
        if !vmIDs.isEmpty {
            for vm in try await VM.query(on: db).filter(\.$id ~~ vmIDs).all() {
                guard let id = vm.id else { continue }
                vmPlacements[id] = WorkloadPlacement(agentId: vm.hypervisorId)
            }
        }
        var sandboxPlacements: [UUID: WorkloadPlacement] = [:]
        if !sandboxIDs.isEmpty {
            for sandbox in try await Sandbox.query(on: db).filter(\.$id ~~ sandboxIDs).all() {
                guard let id = sandbox.id else { continue }
                sandboxPlacements[id] = WorkloadPlacement(agentId: sandbox.hypervisorId)
            }
        }
        let volumeIDs = try report.unrecognized.values.filter { $0.kind == .volume }.map {
            try UUID(protocolString: $0.workloadID)
        }
        var volumePlacements: [UUID: WorkloadPlacement] = [:]
        if !volumeIDs.isEmpty {
            let replicas = try await VolumeService.replicas(volumeIDs: volumeIDs, on: db)
            for volumeID in volumeIDs {
                guard let rows = replicas[volumeID] else { continue }
                let placed = rows.first(where: { $0.agentId == report.agentID }) ?? rows.first
                volumePlacements[volumeID] = WorkloadPlacement(agentId: placed?.agentId)
            }
        }

        // Snapshot artifacts (STR-150). One map across the three families,
        // populated per family from its own table: ids are UUIDs, so an id can
        // only ever belong to one, and merging them here keeps the lookup below
        // a single expression per kind rather than three near-identical ones.
        var snapshotPlacements: [UUID: WorkloadPlacement] = [:]
        try await collectSnapshotPlacements(
            VolumeSnapshot.self, kind: .volumeSnapshot, from: report, into: &snapshotPlacements, on: db)
        try await collectSnapshotPlacements(
            VMSnapshot.self, kind: .vmCheckpoint, from: report, into: &snapshotPlacements, on: db)
        try await collectSnapshotPlacements(
            SandboxSnapshot.self, kind: .sandboxSnapshot, from: report, into: &snapshotPlacements, on: db)

        // New claims accumulate for one batched create at the end — see the
        // stale-delete note above for why this path can't afford a round trip
        // per workload.
        var newClaims: [AgentWorkloadClaim] = []
        for entry in report.unrecognized.values {
            let workloadID = try UUID(protocolString: entry.workloadID)
            let key = ResourceKey(kind: entry.kind.resourceKind, id: workloadID)
            // An exhaustive switch, not a ternary: the two-kind ternary this
            // replaces would have silently bucketed a volume entry into the
            // sandbox lookup, and "no sandbox row with that id" reads as "no
            // row at all" — which is what authorizes a teardown.
            let placement: WorkloadPlacement?
            switch entry.kind {
            case .vm: placement = vmPlacements[workloadID]
            case .sandbox: placement = sandboxPlacements[workloadID]
            case .volume: placement = volumePlacements[workloadID]
            case .volumeSnapshot: placement = snapshotPlacements[workloadID]
            case .vmCheckpoint: placement = snapshotPlacements[workloadID]
            case .sandboxSnapshot: placement = snapshotPlacements[workloadID]
            case .unspecified, .UNRECOGNIZED: throw AgentProtocolDecodeError.invalidField
            }
            let existing = claimsByKey[key]

            guard let placement else {
                // No row: teardown is authorized. The generation must outrank
                // what the agent last applied, or its staleness guard drops
                // the tombstone and the stray would be held forever.
                let generation = max(entry.observedGeneration + 1, existing?.tombstoneGeneration ?? 0)
                let changed =
                    existing?.disposition != .tombstoned || existing?.tombstoneGeneration != generation
                try await upsertClaim(
                    existing,
                    agentId: report.agentID,
                    key: key,
                    disposition: .tombstoned,
                    tombstoneGeneration: generation,
                    reason: nil,
                    entry: entry,
                    pendingCreates: &newClaims,
                    on: db)
                if changed {
                    outcome.authorizedTeardown = true
                    app.logger.notice(
                        "Agent holds a workload with no control-plane record; authorizing teardown",
                        metadata: [
                            "strato.agent.id": .string(report.agentID),
                            "resourceKind": .string(key.kind.rawValue),
                            "resourceId": .string(key.id.uuidString),
                            "observedStatus": .string((entry.hasStatus ? entry.status : "unknown")),
                            "tombstoneGeneration": .stringConvertible(generation),
                        ])
                    Telemetry.workloadTombstoned(kind: key.kind.rawValue)
                }
                continue
            }

            // A row exists. Nothing here can authorize a teardown — this is
            // the control plane failing to describe a workload it owns, and
            // destroying it would be acting on our own bug.
            let onThisAgent = placement.agentId == report.agentID
            let reason =
                onThisAgent
                ? AgentWorkloadClaim.heldRowPresentReason
                : AgentWorkloadClaim.heldOnOtherAgentReason(placement.agentId ?? "none")
            try await upsertClaim(
                existing,
                agentId: report.agentID,
                key: key,
                disposition: .held,
                tombstoneGeneration: nil,
                reason: reason,
                entry: entry,
                pendingCreates: &newClaims,
                on: db)
            outcome.heldByReason[
                onThisAgent
                    ? AgentWorkloadClaim.heldRowPresentReason
                    : AgentWorkloadClaim.heldOtherAgentBucket, default: 0] += 1
            if existing?.disposition != .held || existing?.reason != reason {
                var metadata: Logger.Metadata = [
                    "strato.agent.id": .string(report.agentID),
                    "resourceKind": .string(key.kind.rawValue),
                    "resourceId": .string(key.id.uuidString),
                    "observedStatus": .string((entry.hasStatus ? entry.status : "unknown")),
                ]
                if let placementAgentID = placement.agentId {
                    metadata["strato.agent.placement.id"] = .string(placementAgentID)
                }
                app.logger.error(
                    onThisAgent
                        ? "Agent holds a workload its own desired-state sync omitted; withholding teardown (sync assembly bug)"
                        : "Agent holds a workload placed on a different agent record; withholding teardown (re-point required)",
                    metadata: metadata)
                Telemetry.workloadTeardownWithheld(
                    reason: onThisAgent
                        ? AgentWorkloadClaim.heldRowPresentReason
                        : AgentWorkloadClaim.heldOtherAgentBucket)
            }
        }
        if !newClaims.isEmpty {
            try await newClaims.create(on: db)
        }
        return outcome
    }

    /// Where a workload row currently says it lives, or nil when the row is
    /// gone. `agentId` nil means the row exists but was never placed.
    struct WorkloadPlacement {
        let agentId: String?
    }

    /// Record one verdict, updating the existing claim in place so its
    /// `first_seen_at` keeps saying how long the situation has persisted.
    func upsertClaim(
        _ existing: AgentWorkloadClaim?,
        agentId: String,
        key: ResourceKey,
        disposition: WorkloadClaimDisposition,
        tombstoneGeneration: Int64?,
        reason: String?,
        entry: UnrecognizedWorkload,
        pendingCreates: inout [AgentWorkloadClaim],
        on db: Database
    ) async throws {
        guard let claim = existing else {
            pendingCreates.append(
                AgentWorkloadClaim(
                    agentId: agentId,
                    resourceKind: key.kind,
                    resourceID: key.id,
                    disposition: disposition,
                    tombstoneGeneration: tombstoneGeneration,
                    reason: reason,
                    observedGeneration: entry.observedGeneration,
                    observedStatus: entry.optionalStatus
                ))
            return
        }
        guard
            claim.disposition != disposition
                || claim.tombstoneGeneration != tombstoneGeneration
                || claim.reason != reason
                || claim.observedGeneration != entry.observedGeneration
                || claim.observedStatus != entry.optionalStatus
        else { return }  // unchanged: don't churn the row on every report
        claim.disposition = disposition
        claim.tombstoneGeneration = tombstoneGeneration
        claim.reason = reason
        claim.observedGeneration = entry.observedGeneration
        claim.observedStatus = entry.optionalStatus
        try await claim.save(on: db)
    }

}

extension Application {
    /// The observed-state report applier. Stateless and cheap to construct
    /// (it holds a reference), so it is materialized per access rather than
    /// stored — the same idiom as `resourceOperationCoordinator`.
    var observedStateApplier: ObservedStateApplier {
        ObservedStateApplier(app: self)
    }
}
