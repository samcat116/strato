import Fluent
import Foundation
import StratoShared
import Vapor

/// Starts and stops live migrations (STR-13, ADR 0015). Everything after the
/// start is driven by what the two agents report.
struct VMMigrationService {
    let app: Application

    // MARK: - Start

    /// Picks a target, reserves room there and records the migration. Both
    /// agents learn about it from desired state.
    func start(
        vmID: UUID, targetAgentID: UUID?, requestedByID: UUID?, on database: any Database
    ) async throws -> VMMigration {
        // One placement attempt per VM at a time, as everywhere else.
        let migration = try await AdvisoryLock.withSessionLock(
            .object(.vmPlacement, id: vmID), on: database,
            timeout: .seconds(30), pollInterval: .milliseconds(25), logger: app.logger,
            preserveCompletedValueOnReleaseFailure: true
        ) { connection in
            try await place(
                vmID: vmID, targetAgentID: targetAgentID, requestedByID: requestedByID,
                on: PinnedTransactionConnection(connection))
        }
        await ringDoorbells(migration)
        return migration
    }

    private func place(
        vmID: UUID, targetAgentID: UUID?, requestedByID: UUID?, on db: any Database
    ) async throws -> VMMigration {
        guard let vm = try await VM.find(vmID, on: db) else { throw Abort(.notFound, reason: "VM not found") }
        let subject = try await Subject.load(vm, on: db)
        let candidates = try await candidates(for: subject, named: targetAgentID, on: db)

        let budget = VMMigration.transferBudget(memoryBytes: vm.memory)
        let requirements = SchedulerService.placementRequirements(
            for: vm, architecture: subject.source.cpuArchitecture,
            siteID: subject.hasInterfaces ? subject.source.$site.id : nil, diskBytes: 0,
            keepingAdmission: true)
        // The reservation goes by the move rather than the VM, so that the end
        // of one attempt never releases the room of the next.
        let id = UUID()
        let selected: String
        do {
            selected = try await app.scheduler.selectAndReserveAgent(
                requirements: requirements, vmId: id.uuidString, from: candidates,
                coordination: app.coordination, vmName: vm.name,
                // Nothing on the target accounts for the guest until it arrives.
                reservationTTLSeconds: Int(budget + VMMigration.verdictBudget))
        } catch let error as SchedulerError {
            throw Abort(.conflict, reason: "No host can take this VM: \(error.description)")
        }

        do {
            guard let targetID = UUID(uuidString: selected) else { throw SchedulerError.noAvailableAgents }
            return try await db.transaction { tx in
                let lockedVolumes = try await VMMigration.lockVolumes(of: vmID, on: tx)
                guard try await vm.lockAndRefresh(on: tx), let current = try await VM.find(vmID, on: tx) else {
                    throw Abort(.notFound, reason: "VM not found")
                }
                // Asked again of the rows as they are now that nothing can
                // change the VM, its volumes or the members of its site.
                try await Site.lockMembership(subject.source.$site.id, for: .share, on: tx)
                let currentSubject = try await Subject.load(current, on: tx)
                guard current.generation == subject.vm.generation,
                    currentSubject.sourceID == subject.sourceID,
                    Set(currentSubject.volumes.compactMap(\.id)) == lockedVolumes,
                    SchedulerService.placementRequirements(
                        for: current, architecture: subject.source.cpuArchitecture,
                        siteID: currentSubject.hasInterfaces ? subject.source.$site.id : nil, diskBytes: 0,
                        keepingAdmission: true)
                        == requirements,
                    let target = try await Agent.find(targetID, on: tx),
                    try await refusal(of: target, for: currentSubject, on: tx) == nil
                else {
                    throw Abort(.conflict, reason: "The VM or its target host changed in the meantime. Try again.")
                }
                let now = try await ClusterClock.read(on: tx).date
                let migration = VMMigration(
                    id: id, vmID: vmID, sourceAgentID: subject.sourceID, targetAgentID: targetID,
                    requestedByID: requestedByID, deadline: now.addingTimeInterval(budget))
                try await migration.create(on: tx)
                return migration
            }
        } catch {
            await app.coordination.releaseReservation(agentId: selected, vmId: id.uuidString)
            throw error
        }
    }

    // MARK: - Eligibility

    /// A VM that may move, with what decides where to.
    struct Subject: Sendable {
        let vm: VM
        let source: Agent
        let sourceID: UUID
        let volumes: [Volume]
        let hasInterfaces: Bool

        static func load(_ vm: VM, on db: any Database) async throws -> Subject {
            let vmID = try vm.requireID()
            func refuse(_ reason: String) -> Abort { Abort(.conflict, reason: "This VM cannot be moved: \(reason)") }

            try await VMMigrationFreeze.requireSettled(vmID: vmID, on: db)
            guard vm.hypervisorType == .qemu else { throw refuse("only QEMU VMs can move while they run.") }
            guard vm.status == .running, vm.desiredStatus == .running else {
                throw refuse("it is not running.")
            }
            guard vm.isConverged else { throw refuse("an earlier change to it has not been applied yet.") }
            guard !vm.tpmEnabled else { throw refuse("its TPM state is kept on its current host.") }
            guard vm.kernelPath?.isEmpty ?? true else {
                throw refuse("it boots from a kernel file on its current host.")
            }
            guard try await VMSnapshot.query(on: db).filter(\.$vm.$id == vmID).count() == 0 else {
                throw refuse("it has checkpoints, which are kept on its current host. Delete them first.")
            }

            let volumes = try await Volume.query(on: db).filter(\.$vm.$id == vmID).with(\.$pool).all()
            for volume in volumes {
                guard volume.pool?.mode == .ceph else {
                    throw refuse("volume '\(volume.name)' is not in a Ceph pool, so no other host can reach it.")
                }
                guard volume.isConverged, volume.desiredStatus == .present else {
                    throw refuse("an earlier change to volume '\(volume.name)' has not been applied yet.")
                }
            }
            guard volumes.contains(where: { $0.volumeType == .boot }) else { throw refuse("it has no boot volume.") }

            guard let sourceID = vm.hypervisorId.flatMap(UUID.init(uuidString:)),
                let source = try await Agent.find(sourceID, on: db)
            else { throw refuse("it is not placed on a host.") }
            let instant = try await ClusterClock.read(on: db)
            guard source.isOnline(at: instant), !source.administrativelyOffline else {
                throw refuse("its host is offline.")
            }
            guard source.supportsLiveMigration else { throw refuse("live migration is not enabled on its host.") }
            let interfaces = try await VMNetworkInterface.query(on: db).filter(\.$vm.$id == vmID).count()
            guard interfaces == 0 || source.supportsInterVMNetworking(at: instant) else {
                throw refuse("its network exists only on its current host.")
            }
            return Subject(
                vm: vm, source: source, sourceID: sourceID, volumes: volumes, hasInterfaces: interfaces > 0)
        }
    }

    private func candidates(
        for subject: Subject, named targetAgentID: UUID?, on db: any Database
    ) async throws -> [SchedulableAgent] {
        let siteID = subject.source.$site.id
        let schedulable = await app.workloadPlacement.schedulableAgentsFromDatabase(
            serving: subject.vm.$project.id, on: db
        ).filter { $0.siteID == siteID }
        if let targetAgentID {
            guard let target = try await Agent.find(targetAgentID, on: db) else {
                throw Abort(.notFound, reason: "Target agent not found")
            }
            if let reason = try await refusal(of: target, for: subject, on: db) {
                throw Abort(.conflict, reason: "The chosen host cannot take this VM: \(reason).")
            }
            let named = schedulable.filter { $0.id == targetAgentID.uuidString }
            guard !named.isEmpty else {
                throw Abort(.conflict, reason: "The chosen host cannot take this VM: its agent is not connected.")
            }
            return named
        }

        let ids = schedulable.compactMap { UUID(uuidString: $0.id) }.filter { $0 != subject.sourceID }
        var eligible: Set<String> = []
        var reasons: Set<String> = []
        for agent in ids.isEmpty ? [] : try await Agent.query(on: db).filter(\.$id ~~ ids).all() {
            if let reason = try await refusal(of: agent, for: subject, on: db) {
                reasons.insert(reason)
            } else if let id = agent.id?.uuidString {
                eligible.insert(id)
            }
        }
        guard !eligible.isEmpty else {
            throw Abort(
                .conflict,
                reason: reasons.isEmpty
                    ? "No other host in this VM's site is online."
                    : "No other host in this VM's site can take it. Reasons found: "
                        + reasons.sorted().joined(separator: "; ") + ".")
        }
        return schedulable.filter { eligible.contains($0.id) }
    }

    /// Why `target` cannot take the VM, or nil. Room for it is the scheduler's
    /// question. Worded to follow a colon.
    private func refusal(of target: Agent, for subject: Subject, on db: any Database) async throws -> String? {
        let targetID = try target.requireID()
        let instant = try await ClusterClock.read(on: db)
        guard targetID != subject.sourceID else { return "the VM already runs there" }
        guard target.$site.id == subject.source.$site.id else { return "it is in another site" }
        guard try await !CollectionOfOne(target).serving(projectID: subject.vm.$project.id, on: db).isEmpty else {
            return "it does not serve the VM's organization or folder"
        }
        guard target.isOnline(at: instant), !target.administrativelyOffline else { return "it is offline" }
        guard target.liveMigrationEndpoint != nil else { return "live migration is not enabled on it" }
        // Emulated and hardware-accelerated guests have different CPUs, also of the same type.
        guard subject.source.hypervisors.acceleratesQEMU == target.hypervisors.acceleratesQEMU else {
            return "only one of the two hosts has hardware acceleration"
        }
        // The guest keeps the CPU it booted with.
        if subject.vm.cpuType == .host {
            guard let model = subject.source.hostInfo?.cpuModel, model == target.hostInfo?.cpuModel else {
                return "its CPU model differs from that of the VM's current host, whose own CPU the VM uses"
            }
        } else {
            guard let vendor = subject.source.hostInfo?.cpuVendor, vendor == target.hostInfo?.cpuVendor else {
                return "its CPU is from another vendor than that of the VM's current host"
            }
            guard target.hypervisors.offers(subject.vm.cpuType) else {
                return "it cannot run the VM's CPU type '\(subject.vm.cpuType.rawValue)'"
            }
        }
        guard !subject.hasInterfaces || target.supportsInterVMNetworking(at: instant) else {
            return "it cannot provide the VM's network"
        }
        let networkIDs = try await VMNetworkInterface.query(on: db)
            .filter(\.$vm.$id == subject.vm.requireID()).all().map(\.logicalNetworkID)
        guard
            try await !IPv6OnlyNetworkSupport.unusableHosts(forNetworkIDs: networkIDs, on: db)
                .contains(where: { $0.id == targetID })
        else { return "its agent is too old for the VM's network, which has no IPv4" }
        for volume in subject.volumes {
            guard
                StoragePool.agentCanReach(agent: target, pool: volume.pool, replicaAgentIds: [], at: instant)
            else { return "it cannot reach the VM's Ceph pool" }
            guard volume.ioLimits == nil || target.supportsVolumeIOLimits(at: instant) else {
                return "it cannot apply the VM's volume I/O limits"
            }
        }
        // It may still hold what an earlier move left there.
        let leftovers = try await VMMigration.involving(agentID: targetID, on: db)
        guard !leftovers.contains(where: { $0.$vm.id == subject.vm.id }) else {
            return "it has not finished cleaning up after an earlier move of this VM"
        }
        return nil
    }

    // MARK: - Cancel

    /// Asks for the move to stop. Whether it does depends on whether the guest
    /// has arrived already.
    ///
    /// - Parameter targetIsGone: the caller's word that the target host is off
    ///   for good. It stands in for the target's own answer, so it resumes a
    ///   guest that was already handed over. If the target does run the guest,
    ///   both copies write to the same disks.
    func cancel(_ id: UUID, targetIsGone: Bool = false, on db: any Database) async throws -> VMMigration {
        let cancelled = try await VMMigration.withLocked(id, on: db) {
            migration, vm, tx -> (migration: VMMigration, moved: GuestIdentityAudit.Subject?) in
            let instant = try await ClusterClock.read(on: tx)
            switch migration.status {
            case .running, .cancelling: break
            case .completing, .succeeded: throw Abort(.conflict, reason: "The VM has already moved.")
            case .reverting: throw Abort(.conflict, reason: "This move is already being undone.")
            case .failed, .cancelled: throw Abort(.conflict, reason: "This move has already ended.")
            }
            if targetIsGone {
                if let target = try await Agent.find(migration.targetAgentID, on: tx), target.isOnline(at: instant) {
                    throw Abort(.conflict, reason: "The target host is online, so it can answer for itself.")
                }
                migration.targetPhase = .absent
            }
            migration.requestCancel(at: instant.date)
            return (migration, try await apply(migration, vm: vm, at: instant, on: tx))
        }
        guard let (cancelled, moved) = cancelled else { throw Abort(.notFound, reason: "Migration not found") }
        await audit(moved, by: cancelled)
        await settleReservation(cancelled)
        await ringDoorbells(cancelled)
        return cancelled
    }

    // MARK: - Progress

    /// Re-evaluates a locked migration and saves it, moving the VM to the
    /// target if the guest has arrived there.
    ///
    /// Returns the identity that such a move took from the source, for `audit`
    /// once the transaction has committed.
    func apply(
        _ migration: VMMigration, vm: VM, at instant: ClusterInstant, on tx: any Database
    ) async throws -> GuestIdentityAudit.Subject? {
        var moved: GuestIdentityAudit.Subject?
        if migration.advance(at: instant.date) {
            let source = migration.sourceAgentID.uuidString
            guard vm.hypervisorId == source else {
                throw Abort(.internalServerError, reason: "A migrating VM was placed elsewhere in the meantime")
            }
            let target = migration.targetAgentID.uuidString
            moved = try await GuestIdentityAudit.Subject.certified(.init(vm), on: tx)
            vm.hypervisorId = target
            try await vm.save(on: tx)
            for volume in try await Volume.query(on: tx).filter(\.$vm.$id == vm.requireID()).sort(\.$id).all() {
                guard try await volume.lockAndRefresh(on: tx) else { continue }
                volume.attachedAgentId = target
                volume.reconcilerAgentId = target
                try await volume.save(on: tx)
            }
            app.logger.notice("A VM moved to another agent", metadata: metadata(migration))
        }
        try await migration.save(on: tx)
        if migration.finishedAt == instant.date {
            app.logger.notice(
                "A live migration ended",
                metadata: metadata(migration).merging(
                    [
                        "status": .string(migration.status.rawValue),
                        "error": .string(migration.error ?? ""),
                    ], uniquingKeysWith: { _, new in new }))
        }
        return moved
    }

    func audit(_ moved: GuestIdentityAudit.Subject?, by migration: VMMigration) async {
        guard let moved else { return }
        await GuestIdentityAudit.invalidated(
            moved, because: .placementChanged, newAgentID: migration.targetAgentID.uuidString, app: app)
    }

    /// The reservation stands in for a guest that no report accounts for. Once
    /// the guest is on the target, or never will be, it has to go.
    func settleReservation(_ migration: VMMigration) async {
        guard migration.status != .running, migration.status != .cancelling, let id = migration.id else { return }
        await app.coordination.releaseReservation(
            agentId: migration.targetAgentID.uuidString, vmId: id.uuidString)
    }

    func ringDoorbells(_ migration: VMMigration) async {
        await app.agentService.syncDesiredState(agentId: migration.sourceAgentID.uuidString)
        await app.agentService.syncDesiredState(agentId: migration.targetAgentID.uuidString)
    }

    func metadata(_ migration: VMMigration) -> Logger.Metadata {
        [
            "strato.vm.id": .string(migration.$vm.id.uuidString),
            "migrationId": .string(migration.id?.uuidString ?? ""),
            "strato.agent.source.id": .string(migration.sourceAgentID.uuidString),
            "strato.agent.target.id": .string(migration.targetAgentID.uuidString),
        ]
    }

    // MARK: - Sweep

    /// Acts on deadlines. Each row is judged under its own lock, so replicas
    /// may run this at the same time.
    func sweep(at instant: ClusterInstant) async {
        let overdue: [UUID]
        do {
            overdue = try await VMMigration.query(on: app.db)
                .filter(\.$status ~~ [.running, .completing, .reverting])
                .filter(\.$deadline <= instant.date)
                .all().compactMap(\.id)
        } catch {
            app.logger.error("Live migration sweep failed: \(error)")
            return
        }
        for id in overdue {
            do {
                let outcome = try await VMMigration.withLocked(id, on: app.db) {
                    migration, vm, tx -> (migration: VMMigration, moved: GuestIdentityAudit.Subject?)? in
                    guard migration.expire(at: instant.date) else { return nil }
                    return (migration, try await apply(migration, vm: vm, at: instant, on: tx))
                }
                guard let (expired, moved) = outcome ?? nil else { continue }
                await audit(moved, by: expired)
                await settleReservation(expired)
                await ringDoorbells(expired)
            } catch {
                // The others have deadlines of their own.
                app.logger.error(
                    "Could not act on a live migration's deadline",
                    metadata: ["migrationId": .string(id.uuidString), "error": .string("\(error)")])
            }
        }
    }
}
