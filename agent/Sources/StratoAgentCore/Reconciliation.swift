import Foundation
import Logging
import StratoShared
import Tracing

// Reconciliation phase 2 (issue #260): the agent-side reconcile loop.
//
// `Reconciler.plan` is the pure diff engine: it compares the control plane's
// authoritative desired set against what is actually present on this host and
// yields per-workload work items. The `Reconciler` actor drives those items
// onto the shared `SerialTaskQueue` lanes and tracks per-workload generations
// so replayed or reordered syncs cannot roll state backward. All runtime side
// effects go through `ReconcileActuator`, implemented by the Agent — this file
// stays free of hypervisor SDKs so the whole engine is unit-testable.
//
// Issue #417 generalized the engine over `WorkloadKind`: the diff, generation
// guard, retry policy, and failure classification are shared between VMs and
// sandboxes (deliberately not forked — two copies would drift); only the step
// vocabulary and the actuator routing differ per kind.
//
// STR-52 hung one more job off the same sync: each VM's `InstanceMetadata` is
// projected onto the `MetadataStore` the guest-facing IMDS reads. It is not
// actuation — no work item carries it — because a VM already in its desired
// status plans no steps. Mutable tags/keys do bump the generation (STR-66),
// while the hostname and service kill switch can still change at an equal one.
//
// STR-98 took omission out of the destructive path. A workload present here
// that a sync does not list is *held* and reported as unrecognized; it is torn
// down only when the control plane answers with an explicit tombstone (or an
// ordinary `.absent` entry). A blast-radius guard bounds how much of a host one
// sync's tombstones may remove.

// MARK: - Reconciler

/// One actor-isolated snapshot of the convergence fields carried together in
/// an observed-state record. Reading these as a unit prevents a heartbeat from
/// pairing an error from one transition with the generation of another.
public struct ConvergenceFacts: Equatable, Sendable {
    public let observedGeneration: Int64
    public let phase: String?
    public let lastError: String?
    public let failedGeneration: Int64?
    public let failureClassification: ObservedFailureClassification?
    public let guestConfigFailedGeneration: Int64?
}

public actor Reconciler {
    /// Backoff after each transient failure at one generation. Once the fourth
    /// attempt fails, the reconciler keeps trying hourly until the workload
    /// converges or a newer generation replaces it.
    static func transientRetryDelay(afterAttempt attempt: Int) -> TimeInterval {
        switch attempt {
        case ...1: 60
        case 2: 5 * 60
        case 3: 15 * 60
        default: 60 * 60
        }
    }

    /// Identity of one workload across the reconciler's bookkeeping: ids only
    /// collide across kinds by UUID accident, but the kind is what routes
    /// actuation, so generations/failures/phases must never be shared between
    /// a VM and a sandbox that happen to reuse an id.
    private struct WorkloadRef: Hashable {
        let kind: WorkloadKind
        let id: String

        init(_ item: ReconcileWorkItem) {
            self.kind = item.kind
            self.id = item.id
        }

        init(kind: WorkloadKind, id: String) {
            self.kind = kind
            self.id = id
        }
    }

    private struct ConvergenceFailure {
        var generation: Int64
        var attempts: Int
        var lastError: String
        var classification: FailureClassification
        var retryNotBefore: Date?
        var guestConfigFailed = false
        /// Whether the warning and process-local counter for a terminal
        /// permanent failure have already been emitted for this generation.
        var terminalSuppressionReported = false
        /// How many times a `blocked` item has now re-reported the same reason.
        ///
        /// Blocked items burn no attempt, so `attempts` cannot say how long one
        /// has been stuck — it reads 0 forever. This is what a periodic re-log
        /// counts, so an operator who starts tailing after the first refusal
        /// still learns, at error level, that a volume has been waiting hours
        /// on a guest nobody stopped.
        var blockedRepeats: Int = 0
    }

    private let actuator: any ReconcileActuator
    private let queue: SerialTaskQueue
    private let logger: Logger
    private let teardownGuard: TeardownGuard
    /// What this host's metadata service serves, projected from each sync's
    /// `DesiredVMState.metadata` (STR-52).
    private let metadataStore: MetadataStore
    /// Injectable wall clock for deterministic backoff tests.
    private let now: @Sendable () -> Date

    /// Last generation fully applied per workload. Rejects older syncs (the
    /// generation guard) and feeds `observed_generation` in reports.
    private var lastApplied: [WorkloadRef: Int64] = [:] {
        didSet { appliedRevision += 1 }
    }
    /// Moves whenever a workload converges, also at a generation it already
    /// had. A report compares it across a slow read of this host's volumes, so
    /// that what was read before a change never vouches for the generation
    /// after it.
    public private(set) var appliedRevision: UInt64 = 0
    /// Highest generation admitted for execution per workload (STR-376):
    /// replay protection, kept apart from `lastApplied`, which is observed
    /// success.
    ///
    /// It advances when an item is admitted, before any fallible side
    /// effect, and never moves back on failure. Without it, a generation that
    /// partially applied and then failed left only `lastApplied` (the older
    /// success) and an equal-generation failure check behind, so a delayed
    /// generation between the two was admitted, could undo the partial
    /// change, and on success cleared the newer failure. Retries of the
    /// accepted generation and anything newer stay admissible.
    ///
    /// Tombstones raise the floor but are not checked against it: the control
    /// plane mints their generation from the reported `observed_generation`
    /// (last success + 1), which can sit below a generation that was accepted
    /// and failed. Refusing them would keep a row-less workload alive forever.
    ///
    /// In-process, like `lastApplied`: a restarted agent starts with no floor
    /// and its first sync, a full snapshot of current intent, sets it again.
    /// Durable edge nonces (STR-151) are what keep reboots and restores from
    /// replaying across that restart; this map does not need to.
    private var accepted: [WorkloadRef: Int64] = [:]
    /// Generation currently being converged per workload, so the periodic
    /// sync doesn't stack duplicate work behind a long-running item (e.g. a
    /// multi-GB image download).
    private var inFlight: [WorkloadRef: Int64] = [:]
    /// Human-readable current step per in-flight workload, surfaced as
    /// `convergencePhase` in observed reports.
    private var currentPhase: [WorkloadRef: String] = [:]
    private var failures: [WorkloadRef: ConvergenceFailure] = [:]
    /// The most recent sync this host could plan against, kept so that work
    /// waiting on a local dependency can be planned again without another one
    /// (STR-385). Nil until the first sync, and after one that arrived while
    /// the host could not enumerate its own workloads.
    private var latestSync: DesiredStateMessage?
    /// The traces that came with `latestSync`.
    private var requestTraces: RequestTraces?
    /// Workloads whose last pass stopped at `waitingOnDependency`. Tombstones
    /// are left out: every teardown is admitted through the blast-radius
    /// guard, which judges a whole sync.
    private var waiting: Set<WorkloadRef> = []
    /// Counts the local changes that could have satisfied a dependency. An item
    /// compares it across its own pass, so a dependency that lands between the
    /// check that missed it and the wait being recorded is not lost.
    private var dependencyEpoch: UInt64 = 0
    /// Coalesces a burst of convergences into one re-plan of the waiting set.
    private var waitingRetryQueued = false
    /// Number of permanent failures that have suppressed their first retry.
    /// Process-local by design; it resets when the agent restarts.
    public private(set) var retryCapSuppressions = 0
    /// Workloads this host holds that the last sync neither listed nor
    /// tombstoned, re-derived wholesale on every sync and reported to the
    /// control plane until it decides what they are.
    private var unrecognized: [UnrecognizedWorkload] = []
    /// Everything the last sync wanted absent, with the generation that asked,
    /// re-derived wholesale on every sync. Limited to families whose inventory
    /// this host could read, because an unreadable store proves no absence.
    private var wantedAbsent: [WorkloadRef: Int64] = [:]
    /// Set while the most recent sync's teardowns were refused by the
    /// blast-radius guard; cleared by the first sync that passes it.
    private var teardownRefusal: ObservedTeardownRefusal?

    /// `metadataStore` is passed in rather than owned, because the reconciler
    /// only writes it — the guest-facing listener reads the same instance. It
    /// is required rather than defaulted for exactly that reason: a reconciler
    /// handed its own private store would write metadata nobody can serve, and
    /// nothing about that failure is visible from either side.
    public init(
        actuator: any ReconcileActuator,
        queue: SerialTaskQueue,
        logger: Logger,
        teardownGuard: TeardownGuard = TeardownGuard(),
        metadataStore: MetadataStore,
        now: @escaping @Sendable () -> Date = Date.init
    ) {
        self.actuator = actuator
        self.queue = queue
        self.logger = logger
        self.teardownGuard = teardownGuard
        self.metadataStore = metadataStore
        self.now = now
    }

    // MARK: Report accessors

    public func facts(for id: String, kind: WorkloadKind = .vm) -> ConvergenceFacts {
        let ref = WorkloadRef(kind: kind, id: id)
        let failure = failures[ref]
        let classification: ObservedFailureClassification? =
            switch failure?.classification {
            case .transient: .transient
            case .permanent: .permanent
            case .blocked: .blocked
            case .waitingOnDependency, nil: nil
            }
        return ConvergenceFacts(
            observedGeneration: lastApplied[ref] ?? 0,
            phase: currentPhase[ref],
            lastError: failure?.lastError,
            failedGeneration: failure?.generation,
            failureClassification: classification,
            guestConfigFailedGeneration: failure?.guestConfigFailed == true ? failure?.generation : nil)
    }

    public func observedGeneration(for id: String, kind: WorkloadKind = .vm) -> Int64 {
        facts(for: id, kind: kind).observedGeneration
    }

    public func convergencePhase(for id: String, kind: WorkloadKind = .vm) -> String? {
        facts(for: id, kind: kind).phase
    }

    public func lastError(for id: String, kind: WorkloadKind = .vm) -> String? {
        facts(for: id, kind: kind).lastError
    }

    /// The generation whose convergence produced `lastError(for:kind:)`.
    /// Reported alongside the error so the control plane can tell a failure
    /// of the *current* generation from a stale one still carried on
    /// heartbeats.
    public func failedGeneration(for id: String, kind: WorkloadKind = .vm) -> Int64? {
        facts(for: id, kind: kind).failedGeneration
    }

    /// The retry contract accompanying the reported failure. A dependency wait
    /// is never stored as a failure and therefore never reaches this accessor.
    public func failureClassification(
        for id: String, kind: WorkloadKind = .vm
    ) -> ObservedFailureClassification? {
        facts(for: id, kind: kind).failureClassification
    }

    /// Workloads this host holds that the control plane has not accounted for
    /// (STR-98), for the observed-state report. The agent keeps running them
    /// meanwhile; only a tombstone in a later sync removes one.
    public func unrecognizedWorkloads() -> [UnrecognizedWorkload] {
        unrecognized
    }

    /// Deletions this host can vouch for (STR-386): the last sync wanted the
    /// workload absent, and this process either finished deleting it or found
    /// it already gone, at that same generation.
    ///
    /// The second case is the one that matters. An agent that restarts between
    /// finishing a teardown and reporting it has nothing left to do and no
    /// memory of having done it, so only answering the `.absent` entry tells
    /// the control plane apart from a host that lost its inventory.
    ///
    /// The caller still drops anything the report lists as present: this map
    /// follows syncs, and a report can observe the host after the last one.
    public func confirmedAbsences() -> [ConfirmedWorkloadAbsence] {
        wantedAbsent.compactMap { ref, generation in
            guard inFlight[ref] == nil, let applied = lastApplied[ref], applied >= generation,
                let workloadId = UUID(uuidString: ref.id)
            else { return nil }
            return ConfirmedWorkloadAbsence(kind: ref.kind, workloadId: workloadId, generation: generation)
        }
        .sorted { $0.workloadID < $1.workloadID }
    }

    /// The blast-radius guard's refusal of the most recent sync's teardowns,
    /// if it tripped, for the observed-state report.
    public func lastTeardownRefusal() -> ObservedTeardownRefusal? {
        teardownRefusal
    }

    /// Workloads of `kind` currently converging that may not exist on their
    /// runtime yet (mid-create), so report assembly can still surface their
    /// progress.
    public func inFlightWorkloads(kind: WorkloadKind) -> [String: Int64] {
        var result: [String: Int64] = [:]
        for (ref, generation) in inFlight where ref.kind == kind {
            result[ref.id] = generation
        }
        return result
    }

    /// Workloads of `kind` whose last convergence attempt failed, with the
    /// failing generation and error. Report assembly includes these even when
    /// the workload has no runtime presence at all (e.g. a create that never
    /// got off the ground) — otherwise the control plane could never learn
    /// why and would wait out the operation's full completion budget.
    public func failedConvergences(
        kind: WorkloadKind
    ) -> [String: (generation: Int64, error: String, classification: ObservedFailureClassification)] {
        var result: [String: (generation: Int64, error: String, classification: ObservedFailureClassification)] = [:]
        for (ref, failure) in failures where ref.kind == kind {
            guard let classification = failureClassification(for: ref.id, kind: ref.kind) else { continue }
            result[ref.id] = (failure.generation, failure.lastError, classification)
        }
        return result
    }

    // MARK: Applying a sync

    /// Diff a desired-state sync against reality and enqueue the work. Returns
    /// quickly — long convergence actions run on the per-workload lanes.
    ///
    /// Volume and snapshot desired lists are authoritative in the current wire
    /// schema. Local observations remain optional: a backend that cannot
    /// enumerate its store must skip that family rather than treating unknown
    /// presence as empty.
    public func apply(_ message: DesiredStateMessage) async {
        // Validate direct callers as well as transport dispatch before metadata,
        // planning, generation tracking, or workload effects can change.
        var message = message
        do {
            try message.validateProtocol()
            try message.normalizeProtocolValues()
        } catch {
            logger.error("Refusing invalid desired-state snapshot")
            return
        }

        // Instance metadata is recorded before anything else this sync does,
        // and deliberately outside the presence guard below: the store is a
        // projection of what the control plane said, not of what this host
        // holds, so an agent that cannot enumerate its own workloads can still
        // serve their guests fresh metadata — which is the fail-static posture
        // the whole IMDS design rests on.
        //
        // It is not carried on a work item either. A VM already in its desired
        // status plans no steps at all; mutable tag/key edits advance the
        // generation without inventing a hypervisor action, while hostname and
        // service-switch edits can still arrive at an equal generation. Routing
        // the document through actuation would drop both shapes of edit.
        await recordMetadata(message.vms.values)

        // An agent that cannot enumerate its own workloads converges nothing
        // (STR-138). Every item this sync could plan rests on the presence
        // snapshot being an account of the host: absence would read as
        // "create it", and a create against a workload that is in fact still
        // running opens a second writer on its disk image. Refusing to
        // converge is strictly safer than converging against a host we can't
        // see, and it is not silent — the report carries the condition and the
        // host advertises no capacity, so nothing new lands here either.
        //
        // Volumes fall under the same refusal even though their *presence*
        // comes from the storage backend rather than the manifest, and so is
        // readable while it is not (STR-148). Their attachments are not: the
        // agent's record of what is plugged into which VM rides the VM's
        // manifest entry, so a blind host would report every volume detached
        // and plan an attach for each one against a guest that already has it.
        guard await actuator.presenceIsComplete() else {
            logger.error(
                "Ignoring desired-state sync: this host's workloads are unknown, so nothing can be converged against them",
                metadata: [
                    "syncId": .string(message.syncID),
                    "desiredVMs": .stringConvertible(message.vms.values.count),
                ])
            latestSync = nil
            // Nothing can be held against a host we cannot see, and last
            // sync's held set describes a reality we no longer observe. The
            // same goes for vouching that something is gone from it.
            wantedAbsent = [:]
            if !unrecognized.isEmpty {
                unrecognized = []
                await actuator.convergenceDidChange()
            }
            return
        }

        latestSync = message
        requestTraces = RequestTraces(message)
        await actuator.prepareManagedVolumeInventory(
            from: message.vms.values, desiredVolumes: message.volumes.values)

        let plan = await planConvergence(of: message)

        // Wholesale replacement, including the sandbox half's absence when the
        // control plane doesn't speak sandbox sync: the report must describe
        // what *this* sync failed to account for, never an older one's leftovers.
        let heldChanged = unrecognized != plan.unrecognized
        unrecognized = plan.unrecognized
        wantedAbsent = plan.wantedAbsent
        var items = plan.items
        let refusalChanged = applyTeardownGuard(
            to: &items, syncId: message.syncID, present: plan.population)

        // Kept out of the metadata literal, where it is slow to type-check. A closure, so it
        // still runs only when debug logging is on.
        let presentSnapshotCount = { () -> Int in
            plan.population.filter { $0.key.isSnapshotArtifact }.values.reduce(0, +)
        }
        logger.debug(
            "Applying desired-state sync",
            metadata: [
                "syncId": .string(message.syncID),
                "desiredVMs": .stringConvertible(message.vms.values.count),
                "presentVMs": .stringConvertible(plan.population[.vm] ?? 0),
                "desiredSandboxes": .stringConvertible(message.sandboxes.values.count),
                "presentSandboxes": .stringConvertible(plan.population[.sandbox] ?? 0),
                "desiredVolumes": .stringConvertible(message.volumes.values.count),
                "presentVolumes": .stringConvertible(plan.population[.volume] ?? 0),
                "desiredSnapshots": .stringConvertible(message.snapshots.values.count),
                "presentSnapshots": .stringConvertible(presentSnapshotCount()),
                "unrecognized": .stringConvertible(plan.unrecognized.count),
                "workItems": .stringConvertible(items.count),
            ])
        if !plan.unrecognized.isEmpty {
            logger.warning(
                "Holding workloads the control plane did not account for; awaiting its decision",
                metadata: [
                    "syncId": .string(message.syncID),
                    "count": .stringConvertible(plan.unrecognized.count),
                    "workloadIds": .string(
                        plan.unrecognized.map { "\($0.kind.protocolValue):\($0.workloadID)" }
                            .joined(separator: ",")),
                ])
        }

        let advancedWithoutWork = await admit(items)

        // Generations that advanced with no runtime work still need a fresh
        // report, or the control plane would wait a full heartbeat interval to
        // learn `observed_generation` caught up (and to complete operations).
        // Newly held workloads and teardown refusals report immediately for the
        // same reason: the held set is one half of a round trip the control
        // plane can only finish once it has seen it.
        if advancedWithoutWork || heldChanged || refusalChanged {
            await actuator.convergenceDidChange()
        }
    }

    /// One sync diffed against what this host holds right now.
    private struct ConvergencePlan {
        /// In enqueue order.
        var items: [ReconcileWorkItem]
        var unrecognized: [UnrecognizedWorkload]
        /// See `Reconciler.wantedAbsent`.
        var wantedAbsent: [WorkloadRef: Int64]
        /// Present workloads per kind, the teardown guard's denominators.
        var population: [WorkloadKind: Int]
    }

    /// Diff `message` against the host, without changing any reconciler state.
    /// The caller has already established that presence is complete.
    private func planConvergence(of message: DesiredStateMessage) async -> ConvergencePlan {
        let tombstones = message.tombstones.values
        let presentVMs = await actuator.observedPresence()
        // The durable half of the reconciler's memory (STR-151). `lastApplied`
        // is in-process and resets with the agent, which is exactly right for a
        // generation — an idempotent state converges again for free — and
        // exactly wrong for an edge, which would replay. Read once per sync and
        // shared by both planners.
        let appliedEdges = await actuator.observedEdgeNonces()
        let vmPlan = Self.plan(
            desired: message.vms.values, present: presentVMs, lastApplied: appliedGenerations(kind: .vm),
            presentSizing: await actuator.observedSizing(), tombstones: tombstones,
            appliedEdges: appliedEdges,
            presentNetworks: await actuator.observedNetworkSpecs(),
            presentFirecrackerMMDSInterfaces: await actuator.observedFirecrackerMMDSInterfaces(),
            clearableFailures: clearableFailures { $0 == .vm })
        var plan = ReconcilePlan(items: [], unrecognized: vmPlan.unrecognized)
        var absent: [WorkloadRef: Int64] = [:]
        for entry in message.vms.values where entry.desiredStatus == .absent {
            absent[WorkloadRef(kind: .vm, id: entry.vmID)] = entry.generation
        }
        for entry in message.sandboxes.values where entry.desiredStatus == .absent {
            absent[WorkloadRef(kind: .sandbox, id: entry.sandboxID)] = entry.generation
        }

        var volumePlan = ReconcilePlan()
        var presentVolumeCount = 0
        // Nil is the storage backend saying it cannot enumerate the store —
        // not that the store is empty. Planning against `[:]` would create
        // every desired volume afresh over bytes that are probably still there.
        if let presentVolumes = await actuator.observedVolumePresence() {
            presentVolumeCount = presentVolumes.count
            volumePlan = Self.planVolumes(
                desired: message.volumes.values, present: presentVolumes,
                lastApplied: appliedGenerations(kind: .volume), tombstones: tombstones,
                clearableFailures: clearableFailures { $0 == .volume })
            plan.unrecognized += volumePlan.unrecognized
            for entry in message.volumes.values where entry.desiredStatus == .absent {
                absent[WorkloadRef(kind: .volume, id: entry.volumeID)] = entry.generation
            }
        } else {
            logger.error(
                "Skipping the volume half of this sync: this host cannot enumerate its volume store",
                metadata: [
                    "syncId": .string(message.syncID),
                    "desiredVolumes": .stringConvertible(message.volumes.values.count),
                ])
        }

        var snapshotPlan = ReconcilePlan()
        var presentSnapshotCounts: [WorkloadKind: Int] = [:]
        // Nil is the record store saying it cannot enumerate what this host
        // holds — not that it holds nothing. Planning against `[:]` would
        // re-capture every desired artifact over bytes that are probably still
        // there.
        if let presentSnapshots = await actuator.observedSnapshotPresence() {
            for presence in presentSnapshots.values {
                guard case .managed(let artifact) = presence else { continue }
                presentSnapshotCounts[artifact.kind.workloadKind, default: 0] += 1
            }
            snapshotPlan = Self.planSnapshots(
                desired: message.snapshots.values, present: presentSnapshots,
                lastApplied: appliedSnapshotGenerations(), tombstones: tombstones,
                clearableFailures: clearableFailures { $0.isSnapshotArtifact })
            plan.unrecognized += snapshotPlan.unrecognized
            for entry in message.snapshots.values where entry.desiredStatus == .absent {
                absent[WorkloadRef(kind: entry.kind.workloadKind, id: entry.snapshotID)] = entry.generation
            }
        } else {
            logger.error(
                "Skipping the snapshot half of this sync: this host cannot enumerate the artifacts it holds",
                metadata: [
                    "syncId": .string(message.syncID),
                    "desiredSnapshots": .stringConvertible(message.snapshots.values.count),
                ])
        }

        let presentSandboxes = await actuator.observedSandboxPresence()
        let sandboxPlan = Self.planSandboxes(
            desired: message.sandboxes.values, present: presentSandboxes,
            lastApplied: appliedGenerations(kind: .sandbox), tombstones: tombstones,
            appliedEdges: appliedEdges, clearableFailures: clearableFailures { $0 == .sandbox })
        plan.unrecognized += sandboxPlan.unrecognized

        // Enqueue order matters even though multi-lane items already give
        // mutual exclusion: holding two lanes guarantees isolation, not
        // sequence. Volume data-plane work goes first so a volume exists before
        // a VM that references it is built. A newly created attached volume is
        // one item (`create`, then `attach`) that already holds the VM lane, so
        // it must join that first group too; otherwise its VM runs first and
        // cannot resolve the volume's local path. A resize of the boot volume
        // for a VM that is about to boot is data-plane work too, even though the
        // volume already carries an attachment and therefore holds the VM lane.
        // It must queue before that boot; putting it with attachment work lets
        // the boot win and makes the grow refuse itself against the now-running
        // guest (STR-242). Other attached resize work remains after VM items so
        // a shutdown requested in the same sync can run first. Remaining
        // attachment work goes there for the same reason: it queues behind that
        // VM's create/boot on the VM's own lane instead of racing it and burning
        // a dependency wait.
        //
        // Snapshot work goes last for the same reason volume attachment does:
        // a capture holds its parent's lane, so enqueuing it after the parent's
        // own items is what makes it queue *behind* that parent's create/boot
        // instead of racing it — and a checkpoint of a guest that is still
        // being built is not a checkpoint of anything.
        let bootingVMIDs = Set(
            vmPlan.items.lazy.filter { $0.steps.contains(.boot) }.map(\.id))
        let bootVolumeIDs = Set(
            message.vms.values.lazy
                .filter { bootingVMIDs.contains($0.vmID) }
                .flatMap { $0.spec.volumes.values.lazy.filter { $0.hasBootOrder && $0.bootOrder == 0 }.map(\.volumeID) }
        )
        let (volumeData, volumeAttachment) = volumePlan.items.partitioned {
            $0.laneKeys.count == 1 || $0.steps.contains(.create)
                || ($0.steps.contains(.resize) && bootVolumeIDs.contains($0.id))
        }
        let captureBeforeSuspension = Set(
            message.sandboxes.values.compactMap {
                $0.desiredStatus == .suspended && $0.hasSuspensionAfterSnapshotID ? $0.suspensionAfterSnapshotID : nil
            })
        let (requiredCaptures, remainingSnapshots) = snapshotPlan.items.partitioned {
            captureBeforeSuspension.contains($0.id) && $0.steps.contains(.create)
        }
        plan.items =
            volumeData + vmPlan.items + volumeAttachment + requiredCaptures + sandboxPlan.items + remainingSnapshots

        // A VM on its way to or from another host belongs to the live migration
        // (STR-13), whatever this sync says about it: the two may have been
        // assembled on either side of the moment ownership moved, and creating,
        // booting or deleting the guest here in between could start it twice.
        // Filtered after planning, so population and the other workloads' plans
        // are what they would have been.
        let frozen = await actuator.liveMigrationFreeze()
        if frozen != .none {
            plan.items.removeAll { frozen.covers($0) }
            plan.unrecognized.removeAll { frozen.covers(kind: $0.kind, id: $0.workloadID) }
            absent = absent.filter { !frozen.covers(kind: $0.key.kind, id: $0.key.id) }
        }

        var population: [WorkloadKind: Int] = [
            .vm: presentVMs.count,
            .sandbox: presentSandboxes.count,
            .volume: presentVolumeCount,
        ]
        population.merge(presentSnapshotCounts) { _, new in new }
        return ConvergencePlan(
            items: plan.items, unrecognized: plan.unrecognized, wantedAbsent: absent, population: population)
    }

    /// Accept and enqueue planned work. Returns whether any generation advanced
    /// without runtime work, which nothing else will report.
    private func admit(_ items: [ReconcileWorkItem]) async -> Bool {
        var advancedWithoutWork = false
        for item in items {
            guard shouldExecute(item) else { continue }
            let ref = WorkloadRef(item)
            // Accept before anything below can fail, so a generation that
            // partially applies still makes every older one stale (STR-376).
            accepted[ref] = max(accepted[ref] ?? item.generation, item.generation)

            // Converged-but-newer-generation items (no steps) just advance the
            // applied generation; no need to occupy the workload lane. Their
            // edges are still consumed — an entry that planned no work is the
            // superseded case (a reboot the control plane has since stopped
            // wanting), and leaving the nonce unrecorded is what would fire it
            // weeks later.
            // A newer no-step intent must still wait for an older pass on the
            // lane, or that pass can republish retired guest facts and regress
            // the generation after this withdrawal has been acknowledged.
            if item.steps.isEmpty, inFlight[ref] == nil {
                await actuator.retireGuestConfigObservation(item)
                await actuator.resourceEnforcementWillConverge(item)
                lastApplied[ref] = item.generation
                failures.removeValue(forKey: ref)
                if let edges = item.appliedEdges { await actuator.recordAppliedEdges(item, edges) }
                await actuator.resourceEnforcementDidConverge(item)
                advancedWithoutWork = true
                continue
            }

            inFlight[ref] = item.generation
            currentPhase[ref] = Self.queuedPhase
            let queuedAt = ContinuousClock.now
            let trace = requestTraces?.context(for: item) ?? .topLevel
            await queue.enqueue(keys: item.laneKeys) { [weak self] in
                let queued = ContinuousClock.now - queuedAt
                AgentTelemetry.recordReconcileQueueWait(kind: item.kind, elapsed: queued)
                await self?.execute(item, trace: trace, queued: queued)
            }
        }
        publishItemCounts()
        return advancedWithoutWork
    }

    // MARK: Retrying dependency waits

    /// Something on this host changed that work in `waiting` may have been
    /// waiting for: a workload came into existence, or an item let go of what it
    /// was holding (a restore permit, say) by finishing, well or badly.
    ///
    /// Without this the wait lasts until the next sync, and an idle long-poll
    /// holds that back for its whole window (STR-385). A new VM hits it
    /// routinely: its boot volume is materialized first and waits for the VM to
    /// attach to, then the VM is defined and waits for that volume's final size.
    ///
    /// The retry cannot spin. It fires only when an item leaves the waiting set
    /// or a workload is created, never because an item waited again.
    private func dependencyMayHaveLanded() async {
        dependencyEpoch &+= 1
        await retryWaitingWork()
    }

    /// Queue one re-plan of the waiting set, on the lane desired-state syncs
    /// use, so it cannot interleave with a newer sync being applied.
    private func retryWaitingWork() async {
        guard !waiting.isEmpty, !waitingRetryQueued else { return }
        waitingRetryQueued = true
        await queue.enqueue(keys: [MessageEnvelope.reconcileLane]) { [weak self] in
            await self?.replanWaitingWork()
        }
    }

    /// Plan the waiting workloads again from the desired state already held.
    ///
    /// They are re-planned rather than re-run because the first pass may have
    /// got part of the way: a volume that was created and could not attach needs
    /// an attach or a grow now, not another create. Everything else in the sync
    /// is left alone, so drift correction, blocked retries, the held set and
    /// teardowns keep the control plane's cadence.
    private func replanWaitingWork() async {
        waitingRetryQueued = false
        // Taken whole. An item that still has to wait puts itself back, and one
        // the plan no longer mentions has nothing left to wait for.
        let candidates = waiting
        waiting = []
        guard !candidates.isEmpty, let message = latestSync, await actuator.presenceIsComplete() else { return }
        let items = await planConvergence(of: message).items.filter {
            !$0.isTombstone && candidates.contains(WorkloadRef($0))
        }
        guard !items.isEmpty else { return }
        logger.debug(
            "Retrying work that was waiting on a dependency",
            metadata: [
                "syncId": .string(message.syncID),
                "workItems": .stringConvertible(items.count),
            ])
        if await admit(items) {
            await actuator.convergenceDidChange()
        }
    }

    /// Drop a sync's tombstoned teardowns when they would take out more of the
    /// host than the guard allows, and record why. Returns whether the recorded
    /// refusal changed, so `apply` can report it right away.
    ///
    /// Everything else in the sync still converges: a guard that also stopped
    /// boots and creates would turn a suspicious teardown batch into a total
    /// convergence outage, which is the failure it exists to prevent.
    /// Evaluated **per kind**, against that kind's own population.
    ///
    /// A single mixed denominator silently dilutes the protection for the kind
    /// that matters most: a host with 4 VMs and 40 volumes would let all 4 VMs
    /// be torn down (`400 > 1100` is false) where the VM-only denominator
    /// refuses it (`400 > 100`). Volumes are cheap and numerous relative to
    /// guests, so the dilution gets worse exactly as hosts get denser. Each
    /// kind is bounded by its own count instead, which is also what the guard's
    /// percentage means to an operator reading it.
    private func applyTeardownGuard(
        to items: inout [ReconcileWorkItem], syncId: String, present: [WorkloadKind: Int]
    ) -> Bool {
        var refusedKinds: Set<WorkloadKind> = []
        var reasons: [String] = []
        var refusedTeardowns = 0
        var refusedPresent = 0

        for kind in WorkloadKind.knownCases {
            let teardowns = items.filter { $0.isTombstone && $0.kind == kind }.count
            guard teardowns > 0 else { continue }
            let population = present[kind] ?? 0
            guard let reason = teardownGuard.refusal(teardowns: teardowns, present: population) else {
                continue
            }
            refusedKinds.insert(kind)
            reasons.append("\(kind.protocolValue): \(reason)")
            refusedTeardowns += teardowns
            refusedPresent += population
        }

        let previous = teardownRefusal
        guard !refusedKinds.isEmpty else {
            teardownRefusal = nil
            return previous != nil
        }
        // Only the refused kinds lose their teardowns; a kind that passed its
        // own guard still converges, for the same reason the guard never stops
        // boots and creates.
        items.removeAll { $0.isTombstone && refusedKinds.contains($0.kind) }
        let reason = reasons.joined(separator: " ")
        let refusal = ObservedTeardownRefusal(
            syncId: syncId, requestedTeardowns: refusedTeardowns, presentWorkloads: refusedPresent,
            reason: reason)
        teardownRefusal = refusal
        logger.error(
            "Refusing this sync's workload teardowns; blast-radius guard tripped",
            metadata: [
                "syncId": .string(syncId),
                "kinds": .string(refusedKinds.map(\.protocolValue).sorted().joined(separator: ",")),
                "requestedTeardowns": .stringConvertible(refusedTeardowns),
                "presentWorkloads": .stringConvertible(refusedPresent),
                "reason": .string(reason),
            ])
        return previous != refusal
    }

    /// Applied generations across all three artifact families in one map.
    /// `planSnapshots` partitions its *desired* list by kind but shares this,
    /// which is safe because ids are UUIDs: an id can only ever belong to one
    /// family, so no two families can read each other's entries.
    private func appliedSnapshotGenerations() -> [String: Int64] {
        var result: [String: Int64] = [:]
        for (ref, generation) in lastApplied where ref.kind.isSnapshotArtifact {
            result[ref.id] = generation
        }
        return result
    }

    /// Project this sync's per-VM metadata onto the store the guest-facing
    /// metadata service reads (STR-52).
    ///
    /// Two rules cover explicit absence and the current desired payload:
    ///
    /// * An entry that wants the VM **absent** withdraws its metadata.
    ///   Having nothing to serve is the safe state for a VM
    ///   leaving this host: the IMDS identifies its caller by source address,
    ///   and an address outlives the VM it was allocated to. This also covers
    ///   the VM that was already gone when the sync arrived, for which the
    ///   planner has no work to do and therefore no teardown to hook — and it
    ///   is why this withdrawal *leads* the VM off the host while the
    ///   tombstoned one trails it. The consequence is deliberate: a VM whose
    ///   delete keeps failing is still running with its metadata already gone,
    ///   which is the safe end of a trade whose other end serves a released
    ///   VM's SSH keys and user data to whoever next holds its address.
    /// * Otherwise the payload is applied as-is. Nil authoritatively withdraws
    ///   metadata for a VM that should remain present.
    ///
    /// Staleness is the store's own guard rather than `lastApplied`, which
    /// tracks convergence and so lags behind: a VM whose create keeps failing
    /// holds `lastApplied` still while generations advance, and every one of
    /// those syncs would look equally current to a guard reading it. A refused
    /// write is logged rather than swallowed — "the metadata the operator
    /// edited never took" is otherwise invisible in a service with no request
    /// log of its own.
    private func recordMetadata(_ desired: [DesiredVMState]) async {
        // Readiness first, and once for the whole sync rather than once per VM
        // (STR-56). A host that legitimately runs no VMs still becomes ready:
        // its listener must be able to answer "I do not serve that address"
        // rather than "I do not know anything yet", and looping over an empty
        // list would never say so.
        await metadataStore.markSyncApplied()
        for entry in desired {
            let outcome: MetadataWriteOutcome
            if entry.wantsAbsent {
                outcome = await metadataStore.withdraw(
                    validatedProtocolUUID(entry.vmID), generation: entry.generation, because: .desiredAbsent)
            } else {
                outcome = await metadataStore.apply(
                    entry.optionalMetadata, generation: entry.generation,
                    for: validatedProtocolUUID(entry.vmID))
            }
            guard case .stale(let recorded) = outcome else { continue }
            logger.debug(
                "Ignoring stale instance metadata; a newer sync is already recorded for this VM",
                metadata: [
                    "strato.vm.id": .string(entry.vmID),
                    "generation": .stringConvertible(entry.generation),
                    "recordedGeneration": .stringConvertible(recorded),
                ])
        }

        // Arbitrate what was restored from disk against this authoritative
        // snapshot (STR-56). A VM deleted while this agent was down appears in
        // no sync at all — not even as `wantsAbsent` — so nothing above would
        // ever reach it, and the restored payload would stay servable for the
        // life of the host. Runs after the loop so this sync's own writes have
        // already cleared their records' provisional mark.
        let retired = await metadataStore.confirmRestored(namedBy: Set(desired.map { validatedProtocolUUID($0.vmID) }))
        guard !retired.isEmpty else { return }
        logger.info(
            "Retired restored instance metadata the control plane no longer knows about",
            metadata: [
                "count": .stringConvertible(retired.count),
                "strato.vm.ids": .array(retired.map { .string($0.uuidString) }),
            ])
    }

    private func appliedGenerations(kind: WorkloadKind) -> [String: Int64] {
        var result: [String: Int64] = [:]
        for (ref, generation) in lastApplied where ref.kind == kind {
            result[ref.id] = generation
        }
        return result
    }

    /// The generation of each failure that observing the workload converged
    /// can clear (STR-487), for the kinds `matching` selects.
    ///
    /// Permanent failures are left out. One says the request cannot succeed on
    /// this agent whatever the host looks like, and a guest that refused its
    /// configuration must not have that verdict lifted by a status probe.
    private func clearableFailures(_ matching: (WorkloadKind) -> Bool) -> [String: Int64] {
        var result: [String: Int64] = [:]
        for (ref, failure) in failures where matching(ref.kind) && failure.classification != .permanent {
            result[ref.id] = failure.generation
        }
        return result
    }

    private func shouldExecute(_ item: ReconcileWorkItem) -> Bool {
        let ref = WorkloadRef(item)
        // Below the accepted generation is stale even when that generation
        // never succeeded: the planner only knows `lastApplied`, and an older
        // input admitted here could undo a partial apply and clear its
        // failure (STR-376). Tombstones are exempt; see `accepted`.
        if !item.isTombstone, let floor = accepted[ref], item.generation < floor {
            logger.debug(
                "Ignoring desired state older than the accepted generation",
                metadata: [
                    "kind": .string(item.kind.protocolValue),
                    "workloadId": .string(item.id),
                    "generation": .stringConvertible(item.generation),
                    "acceptedGeneration": .stringConvertible(floor),
                ])
            return false
        }
        if let running = inFlight[ref], running >= item.generation {
            // The same (or a newer) generation is already converging; the
            // level-triggered timer will pick up any residual drift afterward.
            return false
        }
        // Tombstoned teardowns bypass both terminal suppression and transient
        // backoff. Their control-plane row is already gone, so retaining the
        // stray until an hourly retry would unnecessarily prolong the leak.
        if var failure = failures[ref], !item.isTombstone,
            failure.generation == item.generation
        {
            let metadata: Logger.Metadata = [
                "kind": .string(item.kind.protocolValue),
                "workloadId": .string(item.id),
                "generation": .stringConvertible(item.generation),
                "lastError": .string(failure.lastError),
            ]
            switch failure.classification {
            case .permanent:
                if !failure.terminalSuppressionReported {
                    failure.terminalSuppressionReported = true
                    failures[ref] = failure
                    retryCapSuppressions += 1
                    logger.warning(
                        "Suppressing convergence retry after a permanent failure",
                        metadata: metadata)
                }
                return false
            case .transient:
                // Backoff spaces out retries. An item with no steps retries
                // nothing: it exists to record that the workload was observed
                // converged, which is what clears this failure (STR-487).
                if !item.steps.isEmpty, let retryNotBefore = failure.retryNotBefore, now() < retryNotBefore {
                    var backoffMetadata = metadata
                    backoffMetadata["retryNotBefore"] = .stringConvertible(retryNotBefore)
                    logger.debug(
                        "Skipping convergence retry during transient backoff",
                        metadata: backoffMetadata)
                    return false
                }
            case .blocked, .waitingOnDependency:
                break
            }
        }
        return true
    }

    /// Adopt an orphan and return the steps that remain after adoption, which
    /// depend on the orphan's actual state — unknowable before the runtime
    /// session is reconnected.
    private func adoptAndReplan(_ item: ReconcileWorkItem) async throws -> [ReconcileStep] {
        switch item.target {
        case .vm(let desired):
            let observed = try await actuator.adoptVM(item)
            return Self.statusSteps(desired: desired.desiredStatus, observed: observed)
                + (desired.desiredStatus == .running && desired.hasGuestConfig && !desired.guestConfig.isEmpty
                    ? [.convergeGuestConfig] : [])
        case .sandbox(let desired):
            let observed = try await actuator.adoptSandbox(item)
            return Self.sandboxStatusSteps(desired: desired.desiredStatus, observed: observed)
        case .volume, .snapshot:
            // Volumes and snapshot artifacts are files: there is no runtime
            // session to lose, so the planner never marks one orphaned and
            // never emits `.adopt`.
            return []
        case .tombstone:
            // The planner never emits `.adopt` for a tombstone (its single
            // step is `.delete`).
            return []
        }
    }

    /// Runs one pass over `item`, measures it (STR-462) and traces it (STR-463).
    private func execute(_ item: ReconcileWorkItem, trace: ServiceContext, queued: Duration) async {
        let started = ContinuousClock.now
        let outcome = await withSpan(
            "reconcile \(item.kind.protocolValue)", context: trace, ofKind: .consumer
        ) { span in
            span.attributes["strato.workload.kind"] = item.kind.protocolValue
            span.attributes["strato.workload.id"] = item.id
            span.attributes["strato.workload.generation"] = item.generation
            span.attributes["strato.reconcile.queued_seconds"] = queued / .seconds(1)
            let outcome = await converge(item)
            span.attributes["strato.outcome"] = outcome.rawValue
            if outcome.isFailure { span.setStatus(.init(code: .error)) }
            return outcome
        }
        AgentTelemetry.recordReconcile(kind: item.kind, outcome: outcome, elapsed: .now - started)
        publishItemCounts()
    }

    private func publishItemCounts() {
        var counts: [AgentTelemetry.ReconcileItemState: [WorkloadKind: Int]] = [:]
        for ref in inFlight.keys {
            let state: AgentTelemetry.ReconcileItemState = currentPhase[ref] == Self.queuedPhase ? .queued : .running
            counts[state, default: [:]][ref.kind, default: 0] += 1
        }
        for ref in waiting { counts[.waiting, default: [:]][ref.kind, default: 0] += 1 }
        for ref in failures.keys { counts[.failing, default: [:]][ref.kind, default: 0] += 1 }
        AgentTelemetry.recordReconcileItems(counts)
    }

    private func converge(_ item: ReconcileWorkItem) async -> AgentTelemetry.ReconcileOutcome {
        let ref = WorkloadRef(item)
        waiting.remove(ref)
        let epochAtStart = dependencyEpoch
        /// Whether this pass brought the workload under management, which is
        /// what most waits are for. It counts even when a later step stops it.
        var becamePresent = false
        await actuator.retireGuestConfigObservation(item)
        await actuator.resourceEnforcementWillConverge(item)
        var executingStep: ReconcileStep?
        let outcome: AgentTelemetry.ReconcileOutcome
        // The durable edge record as this item starts (STR-366). Read here, on
        // the workload's lane, rather than at plan time: an earlier item on the
        // same lane may have performed and checkpointed an edge since this one
        // was planned, and performing it again is exactly the replay the record
        // exists to prevent. Nil for an item that records no edges (adoption,
        // delete, bytes) and for a workload with no record, which plans none.
        var edgeRecord: AppliedEdgeNonces? =
            item.appliedEdges == nil ? nil : await actuator.observedEdgeNonces()[item.id]
        do {
            var steps = item.steps
            var index = 0
            while index < steps.count {
                let step = steps[index]
                executingStep = step
                let phase = phaseDescription(step, kind: item.kind)
                currentPhase[ref] = phase
                if index == 0 { publishItemCounts() }
                let edgeAdvance: AppliedEdgeNonces? =
                    if let final = item.appliedEdges, let current = edgeRecord {
                        Self.edgeRecord(after: step, from: current, toward: final)
                    } else {
                        nil
                    }
                let performsEdge = step == .reboot || step == .restore
                if edgeAdvance == nil, performsEdge, edgeRecord != nil {
                    // Already answered since planning: skip the side effect,
                    // keep converging the rest of the item.
                    logger.info(
                        "Skipping an edge this host has already applied",
                        metadata: [
                            "kind": .string(item.kind.protocolValue),
                            "workloadId": .string(item.id),
                            "generation": .stringConvertible(item.generation),
                            "step": .string(phase),
                        ])
                    index += 1
                    continue
                }
                if let edgeAdvance {
                    // Write-ahead (STR-366): once a reboot or restore starts, a
                    // crash can no longer tell whether it happened. The intent
                    // is what a restart reads in that window, and it reads it
                    // as performed: an edge runs at most once. Without a
                    // durable intent the edge does not run at all. A `.boot`
                    // that supersedes a reboot needs no intent — replaying it
                    // is a status step, not an edge — only the checkpoint.
                    if performsEdge {
                        guard await actuator.recordEdgeIntent(item, edgeAdvance) else {
                            throw EdgeIntentNotDurable(step: phase)
                        }
                    }
                    do {
                        try await watched(phase, step, item) {
                            try await self.actuator.perform(step, item: item)
                        }
                    } catch {
                        // Not performed, as far as this process knows, so the
                        // next sync must plan it again: withdraw the intent.
                        if performsEdge, let current = edgeRecord {
                            await actuator.recordAppliedEdges(item, current)
                        }
                        throw error
                    }
                    // Acknowledge the edge now, not when the whole item
                    // succeeds: a later step failing (guest configuration,
                    // say) must not leave a completed reboot or restore
                    // looking unperformed to the next generation.
                    await actuator.recordAppliedEdges(item, edgeAdvance)
                    edgeRecord = edgeAdvance
                } else if step == .adopt {
                    steps =
                        Array(steps[...index])
                        + (try await watched(phase, step, item) {
                            try await self.adoptAndReplan(item)
                        })
                } else {
                    // The durable verdict travels with desired state, including the first sync
                    // after restart. Adoption and host repair may run, but guest work cannot replay.
                    if step == .convergeGuestConfig,
                        item.desired?.guestConfigFailedGeneration == item.generation
                    {
                        throw GuestConfigurationFailure.failed(reason: GuestConfigurationFailure.safeReason(nil))
                    }
                    try await watched(phase, step, item) {
                        try await self.actuator.perform(step, item: item)
                    }
                }
                if step == .create || step == .adopt { becamePresent = true }
                index += 1
            }
            // A VM that just left this host takes its metadata with it
            // (STR-52). The `.absent` entries already withdrew theirs at sync
            // time; what this reaches is the tombstoned teardown, which has no
            // desired entry to carry a withdrawal. Doing it here rather than
            // when the tombstone is planned is what keeps a teardown the
            // blast-radius guard refused from silently blinding a VM this agent
            // deliberately kept running.
            //
            // Reading `.delete` as "the VM is gone" rests on it never sharing
            // an item with the steps that would put it back: every planner site
            // emits `[.delete]` alone, because there is no recreate flow. A
            // future one — say a resize that cannot happen in place planning
            // `delete` then `create` — must withdraw from the delete's own
            // completion instead, or it would blind a VM that is still here,
            // and the withdrawal's seal would hold until the generation moves.
            if item.kind == .vm, item.steps.contains(.delete), let vmId = UUID(uuidString: item.id) {
                await metadataStore.withdraw(vmId, generation: item.generation, because: .tornDown)
            }
            lastApplied[ref] = item.generation
            failures.removeValue(forKey: ref)
            // Every edge this entry asked for has now been applied — performed
            // if it was planned as a step, superseded if it was not. Performed
            // edges were already checkpointed as their steps completed; what
            // this adds is supersession, which is recorded only once the whole
            // item succeeded, so a failed reboot retries on the next sync
            // instead of being silently swallowed.
            // A queued shutdown can have deferred a restore that the previous
            // item on this lane has since completed.
            if let edges = item.appliedEdges {
                await actuator.recordAppliedEdges(item, edges.merging(edgeRecord))
            }
            await actuator.resourceEnforcementDidConverge(item)
            logger.info(
                "Workload converged to desired state",
                metadata: [
                    "kind": .string(item.kind.protocolValue),
                    "workloadId": .string(item.id),
                    "generation": .stringConvertible(item.generation),
                ])
            outcome = .ok
        } catch is ConvergenceInterrupted {
            // The agent is stopping, which says nothing about the workload
            // (STR-488). No failure is recorded and no report is sent: a
            // verdict here would outlive the process on the control plane, and
            // for guest configuration it would be final. The next start plans
            // the item again from what it observes.
            logger.info(
                "Workload convergence interrupted by agent shutdown; no outcome recorded",
                metadata: [
                    "kind": .string(item.kind.protocolValue),
                    "workloadId": .string(item.id),
                    "generation": .stringConvertible(item.generation),
                ])
            if inFlight[ref] == item.generation {
                inFlight.removeValue(forKey: ref)
                currentPhase.removeValue(forKey: ref)
            }
            return .interrupted
        } catch {
            let (classification, guestFailed) = Self.classify(error, at: executingStep)

            // Waiting on another component (e.g. the site network controller
            // hasn't realized this workload's switch in the shared NB yet) is
            // not a failure: recording it would report `lastError` and fail
            // the pending operation on the control plane before the dependency
            // has a chance to land. Record no failure and burn no attempts: the
            // item is planned again as soon as other work here changes something
            // it could be waiting for, and on every sync for a dependency only
            // another host can satisfy. The operation's completion budget
            // backstops one that never arrives.
            if classification == .waitingOnDependency {
                logger.info(
                    "Workload convergence waiting on a dependency; will retry when it may have landed",
                    metadata: [
                        "kind": .string(item.kind.protocolValue),
                        "workloadId": .string(item.id),
                        "generation": .stringConvertible(item.generation),
                        "waitingOn": .string(error.localizedDescription),
                    ])
                if inFlight[ref] == item.generation {
                    inFlight.removeValue(forKey: ref)
                    currentPhase.removeValue(forKey: ref)
                }
                if !item.isTombstone { waiting.insert(ref) }
                if becamePresent {
                    await dependencyMayHaveLanded()
                } else if dependencyEpoch != epochAtStart {
                    await retryWaitingWork()
                }
                await actuator.convergenceDidChange()
                return .waiting
            }

            var failure =
                failures[ref]
                ?? ConvergenceFailure(
                    generation: item.generation,
                    attempts: 0,
                    lastError: "",
                    classification: classification,
                    retryNotBefore: nil)
            if failure.generation != item.generation {
                failure = ConvergenceFailure(
                    generation: item.generation,
                    attempts: 0,
                    lastError: "",
                    classification: classification,
                    retryNotBefore: nil)
            }
            // A blocked failure burns no attempt (STR-199). It is recorded like
            // any other — the reason names a remedy, and an operator who never
            // sees it cannot apply one — but the precondition it names clears
            // without anyone minting a new generation, so the cap must not be
            // what decides whether the remedy works. Consuming the budget here
            // is exactly how a grow refused against a running guest stayed
            // refused after the guest was stopped.
            if classification != .blocked {
                failure.attempts += 1
            }
            failure.classification = classification
            failure.guestConfigFailed = guestFailed
            failure.terminalSuppressionReported = false
            if classification == .transient {
                failure.retryNotBefore = now().addingTimeInterval(
                    Self.transientRetryDelay(afterAttempt: failure.attempts))
            } else {
                failure.retryNotBefore = nil
            }
            let reason = guestFailed ? GuestConfigurationFailure.safeReason(nil) : error.localizedDescription
            // A blocked item is re-driven on every sync for as long as the
            // block holds, so an error line per sync would bury the failures
            // that are actually new. It logs on the transition and then every
            // `blockedRelogInterval` repeats after that — often enough that an
            // operator who starts tailing mid-block still sees it at error
            // level, rarely enough to stay readable. Everything else logs each
            // attempt. Transient failures are rate-limited by backoff rather
            // than terminated after a fixed budget.
            let repeating = classification == .blocked && failure.lastError == reason
            failure.blockedRepeats = repeating ? failure.blockedRepeats + 1 : 0
            failure.lastError = reason
            failures[ref] = failure
            var metadata: Logger.Metadata = [
                "kind": .string(item.kind.protocolValue),
                "workloadId": .string(item.id),
                "generation": .stringConvertible(item.generation),
                "attempt": .stringConvertible(failure.attempts),
                "error": .string(reason),
            ]
            if classification == .blocked {
                // `attempt` reads 0 for these by design; this is the field that
                // says how long the block has held.
                metadata["blockedRepeats"] = .stringConvertible(failure.blockedRepeats)
            }
            let message = Self.failureLogMessage(classification)
            if repeating, failure.blockedRepeats % Self.blockedRelogInterval != 0 {
                logger.debug(message, metadata: metadata)
            } else {
                logger.error(message, metadata: metadata)
            }
            outcome = AgentTelemetry.ReconcileOutcome(classification)
        }
        // Only clear the marker this item owns: a newer-generation item may
        // already be queued behind this one (shouldExecute admits it and
        // apply() re-keyed the entry), and clearing unconditionally would both
        // re-admit duplicate work for that generation and hide a mid-create
        // workload from the observed-state report's in-flight section.
        if inFlight[ref] == item.generation {
            inFlight.removeValue(forKey: ref)
            currentPhase.removeValue(forKey: ref)
        }
        await dependencyMayHaveLanded()
        await actuator.convergenceDidChange()
        return outcome
    }

    /// What `error` means for the item that hit it at `step`. A guest that
    /// refused its configuration is final, whatever the error calls itself:
    /// retrying would replay work inside the guest.
    private static func classify(
        _ error: any Error, at step: ReconcileStep?
    ) -> (classification: FailureClassification, guestFailed: Bool) {
        let category = (error as? ClassifiableError)?.failureClassification ?? .transient
        let guestFailed =
            step == .convergeGuestConfig && category != .waitingOnDependency && category != .blocked
        return (guestFailed ? .permanent : category, guestFailed)
    }

    /// The phase of an item that is on its lane but has not started.
    private static let queuedPhase = "queued"

    /// How many repeats of an unchanged `blocked` reason pass between error
    /// lines. Roughly a quarter-hour at the full-refetch floor, sooner when
    /// desired state changes — the point is that a stuck volume keeps saying so
    /// rather than falling silent after its first refusal.
    static let blockedRelogInterval = 20

    /// What a failed convergence says in the log, by classification.
    private static func failureLogMessage(_ classification: FailureClassification) -> Logger.Message {
        switch classification {
        case .permanent:
            return "Workload convergence failed permanently; request cannot succeed on this agent"
        case .blocked:
            return "Workload convergence is blocked; retrying every sync until the block clears"
        case .transient, .waitingOnDependency:
            return "Workload convergence failed"
        }
    }

    /// How long a single step may run before the agent starts saying so, and
    /// how often it repeats afterwards. Set above the longest legitimate stage
    /// (a multi-GB image materialization) so a healthy slow create stays quiet.
    private static let watchdogIntervalSeconds = 300

    /// Run one convergence step with a watchdog that logs while it is still
    /// running.
    ///
    /// This does not cancel anything — a step that ignores cancellation would
    /// not stop anyway. It exists so a step that never returns is *visible*.
    /// In issue #516 a step hung indefinitely and the agent went silent: no
    /// timeout, no error, no log line, and the only evidence was the absence of
    /// later messages. A periodic "still running" line makes that self-evident
    /// in the log instead of requiring a thread dump to infer.
    private func watched<T: Sendable>(
        _ phase: String,
        _ step: ReconcileStep,
        _ item: ReconcileWorkItem,
        _ operation: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        let logger = self.logger
        let interval = Self.watchdogIntervalSeconds
        // Detached on purpose: a `Task {}` here would inherit this actor's
        // executor, so it could not report a step that wedges the actor —
        // precisely the case it exists for.
        let watchdog = Task.detached {
            var elapsed = 0
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(interval))
                if Task.isCancelled { return }
                elapsed += interval
                logger.warning(
                    "Reconcile step still running",
                    metadata: [
                        "kind": .string(item.kind.protocolValue),
                        "workloadId": .string(item.id),
                        "generation": .stringConvertible(item.generation),
                        "phase": .string(phase),
                        "elapsedSeconds": .stringConvertible(elapsed),
                    ])
            }
        }
        defer { watchdog.cancel() }
        let started = ContinuousClock.now
        do {
            let value = try await withSpan("\(item.kind.protocolValue) \(step.metricLabel)") { _ in
                try await operation()
            }
            AgentTelemetry.recordReconcileStep(
                kind: item.kind, step: step, outcome: .ok, elapsed: .now - started)
            return value
        } catch {
            AgentTelemetry.recordReconcileStep(
                kind: item.kind, step: step,
                outcome: error is ConvergenceInterrupted
                    ? .interrupted : .init(Self.classify(error, at: step).classification),
                elapsed: .now - started)
            throw error
        }
    }

    private func phaseDescription(_ step: ReconcileStep, kind: WorkloadKind) -> String {
        switch step {
        // A snapshot's `.create` is a capture, and the phase string is what an
        // operator reads while it runs — "creating" would describe the wrong
        // thing entirely for a step that pauses a live guest.
        case .create: return kind.isSnapshotArtifact ? "capturing" : "creating"
        case .adopt: return "re-adopting"
        case .boot: return "booting"
        case .pause: return "pausing"
        case .resume: return "resuming"
        case .resize: return "resizing"
        case .reconfigureNetworks: return "reconfiguring network interfaces"
        case .convergeGuestConfig: return "converging guest configuration"
        case .shutdown: return "shutting down"
        case .delete: return "deleting"
        case .attach: return "attaching"
        case .detach: return "detaching"
        case .throttle: return "applying I/O limits"
        case .export: return "exporting"
        case .reboot: return "restarting"
        case .restore: return "restoring"
        }
    }

}
