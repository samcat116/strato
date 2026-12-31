import Testing
import StratoAgentTestSupport
import Foundation
import Synchronization
@testable import StratoAgentCore
import StratoShared
import Logging

@Suite("Reconciliation Tests")
struct ReconciliationTests {

    // MARK: - Fixtures

    @Test("Applied interface IDs are authoritative only after complete legacy hydration")
    func appliedNetworkInterfaceInventory() {
        let first = UUID()
        let second = UUID()
        #expect(AppliedNetworkInterfaceInventory.ids(in: []) == [])
        #expect(
            AppliedNetworkInterfaceInventory.ids(in: [
                NetworkSpec(interfaceId: first, network: "a", networkId: UUID()),
                NetworkSpec(interfaceId: second, network: "b", networkId: UUID()),
            ]) == [first, second])
        #expect(
            AppliedNetworkInterfaceInventory.ids(in: [
                NetworkSpec(interfaceId: first, network: "a", networkId: UUID()),
                NetworkSpec(
                    network: "legacy", networkId: UUID(),
                    macAddress: "52:54:00:00:00:01"),
            ]) == nil)
    }

    @Test("Stable NIC matching preserves later slots when the middle NIC is removed")
    func stableNetworkInterfaceDiff() {
        let first = UUID()
        let middle = UUID()
        let last = UUID()
        let current = [
            NetworkSpec(
                interfaceId: first, deviceName: "net0", orderIndex: 0,
                network: "a", networkId: UUID(), macAddress: "52:54:00:00:00:01"),
            NetworkSpec(
                interfaceId: middle, deviceName: "net1", orderIndex: 1,
                network: "b", networkId: UUID(), macAddress: "52:54:00:00:00:02"),
            NetworkSpec(
                interfaceId: last, deviceName: "net2", orderIndex: 2,
                network: "c", networkId: UUID(), macAddress: "52:54:00:00:00:03"),
        ]

        let diff = VMNetworkInterfaceDiff.between(
            current: current, desired: [current[0], current[2]])
        #expect(diff.added.isEmpty)
        #expect(diff.removed == [1])
    }

    @Test("Legacy NICs hydrate by MAC without device changes")
    func legacyNetworkInterfaceDiff() {
        let legacy = [
            NetworkSpec(
                network: "a", networkId: UUID(), macAddress: "52:54:00:00:00:01"),
            NetworkSpec(
                network: "b", networkId: UUID(), macAddress: "52:54:00:00:00:02"),
        ]
        let desired = legacy.enumerated().map { index, network in
            var updated = network
            updated.interfaceID = UUID().uuidString
            updated.deviceName = "net\(index)"
            updated.orderIndex = Int64(index)
            updated.macAddress = network.macAddress.uppercased()
            return updated
        }

        #expect(VMNetworkInterfaceDiff.between(current: legacy, desired: desired).added.isEmpty)
        #expect(VMNetworkInterfaceDiff.between(current: legacy, desired: desired).removed.isEmpty)
    }

    private final class TestClock: Sendable {
        private let instant = Mutex(Date(timeIntervalSince1970: 1_000))

        func now() -> Date {
            instant.withLock { $0 }
        }

        func advance(by interval: TimeInterval) {
            instant.withLock { $0 = $0.addingTimeInterval(interval) }
        }
    }

    private static func spec(cpus: Int = 1) -> VMSpec {
        VMSpec(cpus: cpus, memoryBytes: 1 << 30, boot: .disk(firmware: nil))
    }

    private static func metadata(_ vmId: UUID, enabled: Bool = true) -> InstanceMetadata {
        InstanceMetadata(
            instanceId: vmId, projectId: UUID(), serviceEnabled: enabled)
    }

    private static func desired(
        _ vmId: UUID,
        status: DesiredVMStatus,
        generation: Int64 = 1
    ) -> DesiredVMState {
        DesiredVMState(
            vmId: vmId,
            hypervisorType: .qemu,
            spec: spec(),
            desiredStatus: status,
            generation: generation
        )
    }

    /// A desired entry whose spec asks for a specific size (issue #568).
    private static func desiredSized(
        _ vmId: UUID,
        status: DesiredVMStatus = .running,
        generation: Int64 = 1,
        cpus: Int,
        memoryBytes: Int64 = 1 << 30,
        balloonTargetBytes: Int64? = nil
    ) -> DesiredVMState {
        DesiredVMState(
            vmId: vmId,
            hypervisorType: .qemu,
            spec: VMSpec(
                cpus: cpus, maxCpus: 8, memoryBytes: memoryBytes, maxMemoryBytes: 8 << 30,
                balloonTargetBytes: balloonTargetBytes,
                boot: .disk(firmware: nil)),
            desiredStatus: status,
            generation: generation
        )
    }

    private static func sync(
        _ vms: [DesiredVMState],
        tombstones: [DesiredWorkloadTombstone] = []
    ) -> DesiredStateMessage {
        DesiredStateMessage(vms: vms, tombstones: tombstones)
    }

    /// Actuator double that records steps and simulates the hypervisor by
    /// updating its own presence map on each action.
    private actor MockActuator: ReconcileActuator {
        var presence: [String: VMPresence]
        /// False models an agent whose durable manifest could not be read, so
        /// `presence` is empty because the host's contents are unknown
        /// (STR-138).
        var presenceComplete = true
        /// What each managed VM is running with, diffed against the desired
        /// spec to plan resizes (issue #568).
        var sizing: [String: VMSizing] = [:]
        private(set) var performed: [(step: ReconcileStep, vmId: String)] = []
        private(set) var retiredGuestObservations: [Int64] = []
        func retireGuestConfigObservation(_ item: ReconcileWorkItem) {
            if item.kind == .vm, item.desired.flatMap({ $0.hasGuestConfig ? $0.guestConfig : nil })?.isEmpty != false {
                retiredGuestObservations.append(item.generation)
            }
        }
        private(set) var reportCount = 0
        private(set) var enforcementStarted: [Int64] = []
        private(set) var enforcementSucceeded: [Int64] = []
        func resourceEnforcementWillConverge(_ item: ReconcileWorkItem) { enforcementStarted.append(item.generation) }
        func resourceEnforcementDidConverge(_ item: ReconcileWorkItem) { enforcementSucceeded.append(item.generation) }
        /// Status an adopted orphan turns out to have.
        var adoptedStatus: VMStatus = .running
        /// The durable applied-nonce record this host keeps (STR-151). A
        /// workload missing from the map has *no record*, which is what makes
        /// its edges adopted rather than replayed.
        var edgeNonces: [String: AppliedEdgeNonces] = [:]
        /// Every `recordAppliedEdges` write, in order, so a test can tell "the
        /// nonce was consumed without acting" from "nothing happened".
        private(set) var recordedEdges: [(id: String, nonces: AppliedEdgeNonces)] = []
        /// When set, every action throws this error.
        var failWith: (any Error)?
        /// When set, only this step throws `failWith`, so an item can apply
        /// its earlier steps and then fail part-way (STR-376).
        var failOnStep: ReconcileStep?
        var beforeGuestConvergence: (@Sendable () async -> Void)?
        func setGuestConvergenceGate(_ gate: @escaping @Sendable () async -> Void) { beforeGuestConvergence = gate }

        init(presence: [String: VMPresence] = [:]) {
            self.presence = presence
        }

        func setFailure(_ error: (any Error)?, onStep step: ReconcileStep? = nil) {
            failWith = error
            failOnStep = step
        }

        func setAdoptedStatus(_ status: VMStatus) {
            adoptedStatus = status
        }

        func observedEdgeNonces() -> [String: AppliedEdgeNonces] {
            edgeNonces
        }

        func recordAppliedEdges(_ item: ReconcileWorkItem, _ applied: AppliedEdgeNonces) {
            edgeNonces[item.id] = applied
            recordedEdges.append((item.id, applied))
        }

        func presenceIsComplete() -> Bool {
            presenceComplete
        }

        func setPresenceComplete(_ complete: Bool) {
            presenceComplete = complete
        }

        func observedPresence() -> [String: VMPresence] {
            presence
        }

        func observedSizing() -> [String: VMSizing] {
            sizing
        }

        func observedNetworkSpecs() -> [String: [NetworkSpec]] { [:] }
        func observedSandboxPresence() -> [String: SandboxPresence] { [:] }
        func observedVolumePresence() -> [String: VolumePresence]? { [:] }
        func observedSnapshotPresence() -> [String: SnapshotPresence]? { [:] }

        func setSizing(_ sizing: [String: VMSizing]) {
            self.sizing = sizing
        }

        func setPresence(_ id: String, _ value: VMPresence) {
            presence[id] = value
        }

        func adoptVM(_ item: ReconcileWorkItem) throws -> VMStatus {
            if let failWith, failOnStep == nil || failOnStep == .adopt { throw failWith }
            performed.append((.adopt, item.id))
            presence[item.id] = .managed(adoptedStatus)
            return adoptedStatus
        }

        func adoptSandbox(_ item: ReconcileWorkItem) throws -> SandboxStatus {
            throw UnsupportedTestActuation.sandbox
        }

        func perform(_ step: ReconcileStep, item: ReconcileWorkItem) async throws {
            if step == .convergeGuestConfig { await beforeGuestConvergence?() }
            if let failWith, failOnStep == nil || failOnStep == step { throw failWith }
            performed.append((step, item.id))
            switch step {
            case .create: presence[item.id] = .managed(.created)
            case .boot, .resume: presence[item.id] = .managed(.running)
            case .pause: presence[item.id] = .managed(.paused)
            case .shutdown: presence[item.id] = .managed(.shutdown)
            case .delete: presence.removeValue(forKey: item.id)
            case .resize:
                if let desired = item.desired {
                    sizing[item.id] = VMSizing(cpus: Int(desired.spec.cpus), memoryBytes: desired.spec.memoryBytes)
                }
            case .reboot: presence[item.id] = .managed(.running)
            case .restore: presence[item.id] = .managed(.running)
            case .adopt, .export, .reconfigureNetworks, .convergeGuestConfig: break
            case .attach, .detach, .throttle: break  // volume-only steps; never planned for a VM
            }
        }

        func convergenceDidChange() {
            reportCount += 1
        }

        /// Wait until `reportCount` reaches `count` (one report per finished
        /// work item), or time out.
        func waitForReports(_ count: Int, timeoutMillis: Int = 60_000) async -> Int {
            var waited = 0
            while reportCount < count && waited < timeoutMillis {
                try? await Task.sleep(nanoseconds: 5_000_000)
                waited += 5
            }
            return reportCount
        }
    }

    private func makeReconciler(
        _ actuator: MockActuator,
        now: @escaping @Sendable () -> Date = Date.init
    ) -> Reconciler {
        Reconciler(
            actuator: actuator, queue: SerialTaskQueue(), logger: Logger(label: "test"),
            metadataStore: MetadataStore(), now: now)
    }

    @Test("Guest observation retirement covers no-step withdrawal and runtime work but ignores stale intent")
    func guestObservationRetirementFollowsGenerationGuard() async {
        let id = UUID()
        let actuator = MockActuator(presence: [id.uuidString: .managed(.running)])
        let reconciler = makeReconciler(actuator)
        func intent(_ generation: Int64, _ status: DesiredVMStatus, config: GuestConfig? = nil) -> DesiredStateMessage {
            Self.sync([
                DesiredVMState(
                    vmId: id, hypervisorType: .qemu, spec: Self.spec(), desiredStatus: status,
                    generation: generation, guestConfig: config)
            ])
        }
        await reconciler.apply(intent(7, .running, config: GuestConfig.empty))
        #expect(await reconciler.observedGeneration(for: id.uuidString) == 7)
        #expect(await actuator.performed.isEmpty)
        #expect(await actuator.retiredGuestObservations == [7])
        await reconciler.apply(intent(6, .running))
        #expect(await actuator.retiredGuestObservations == [7])
        await reconciler.apply(intent(8, .shutdown))
        _ = await actuator.waitForReports(2)
        #expect(await reconciler.observedGeneration(for: id.uuidString) == 8)
        #expect(await actuator.retiredGuestObservations == [7, 8])
        #expect(await actuator.performed.last?.step == .shutdown)
    }

    @Test("A newer no-step withdrawal waits for in-flight guest realization before retiring its facts")
    func guestWithdrawalWaitsForPreviousPass() async {
        let id = UUID()
        let actuator = MockActuator(presence: [id.uuidString: .managed(.running)])
        let started = AsyncStream<Void>.makeStream()
        let release = AsyncStream<Void>.makeStream()
        await actuator.setGuestConvergenceGate {
            started.continuation.yield(())
            started.continuation.finish()
            for await _ in release.stream { break }
        }
        let reconciler = makeReconciler(actuator)
        await reconciler.apply(
            Self.sync([
                DesiredVMState(
                    vmId: id, hypervisorType: .qemu, spec: Self.spec(), desiredStatus: .running,
                    generation: 7, guestConfig: GuestConfig(packages: [GuestPackage(name: "curl", state: .present)]))
            ]))
        for await _ in started.stream { break }
        await reconciler.apply(
            Self.sync([
                DesiredVMState(
                    vmId: id, hypervisorType: .qemu, spec: Self.spec(), desiredStatus: .running, generation: 8)
            ]))
        #expect(await actuator.retiredGuestObservations.isEmpty)
        #expect(await reconciler.observedGeneration(for: id.uuidString) == 0)
        release.continuation.yield(())
        release.continuation.finish()
        _ = await actuator.waitForReports(2)
        #expect(await actuator.retiredGuestObservations == [8])
        #expect(await reconciler.observedGeneration(for: id.uuidString) == 8)
    }

    @Test("Guest convergence gates the VM generation and permanent failure needs a new generation")
    func guestFailureGatesGeneration() async {
        let id = UUID()
        let actuator = MockActuator(presence: [id.uuidString: .managed(.running)])
        await actuator.setFailure(GuestConfigurationFailure.failed(reason: "package budget exhausted"))
        let reconciler = makeReconciler(actuator)
        func intent(_ generation: Int64) -> DesiredStateMessage {
            Self.sync([
                DesiredVMState(
                    vmId: id, hypervisorType: .qemu, spec: Self.spec(), desiredStatus: .running,
                    generation: generation,
                    guestConfig: GuestConfig(packages: [GuestPackage(name: "curl", state: .present)]))
            ])
        }
        await reconciler.apply(intent(7))
        _ = await actuator.waitForReports(1)
        #expect(await reconciler.observedGeneration(for: id.uuidString) == 0)
        #expect(await reconciler.lastError(for: id.uuidString) == GuestConfigurationFailure.safeReason(nil))
        #expect(await reconciler.facts(for: id.uuidString).guestConfigFailedGeneration == 7)
        #expect(await reconciler.failureClassification(for: id.uuidString) == .permanent)
        let attempts = await actuator.performed.count
        await actuator.setFailure(nil)
        await reconciler.apply(intent(7))
        #expect(await actuator.performed.count == attempts)
        await reconciler.apply(intent(8))
        _ = await actuator.waitForReports(2)
        #expect(await reconciler.observedGeneration(for: id.uuidString) == 8)
        #expect(await reconciler.lastError(for: id.uuidString) == nil)
        #expect(await actuator.performed.last?.step == .convergeGuestConfig)
    }

    @Test("Guest convergence follows adoption before the VM generation is acknowledged")
    func guestConvergenceFollowsAdoption() async {
        let id = UUID()
        let actuator = MockActuator(presence: [id.uuidString: .orphaned])
        let reconciler = makeReconciler(actuator)
        await reconciler.apply(
            Self.sync([
                DesiredVMState(
                    vmId: id, hypervisorType: .qemu, spec: Self.spec(), desiredStatus: .running,
                    generation: 7, guestConfig: GuestConfig(packages: [GuestPackage(name: "curl", state: .present)]))
            ]))
        _ = await actuator.waitForReports(1)
        #expect(await actuator.performed.last?.step == .convergeGuestConfig)
        #expect(await reconciler.observedGeneration(for: id.uuidString) == 7)
    }

    @Test("A fresh reconciler adopts the VM but cannot replay a terminal guest-channel failure")
    func terminalGuestFailureSurvivesAgentRestart() async {
        let id = UUID()
        let config = GuestConfig(packages: [.init(name: "curl", state: .present)])
        func intent(_ generation: Int64, failed: Int64? = nil) -> DesiredStateMessage {
            Self.sync([
                DesiredVMState(
                    vmId: id, hypervisorType: .qemu, spec: Self.spec(), desiredStatus: .running,
                    generation: generation, guestConfig: config, guestConfigFailedGeneration: failed)
            ])
        }
        let original = MockActuator(presence: [id.uuidString: .managed(.running)])
        await original.setFailure(NSError(domain: "channel closed before read-back", code: 1))
        let first = makeReconciler(original)
        await first.apply(intent(7))
        #expect(await original.waitForReports(1) == 1)
        let failure = await first.facts(for: id.uuidString)
        #expect(failure.guestConfigFailedGeneration == 7)
        #expect(failure.failureClassification == .permanent)
        // A new actor has neither lastApplied nor the process-local failures map.
        // Its first desired sync carries the control plane's persisted verdict.
        let restored = MockActuator(presence: [id.uuidString: .orphaned])
        let restarted = makeReconciler(restored)
        await restarted.apply(intent(7, failed: failure.guestConfigFailedGeneration))
        #expect(await restored.waitForReports(1) == 1)
        #expect(await restored.performed.map(\.step) == [.adopt])
        #expect(await restarted.facts(for: id.uuidString).guestConfigFailedGeneration == 7)
        #expect(await restarted.observedGeneration(for: id.uuidString) == 0)
        await restarted.apply(intent(7, failed: 7))
        #expect(await restored.performed.map(\.step) == [.adopt])
        // A newer explicit retry can realize the same intent.
        await restarted.apply(intent(8, failed: 7))
        #expect(await restored.waitForReports(2) == 2)
        #expect(await restored.performed.map(\.step) == [.adopt, .convergeGuestConfig])
        #expect(await restarted.observedGeneration(for: id.uuidString) == 8)
        #expect(await restarted.facts(for: id.uuidString).guestConfigFailedGeneration == nil)
    }

    @Test("A host failure before guest convergence carries no guest failure attribution")
    func hostFailureDoesNotFailGuestStep() async {
        let id = UUID()
        let actuator = MockActuator(presence: [id.uuidString: .managed(.shutdown)])
        await actuator.setFailure(ConvergenceError.unsupported("boot failed"))
        let reconciler = makeReconciler(actuator)
        await reconciler.apply(
            Self.sync([
                DesiredVMState(
                    vmId: id, hypervisorType: .qemu, spec: Self.spec(), desiredStatus: .running,
                    generation: 7, guestConfig: GuestConfig(packages: [.init(name: "curl", state: .present)]))
            ]))
        #expect(await actuator.waitForReports(1) == 1)
        let facts = await reconciler.facts(for: id.uuidString)
        #expect(facts.guestConfigFailedGeneration == nil)
        #expect(facts.lastError == "boot failed")
        #expect(facts.failedGeneration == 7)
    }

    // MARK: - Pure diff engine

    @Test("enforcement success hooks exclude failed work and include no-step generation advancement")
    func enforcementSuccessProvenance() async {
        let id = UUID()
        let actuator = MockActuator(presence: [id.uuidString: .managed(.running)])
        let reconciler = makeReconciler(actuator)
        await reconciler.apply(Self.sync([Self.desired(id, status: .running, generation: 1)]))
        _ = await actuator.waitForReports(1)
        #expect(await actuator.enforcementStarted == [1])
        #expect(await actuator.enforcementSucceeded == [1])
        await actuator.setFailure(ConvergenceError.blocked("fixture refuses shutdown"))
        await reconciler.apply(Self.sync([Self.desired(id, status: .shutdown, generation: 2)]))
        _ = await actuator.waitForReports(2)
        #expect(await actuator.enforcementStarted == [1, 2])
        #expect(await actuator.enforcementSucceeded == [1])
        #expect(await reconciler.observedGeneration(for: id.uuidString) == 1)
    }

    @Test("Desired-but-absent VM plans create plus boot steps")
    func planCreatesAbsentVM() {
        let vmId = UUID()
        let plan = Reconciler.plan(
            desired: [Self.desired(vmId, status: .running)],
            present: [:],
            lastApplied: [:]
        )
        #expect(plan.items.count == 1)
        #expect(plan.items[0].id == vmId.uuidString)
        #expect(plan.items[0].steps == [.create, .boot])
    }

    @Test("Present-but-unlisted VM is held and reported, never deleted")
    func planHoldsUnlistedVM() {
        // The core of STR-98: a sync that fails to mention a running VM — a
        // restored database, a re-enrolled agent, a scoping bug — is not an
        // instruction to destroy it.
        let vmId = UUID()
        let plan = Reconciler.plan(
            desired: [],
            present: [vmId.uuidString: .managed(.running)],
            lastApplied: [vmId.uuidString: 4]
        )
        #expect(plan.items.isEmpty)
        #expect(plan.unrecognized.count == 1)
        #expect(plan.unrecognized[0].kind == .vm)
        #expect(plan.unrecognized[0].workloadID == vmId.uuidString)
        #expect(plan.unrecognized[0].observedGeneration == 4)
        #expect(plan.unrecognized[0].status == VMStatus.running.protocolValue)
    }

    @Test("An orphaned VM the sync omits is held too, and reports as orphaned")
    func planHoldsUnlistedOrphan() {
        let vmId = UUID()
        let plan = Reconciler.plan(
            desired: [],
            present: [vmId.uuidString: .orphaned],
            lastApplied: [:]
        )
        #expect(plan.items.isEmpty)
        #expect(plan.unrecognized.map(\.status) == ["orphaned"])
        #expect(plan.unrecognized[0].observedGeneration == 0)
    }

    @Test("A tombstone deletes the workload it names, at its own generation")
    func planDeletesTombstonedVM() {
        let vmId = UUID()
        let plan = Reconciler.plan(
            desired: [],
            present: [vmId.uuidString: .managed(.running)],
            lastApplied: [vmId.uuidString: 4],
            tombstones: [DesiredWorkloadTombstone(kind: .vm, workloadId: vmId, generation: 5)]
        )
        #expect(plan.unrecognized.isEmpty)
        #expect(plan.items.count == 1)
        #expect(plan.items[0].id == vmId.uuidString)
        #expect(plan.items[0].steps == [.delete])
        #expect(plan.items[0].generation == 5)
        #expect(plan.items[0].isTombstone)
        #expect(plan.items[0].desired == nil)
    }

    @Test("A tombstone older than what the agent applied is dropped as stale")
    func planRejectsStaleTombstone() {
        // A replayed tombstone must not undo a newer sync that re-adopted the
        // workload — the same staleness rule desired entries live under.
        let vmId = UUID()
        let plan = Reconciler.plan(
            desired: [],
            present: [vmId.uuidString: .managed(.running)],
            lastApplied: [vmId.uuidString: 9],
            tombstones: [DesiredWorkloadTombstone(kind: .vm, workloadId: vmId, generation: 4)]
        )
        #expect(plan.items.isEmpty)
        #expect(plan.unrecognized.isEmpty)  // tombstoned, just not at a generation we accept
    }

    @Test("A tombstone for a workload this host doesn't have plans nothing")
    func planIgnoresTombstoneForAbsentWorkload() {
        let plan = Reconciler.plan(
            desired: [],
            present: [:],
            lastApplied: [:],
            tombstones: [DesiredWorkloadTombstone(kind: .vm, workloadId: UUID(), generation: 1)]
        )
        #expect(plan.items.isEmpty)
        #expect(plan.unrecognized.isEmpty)
    }

    @Test("An explicit absent entry still deletes, exactly as before")
    func planDeletesExplicitlyAbsentVM() {
        let vmId = UUID()
        let plan = Reconciler.plan(
            desired: [Self.desired(vmId, status: .absent, generation: 2)],
            present: [vmId.uuidString: .managed(.running)],
            lastApplied: [:]
        )
        #expect(plan.items.count == 1)
        #expect(plan.items[0].steps == [.delete])
        #expect(plan.items[0].isTombstone == false)
        #expect(plan.unrecognized.isEmpty)
    }

    @Test("Satisfied VM at an already-applied generation plans nothing")
    func planIsIdempotentForConvergedState() {
        let vmId = UUID()
        let plan = Reconciler.plan(
            desired: [Self.desired(vmId, status: .running, generation: 3)],
            present: [vmId.uuidString: .managed(.running)],
            lastApplied: [vmId.uuidString: 3],
            // Already recorded, so this is purely the converged case. Without
            // it the planner emits a work-free item to adopt the edge nonces —
            // covered by `EdgeNonceReconciliationTests`, and beside the point
            // here.
            appliedEdges: [vmId.uuidString: AppliedEdgeNonces()]
        )
        #expect(plan.items.isEmpty)
    }

    @Test("Stale generation is rejected by the generation guard")
    func planRejectsStaleGeneration() {
        let vmId = UUID()
        // The agent already applied generation 5; a replayed generation-2 sync
        // asking for a different state must not roll the VM backward.
        let plan = Reconciler.plan(
            desired: [Self.desired(vmId, status: .shutdown, generation: 2)],
            present: [vmId.uuidString: .managed(.running)],
            lastApplied: [vmId.uuidString: 5]
        )
        #expect(plan.items.isEmpty)
    }

    @Test("Equal generation with drifted state re-plans convergence")
    func planCorrectsDriftAtSameGeneration() {
        let vmId = UUID()
        // Same generation as applied, but the VM regressed out of band
        // (e.g. the guest powered itself off): drift correction must act.
        let plan = Reconciler.plan(
            desired: [Self.desired(vmId, status: .running, generation: 3)],
            present: [vmId.uuidString: .managed(.shutdown)],
            lastApplied: [vmId.uuidString: 3]
        )
        #expect(plan.items.count == 1)
        #expect(plan.items[0].steps == [.boot])
    }

    @Test("Orphan matching a desired VM plans re-adoption")
    func planAdoptsMatchingOrphan() {
        let vmId = UUID()
        let plan = Reconciler.plan(
            desired: [Self.desired(vmId, status: .running)],
            present: [vmId.uuidString: .orphaned],
            lastApplied: [:]
        )
        #expect(plan.items.count == 1)
        #expect(plan.items[0].steps == [.adopt])
    }

    @Test("Absent VM desired absent yields an empty-step generation record")
    func planRecordsAlreadyAbsentDeletion() {
        let vmId = UUID()
        let plan = Reconciler.plan(
            desired: [Self.desired(vmId, status: .absent, generation: 4)],
            present: [:],
            lastApplied: [:]
        )
        #expect(plan.items.count == 1)
        #expect(plan.items[0].steps.isEmpty)
        #expect(plan.items[0].generation == 4)
    }

    @Test("Status mismatch maps to the right convergence steps")
    func statusStepMappings() {
        #expect(Reconciler.statusSteps(desired: .running, observed: .paused) == [.resume])
        #expect(Reconciler.statusSteps(desired: .running, observed: .shutdown) == [.boot])
        #expect(Reconciler.statusSteps(desired: .running, observed: .created) == [.boot])
        #expect(Reconciler.statusSteps(desired: .running, observed: .running) == [])
        #expect(Reconciler.statusSteps(desired: .paused, observed: .running) == [.pause])
        #expect(Reconciler.statusSteps(desired: .paused, observed: .shutdown) == [.boot, .pause])
        #expect(Reconciler.statusSteps(desired: .shutdown, observed: .running) == [.shutdown])
        #expect(Reconciler.statusSteps(desired: .shutdown, observed: .created) == [])
        #expect(Reconciler.statusSteps(desired: .shutdown, observed: .paused) == [.shutdown])
    }

    @Test("QEMU network changes are ordered around shutdown and boot")
    func networkChangesAreOrderedAroundPowerTransitions() {
        let vmId = UUID()
        let oldNIC = NetworkSpec(
            interfaceId: UUID(), deviceName: "net0", orderIndex: 0,
            network: "management", networkId: UUID(),
            macAddress: "52:54:00:00:00:01")
        let newNIC = NetworkSpec(
            interfaceId: UUID(), deviceName: "net1", orderIndex: 1,
            network: "storage", networkId: UUID(),
            macAddress: "52:54:00:00:00:02")
        func desired(_ status: DesiredVMStatus) -> DesiredVMState {
            DesiredVMState(
                vmId: vmId,
                hypervisorType: .qemu,
                spec: VMSpec(
                    cpus: 1, memoryBytes: 1 << 30, boot: .disk(firmware: nil),
                    networks: [oldNIC, newNIC]),
                desiredStatus: status,
                generation: 2)
        }

        let stopping = Reconciler.plan(
            desired: [desired(.shutdown)],
            present: [vmId.uuidString: .managed(.running)],
            lastApplied: [vmId.uuidString: 1],
            appliedEdges: [vmId.uuidString: AppliedEdgeNonces()],
            presentNetworks: [vmId.uuidString: [oldNIC]])
        #expect(stopping.items.first?.steps == [.shutdown, .reconfigureNetworks])

        let starting = Reconciler.plan(
            desired: [desired(.running)],
            present: [vmId.uuidString: .managed(.shutdown)],
            lastApplied: [vmId.uuidString: 1],
            appliedEdges: [vmId.uuidString: AppliedEdgeNonces()],
            presentNetworks: [vmId.uuidString: [oldNIC]])
        #expect(starting.items.first?.steps == [.reconfigureNetworks, .boot])
    }

    @Test("Firecracker recreates its VMM when the MMDS NIC policy changes")
    func firecrackerMetadataNetworkChangesRecreateVMM() {
        let vmId = UUID()
        let interfaceId = UUID()
        let networkId = UUID()
        let current = NetworkSpec(
            interfaceId: interfaceId, deviceName: "net0", orderIndex: 0,
            network: "management", networkId: networkId,
            macAddress: "52:54:00:00:00:01", metadataEnabled: true)
        let target = NetworkSpec(
            interfaceId: interfaceId, deviceName: "net0", orderIndex: 0,
            network: "management", networkId: networkId,
            macAddress: "52:54:00:00:00:01", metadataEnabled: false)
        let desired = DesiredVMState(
            vmId: vmId,
            hypervisorType: .firecracker,
            spec: VMSpec(
                cpus: 1, memoryBytes: 1 << 30, boot: .disk(firmware: nil),
                networks: [target]),
            desiredStatus: .running,
            generation: 2,
            metadata: Self.metadata(vmId))
        let plan = Reconciler.plan(
            desired: [desired],
            present: [vmId.uuidString: .managed(.running)],
            lastApplied: [vmId.uuidString: 1],
            appliedEdges: [vmId.uuidString: AppliedEdgeNonces()],
            presentNetworks: [vmId.uuidString: [current]])
        #expect(plan.items.count == 1)
        #expect(plan.items.first?.steps == [.reconfigureNetworks, .boot])
    }

    @Test("A stale Firecracker MMDS policy sync is dropped")
    func staleFirecrackerMetadataNetworkChangeIsNotPlanned() {
        let vmId = UUID()
        let interfaceId = UUID()
        let networkId = UUID()
        func network(metadataEnabled: Bool) -> NetworkSpec {
            NetworkSpec(
                interfaceId: interfaceId, deviceName: "net0", orderIndex: 0,
                network: "management", networkId: networkId,
                metadataEnabled: metadataEnabled)
        }
        let desired = DesiredVMState(
            vmId: vmId, hypervisorType: .firecracker,
            spec: VMSpec(
                cpus: 1, memoryBytes: 1 << 30, boot: .disk(firmware: nil),
                networks: [network(metadataEnabled: false)]),
            desiredStatus: .running, generation: 4,
            metadata: Self.metadata(vmId))

        let plan = Reconciler.plan(
            desired: [desired],
            present: [vmId.uuidString: .managed(.running)],
            lastApplied: [vmId.uuidString: 5],
            appliedEdges: [vmId.uuidString: AppliedEdgeNonces()],
            presentNetworks: [vmId.uuidString: [network(metadataEnabled: true)]])

        #expect(plan.items.isEmpty)
    }

    @Test("Firecracker restores paused state after MMDS NIC reconfiguration")
    func firecrackerMetadataNetworkChangeRestoresPausedState() {
        let vmId = UUID()
        let interfaceId = UUID()
        let networkId = UUID()
        func network(metadataEnabled: Bool) -> NetworkSpec {
            NetworkSpec(
                interfaceId: interfaceId, deviceName: "net0", orderIndex: 0,
                network: "management", networkId: networkId,
                metadataEnabled: metadataEnabled)
        }
        let current = network(metadataEnabled: false)
        let target = network(metadataEnabled: true)
        let desired = DesiredVMState(
            vmId: vmId, hypervisorType: .firecracker,
            spec: VMSpec(
                cpus: 1, memoryBytes: 1 << 30, boot: .disk(firmware: nil),
                networks: [target]),
            desiredStatus: .paused, generation: 2,
            metadata: Self.metadata(vmId))

        let plan = Reconciler.plan(
            desired: [desired],
            present: [vmId.uuidString: .managed(.running)],
            lastApplied: [vmId.uuidString: 1],
            appliedEdges: [vmId.uuidString: AppliedEdgeNonces()],
            presentNetworks: [vmId.uuidString: [current]])

        #expect(plan.items.first?.steps == [.reconfigureNetworks, .boot, .pause])
    }

    @Test("Firecracker ignores unsupported post-create NIC edits when MMDS policy is unchanged")
    func firecrackerNonMetadataNetworkChangesAreNotPlanned() {
        let vmId = UUID()
        let current = NetworkSpec(
            network: "old", networkId: UUID(), metadataEnabled: false)
        let desired = DesiredVMState(
            vmId: vmId, hypervisorType: .firecracker,
            spec: VMSpec(
                cpus: 1, memoryBytes: 1 << 30, boot: .disk(firmware: nil),
                networks: [
                    NetworkSpec(
                        network: "new", networkId: UUID(), metadataEnabled: false)
                ]),
            desiredStatus: .running, generation: 2,
            metadata: Self.metadata(vmId))

        let plan = Reconciler.plan(
            desired: [desired],
            present: [vmId.uuidString: .managed(.running)],
            lastApplied: [vmId.uuidString: 1],
            appliedEdges: [vmId.uuidString: AppliedEdgeNonces()],
            presentNetworks: [vmId.uuidString: [current]])

        #expect(plan.items.first?.steps.isEmpty == true)
    }

    @Test("Firecracker recreates its VMM when the VM metadata switch changes")
    func firecrackerVMMetadataSwitchReconfiguresMMDS() {
        let vmId = UUID()
        let network = NetworkSpec(
            interfaceId: UUID(), deviceName: "net0", orderIndex: 0,
            network: "management", networkId: UUID(), metadataEnabled: true)
        func desired(metadataEnabled: Bool) -> DesiredVMState {
            DesiredVMState(
                vmId: vmId, hypervisorType: .firecracker,
                spec: VMSpec(
                    cpus: 1, memoryBytes: 1 << 30, boot: .disk(firmware: nil),
                    networks: [network]),
                desiredStatus: .running, generation: 1,
                metadata: Self.metadata(vmId, enabled: metadataEnabled))
        }

        let enabling = Reconciler.plan(
            desired: [desired(metadataEnabled: true)],
            present: [vmId.uuidString: .managed(.running)],
            lastApplied: [vmId.uuidString: 1],
            appliedEdges: [vmId.uuidString: AppliedEdgeNonces()],
            presentNetworks: [vmId.uuidString: [network]],
            presentFirecrackerMMDSInterfaces: [vmId.uuidString: []])
        #expect(enabling.items.first?.steps == [.reconfigureNetworks, .boot])

        let disabling = Reconciler.plan(
            desired: [desired(metadataEnabled: false)],
            present: [vmId.uuidString: .managed(.running)],
            lastApplied: [vmId.uuidString: 1],
            appliedEdges: [vmId.uuidString: AppliedEdgeNonces()],
            presentNetworks: [vmId.uuidString: [network]],
            presentFirecrackerMMDSInterfaces: [vmId.uuidString: ["eth0"]])
        #expect(disabling.items.first?.steps == [.reconfigureNetworks, .boot])
    }

    // MARK: - Unknown host contents (STR-138)

    @Test("A sync arriving while the manifest is unreadable converges nothing")
    func unknownPresenceConvergesNothing() async {
        let vmId = UUID()
        // Empty presence because the agent cannot read its own manifest — not
        // because the host is idle. Planning `.create` here would point a
        // second hypervisor process at a disk image the first one still has
        // open.
        let actuator = MockActuator()
        await actuator.setPresenceComplete(false)
        let reconciler = makeReconciler(actuator)

        await reconciler.apply(Self.sync([Self.desired(vmId, status: .running, generation: 3)]))
        try? await Task.sleep(nanoseconds: 100_000_000)

        let performed = await actuator.performed
        #expect(performed.isEmpty)
        // And the generation is not recorded: this agent has not converged the
        // entry and must not claim it has, so a repaired host picks the work up.
        let generation = await reconciler.observedGeneration(for: vmId.uuidString)
        #expect(generation == 0)
    }

    @Test("A tombstone is not honored either while the host's contents are unknown")
    func unknownPresenceIgnoresTombstones() async {
        let vmId = UUID()
        let actuator = MockActuator(presence: [vmId.uuidString: .managed(.running)])
        await actuator.setPresenceComplete(false)
        let reconciler = makeReconciler(actuator)

        let tombstone = DesiredWorkloadTombstone(kind: .vm, workloadId: vmId, generation: 9)
        await reconciler.apply(Self.sync([], tombstones: [tombstone]))
        try? await Task.sleep(nanoseconds: 100_000_000)

        #expect(await actuator.performed.isEmpty)
        #expect(await reconciler.unrecognizedWorkloads().isEmpty)
    }

    @Test("A quarantined workload is never created, deleted, or adopted")
    func quarantinedWorkloadIsUntouchable() {
        let vmId = UUID()
        // The entry exists — something is running under this id — but this
        // build cannot name the backend that owns it.
        let plan = Reconciler.plan(
            desired: [Self.desired(vmId, status: .running, generation: 7)],
            present: [vmId.uuidString: .quarantined],
            lastApplied: [:]
        )
        #expect(plan.items.isEmpty)

        let deleting = Reconciler.plan(
            desired: [Self.desired(vmId, status: .absent, generation: 7)],
            present: [vmId.uuidString: .quarantined],
            lastApplied: [:]
        )
        #expect(deleting.items.isEmpty)
    }

    @Test("A quarantined workload no sync lists is reported, never torn down")
    func quarantinedWorkloadIsReportedNotTornDown() {
        let vmId = UUID()
        let tombstone = DesiredWorkloadTombstone(kind: .vm, workloadId: vmId, generation: 4)
        let plan = Reconciler.plan(
            desired: [],
            present: [vmId.uuidString: .quarantined],
            lastApplied: [:],
            tombstones: [tombstone]
        )
        // Even an explicit teardown authorization cannot be acted on: there is
        // no backend to ask, which is the whole reason the entry is quarantined.
        #expect(plan.items.isEmpty)
        #expect(plan.unrecognized.map(\.status) == ["quarantined"])
        #expect(plan.unrecognized[0].workloadID == vmId.uuidString)
    }

    // MARK: - Reconciler end to end

    @Test("Duplicate sync is a no-op: identical syncs diff to nothing")
    func duplicateSyncIsNoOp() async {
        let vmId = UUID()
        let actuator = MockActuator()
        let reconciler = makeReconciler(actuator)
        let message = Self.sync([Self.desired(vmId, status: .running, generation: 1)])

        await reconciler.apply(message)
        _ = await actuator.waitForReports(1)
        let afterFirst = await actuator.performed
        #expect(afterFirst.map(\.step) == [.create, .boot])

        // Replaying the identical sync N times must change nothing.
        for _ in 0..<3 {
            await reconciler.apply(message)
        }
        // Allow any (wrong) work to surface before asserting.
        try? await Task.sleep(nanoseconds: 100_000_000)
        let afterReplays = await actuator.performed
        #expect(afterReplays.map(\.step) == [.create, .boot])
        let generation = await reconciler.observedGeneration(for: vmId.uuidString)
        #expect(generation == 1)
    }

    @Test("Stale sync arriving after a newer one cannot roll state backward")
    func staleSyncIgnoredAfterNewerApplied() async {
        let vmId = UUID()
        let actuator = MockActuator(presence: [vmId.uuidString: .managed(.running)])
        let reconciler = makeReconciler(actuator)

        // Generation 5 asks for shutdown; converge it.
        await reconciler.apply(Self.sync([Self.desired(vmId, status: .shutdown, generation: 5)]))
        _ = await actuator.waitForReports(1)
        let converged = await actuator.performed
        #expect(converged.map(\.step) == [.shutdown])

        // A reordered/replayed older sync still wants the VM running. It must
        // be rejected outright.
        await reconciler.apply(Self.sync([Self.desired(vmId, status: .running, generation: 2)]))
        try? await Task.sleep(nanoseconds: 100_000_000)
        let after = await actuator.performed
        #expect(after.map(\.step) == [.shutdown])
        let generation = await reconciler.observedGeneration(for: vmId.uuidString)
        #expect(generation == 5)
    }

    @Test("A stale generation cannot undo a newer generation that partially applied and failed transiently")
    func staleGenerationAfterPartialTransientFailure() async {
        struct Boom: Error {}
        let vmId = UUID()
        let id = vmId.uuidString
        let actuator = MockActuator()
        let clock = TestClock()
        let reconciler = makeReconciler(actuator, now: clock.now)

        // Generation 4 is the last success: nothing here, nothing wanted.
        await reconciler.apply(Self.sync([Self.desired(vmId, status: .absent, generation: 4)]))
        _ = await actuator.waitForReports(1)
        #expect(await reconciler.observedGeneration(for: id) == 4)

        // Generation 6 is accepted, creates the VM, then fails to boot.
        await actuator.setFailure(Boom(), onStep: .boot)
        await reconciler.apply(Self.sync([Self.desired(vmId, status: .running, generation: 6)]))
        _ = await actuator.waitForReports(2)
        #expect(await actuator.performed.map(\.step) == [.create])
        #expect(await actuator.presence[id] == .managed(.created))
        #expect(await reconciler.failedGeneration(for: id) == 6)

        // A delayed generation 5 is above the last success and unequal to the
        // failed generation. It must neither delete what 6 built nor, by
        // succeeding, erase 6's failure.
        await actuator.setFailure(nil)
        await reconciler.apply(Self.sync([Self.desired(vmId, status: .absent, generation: 5)]))
        try? await Task.sleep(nanoseconds: 100_000_000)
        #expect(await actuator.performed.map(\.step) == [.create])
        #expect(await actuator.presence[id] == .managed(.created))
        #expect(await actuator.reportCount == 2)
        #expect(await reconciler.observedGeneration(for: id) == 4)
        #expect(await reconciler.failedGeneration(for: id) == 6)
        #expect(await reconciler.failureClassification(for: id) == .transient)
        #expect(await reconciler.lastError(for: id) != nil)

        // The accepted generation itself still retries after its backoff and
        // finishes from where it stopped.
        clock.advance(by: 60)
        await reconciler.apply(Self.sync([Self.desired(vmId, status: .running, generation: 6)]))
        _ = await actuator.waitForReports(3)
        #expect(await actuator.performed.map(\.step) == [.create, .boot])
        #expect(await reconciler.observedGeneration(for: id) == 6)
        #expect(await reconciler.lastError(for: id) == nil)
    }

    @Test("A stale generation cannot run or clear a newer permanent failure; a newer generation still can")
    func staleGenerationAfterPartialPermanentFailure() async {
        let vmId = UUID()
        let id = vmId.uuidString
        let actuator = MockActuator()
        let reconciler = makeReconciler(actuator)

        await actuator.setFailure(StorageBackendError.hostMisconfiguration("qemu-img missing"), onStep: .boot)
        await reconciler.apply(Self.sync([Self.desired(vmId, status: .running, generation: 6)]))
        _ = await actuator.waitForReports(1)
        #expect(await actuator.performed.map(\.step) == [.create])
        #expect(await reconciler.failureClassification(for: id) == .permanent)

        await actuator.setFailure(nil)
        await reconciler.apply(Self.sync([Self.desired(vmId, status: .absent, generation: 5)]))
        try? await Task.sleep(nanoseconds: 100_000_000)
        #expect(await actuator.performed.map(\.step) == [.create])
        #expect(await actuator.presence[id] == .managed(.created))
        #expect(await reconciler.failedGeneration(for: id) == 6)
        #expect(await reconciler.failureClassification(for: id) == .permanent)
        // Rejected as stale, not counted as a suppressed retry of generation 6.
        #expect(await reconciler.retryCapSuppressions == 0)

        // Generation 6 itself stays suppressed, exactly as before.
        await reconciler.apply(Self.sync([Self.desired(vmId, status: .running, generation: 6)]))
        try? await Task.sleep(nanoseconds: 100_000_000)
        #expect(await actuator.performed.map(\.step) == [.create])
        #expect(await reconciler.retryCapSuppressions == 1)

        // A newer generation re-arms convergence.
        await reconciler.apply(Self.sync([Self.desired(vmId, status: .running, generation: 7)]))
        _ = await actuator.waitForReports(2)
        #expect(await actuator.performed.map(\.step) == [.create, .boot])
        #expect(await reconciler.observedGeneration(for: id) == 7)
        #expect(await reconciler.lastError(for: id) == nil)
    }

    @Test("A tombstone minted from the last success still tears down below a failed accepted generation")
    func tombstoneBelowAcceptedFailedGenerationStillDeletes() async {
        struct Boom: Error {}
        let vmId = UUID()
        let id = vmId.uuidString
        let actuator = MockActuator()
        let reconciler = makeReconciler(actuator)

        await actuator.setFailure(Boom(), onStep: .boot)
        await reconciler.apply(Self.sync([Self.desired(vmId, status: .running, generation: 6)]))
        _ = await actuator.waitForReports(1)
        #expect(await actuator.presence[id] == .managed(.created))
        #expect(await reconciler.observedGeneration(for: id) == 0)

        // The row is gone. The control plane mints the tombstone one past the
        // reported observed generation, which is below accepted generation 6.
        await actuator.setFailure(nil)
        let tombstone = DesiredWorkloadTombstone(kind: .vm, workloadId: vmId, generation: 1)
        await reconciler.apply(Self.sync([], tombstones: [tombstone]))
        _ = await actuator.waitForReports(2)
        #expect(await actuator.performed.map(\.step) == [.create, .delete])
        #expect(await actuator.presence[id] == nil)
    }

    @Test("Orphan is re-adopted and then converged toward the desired status")
    func orphanReadoptedAndConverged() async {
        let vmId = UUID()
        let actuator = MockActuator(presence: [vmId.uuidString: .orphaned])
        await actuator.setAdoptedStatus(.shutdown)
        let reconciler = makeReconciler(actuator)

        await reconciler.apply(Self.sync([Self.desired(vmId, status: .running, generation: 1)]))
        _ = await actuator.waitForReports(1)

        // Adoption first, then the post-adoption plan (shutdown → running = boot).
        let performed = await actuator.performed
        #expect(performed.map(\.step) == [.adopt, .boot])
        let generation = await reconciler.observedGeneration(for: vmId.uuidString)
        #expect(generation == 1)
    }

    @Test("Transient failures retry at every boundary and continue hourly at one generation")
    func transientFailureBackoff() async {
        struct Boom: Error {}
        let vmId = UUID()
        let actuator = MockActuator()
        await actuator.setFailure(Boom())
        let clock = TestClock()
        let reconciler = makeReconciler(actuator, now: clock.now)
        let message = Self.sync([Self.desired(vmId, status: .running, generation: 1)])

        await reconciler.apply(message)
        _ = await actuator.waitForReports(1)

        // Mutation nudges and the instant before each boundary do not consume
        // another attempt. The exact boundary does.
        await reconciler.apply(message)
        await reconciler.apply(message)
        clock.advance(by: 59)
        await reconciler.apply(message)
        #expect(await actuator.reportCount == 1)

        clock.advance(by: 1)
        await reconciler.apply(message)
        _ = await actuator.waitForReports(2)
        clock.advance(by: 299)
        await reconciler.apply(message)
        #expect(await actuator.reportCount == 2)

        clock.advance(by: 1)
        await reconciler.apply(message)
        _ = await actuator.waitForReports(3)
        clock.advance(by: 899)
        await reconciler.apply(message)
        #expect(await actuator.reportCount == 3)

        clock.advance(by: 1)
        await reconciler.apply(message)
        _ = await actuator.waitForReports(4)
        clock.advance(by: 3_599)
        await reconciler.apply(message)
        #expect(await actuator.reportCount == 4)

        clock.advance(by: 1)
        await reconciler.apply(message)
        _ = await actuator.waitForReports(5)
        clock.advance(by: 3_600)
        await reconciler.apply(message)
        _ = await actuator.waitForReports(6)

        let reports = await actuator.reportCount
        #expect(reports == 6)
        let lastError = await reconciler.lastError(for: vmId.uuidString)
        #expect(lastError != nil)
        #expect(await reconciler.retryCapSuppressions == 0)

        // The same generation recovers once the transient condition clears.
        await actuator.setFailure(nil)
        clock.advance(by: 3_600)
        await reconciler.apply(message)
        _ = await actuator.waitForReports(7)
        let performed = await actuator.performed
        #expect(performed.map(\.step) == [.create, .boot])
        let clearedError = await reconciler.lastError(for: vmId.uuidString)
        #expect(clearedError == nil)
        let generation = await reconciler.observedGeneration(for: vmId.uuidString)
        #expect(generation == 1)
    }

    @Test("Permanent retry suppression warns and increments its counter once")
    func permanentFailureStopsRetriesImmediately() async {
        let vmId = UUID()
        let actuator = MockActuator()
        await actuator.setFailure(StorageBackendError.hostMisconfiguration("qemu-img missing"))
        let reconciler = makeReconciler(actuator)
        let message = Self.sync([Self.desired(vmId, status: .running, generation: 1)])

        await reconciler.apply(message)
        _ = await actuator.waitForReports(1)

        // Re-driving the same generation is pointless for a host problem —
        // the convergence must not run again.
        await reconciler.apply(message)
        await reconciler.apply(message)
        try? await Task.sleep(nanoseconds: 100_000_000)
        let reports = await actuator.reportCount
        #expect(reports == 1)
        let lastError = await reconciler.lastError(for: vmId.uuidString)
        #expect(lastError?.contains("qemu-img missing") == true)
        #expect(await reconciler.failureClassification(for: vmId.uuidString) == .permanent)
        #expect(await reconciler.retryCapSuppressions == 1)

        // A new generation (operator retry after fixing the host) re-arms
        // the loop exactly like a capped transient failure.
        await actuator.setFailure(nil)
        await reconciler.apply(Self.sync([Self.desired(vmId, status: .running, generation: 2)]))
        _ = await actuator.waitForReports(2)
        let performed = await actuator.performed
        #expect(performed.map(\.step) == [.create, .boot])
        let clearedError = await reconciler.lastError(for: vmId.uuidString)
        #expect(clearedError == nil)
        #expect(await reconciler.retryCapSuppressions == 1)
    }

    @Test("Waiting on a dependency reports no error and retries every sync")
    func dependencyPendingWaitsWithoutFailing() async {
        let vmId = UUID()
        let actuator = MockActuator()
        // e.g. a VM port on a shared site NB whose switch the site's network
        // controller hasn't realized yet (issue #343).
        await actuator.setFailure(ConvergenceError.sourceNotReady("switch not realized yet"))
        let reconciler = makeReconciler(actuator)
        let message = Self.sync([Self.desired(vmId, status: .running, generation: 1)])

        // Every sync keeps re-driving the item without any backoff.
        let rounds = 5
        for attempt in 1...rounds {
            await reconciler.apply(message)
            _ = await actuator.waitForReports(attempt)
        }
        let reports = await actuator.reportCount
        #expect(reports == rounds)
        // ...and none of it is reported as an error — a `lastError` here would
        // fail the pending create operation on the control plane before the
        // controller's topology sync had a chance to land.
        let lastError = await reconciler.lastError(for: vmId.uuidString)
        #expect(lastError == nil)

        // The dependency lands (controller realized the switch): converges.
        await actuator.setFailure(nil)
        await reconciler.apply(message)
        _ = await actuator.waitForReports(rounds + 1)
        let performed = await actuator.performed
        #expect(performed.map(\.step) == [.create, .boot])
        let generation = await reconciler.observedGeneration(for: vmId.uuidString)
        #expect(generation == 1)
    }

    @Test("A capacity-blocked create reports its remedy and recovers at the same generation")
    func capacityBlockedCreateRecoversAtSameGeneration() async {
        let vmId = UUID()
        let actuator = MockActuator()
        await actuator.setFailure(
            HostCapacityAdmissionError(
                agentName: "n3",
                resource: .cpu,
                available: HostReservation(cpus: 2),
                required: HostReservation(cpus: 8)))
        let reconciler = makeReconciler(actuator)
        let message = Self.sync([Self.desired(vmId, status: .running, generation: 1)])

        await reconciler.apply(message)
        _ = await actuator.waitForReports(1)

        let blockedError = await reconciler.lastError(for: vmId.uuidString)
        #expect(blockedError?.contains("agent `n3`") == true)
        #expect(blockedError?.contains("2 vCPUs available") == true)
        #expect(blockedError?.contains("requires 8 additional vCPUs") == true)
        #expect(await reconciler.failureClassification(for: vmId.uuidString) == .blocked)

        await actuator.setFailure(nil)
        await reconciler.apply(message)
        _ = await actuator.waitForReports(2)

        #expect(await actuator.performed.map(\.step) == [.create, .boot])
        #expect(await reconciler.lastError(for: vmId.uuidString) == nil)
        #expect(await reconciler.observedGeneration(for: vmId.uuidString) == 1)
    }

    @Test("An ENOSPC-blocked create recovers at the same generation after space is freed")
    func diskSpaceBlockedCreateRecoversAtSameGeneration() async {
        let vmId = UUID()
        let actuator = MockActuator()
        await actuator.setFailure(
            StorageBackendError.insufficientDiskSpace(
                "no space left on device; free space on the volume filesystem"))
        let reconciler = makeReconciler(actuator)
        let message = Self.sync([Self.desired(vmId, status: .running, generation: 1)])

        await reconciler.apply(message)
        _ = await actuator.waitForReports(1)
        #expect(
            await reconciler.lastError(for: vmId.uuidString)?
                .contains("free space on the volume filesystem") == true)
        #expect(await reconciler.failureClassification(for: vmId.uuidString) == .blocked)

        await actuator.setFailure(nil)
        await reconciler.apply(message)
        _ = await actuator.waitForReports(2)

        #expect(await actuator.performed.map(\.step) == [.create, .boot])
        #expect(await reconciler.lastError(for: vmId.uuidString) == nil)
        #expect(await reconciler.observedGeneration(for: vmId.uuidString) == 1)
    }

    @Test("Tombstoned deletes are exempt from transient backoff")
    func tombstonedDeleteRetriesEverySync() async {
        struct Boom: Error {}
        let vmId = UUID()
        let actuator = MockActuator(presence: [vmId.uuidString: .managed(.running)])
        await actuator.setFailure(Boom())
        let reconciler = makeReconciler(actuator)

        // A tombstoned workload has no control-plane row, so nothing can ever
        // mint a new generation to re-arm a terminal failure — every sync must
        // keep retrying the delete or the stray process leaks until restart.
        let tombstone = DesiredWorkloadTombstone(kind: .vm, workloadId: vmId, generation: 1)
        let rounds = 5
        for attempt in 1...rounds {
            await reconciler.apply(Self.sync([], tombstones: [tombstone]))
            _ = await actuator.waitForReports(attempt)
        }
        let reports = await actuator.reportCount
        #expect(reports == rounds)

        // Once the failure clears, the delete converges.
        await actuator.setFailure(nil)
        await reconciler.apply(Self.sync([], tombstones: [tombstone]))
        _ = await actuator.waitForReports(rounds + 1)
        let presence = await actuator.presence
        #expect(presence.isEmpty)
    }

    @Test("A sync that omits a VM holds it and reports it; only a tombstone removes it")
    func unlistedVMHeldThenTombstoned() async {
        let vmId = UUID()
        let actuator = MockActuator(presence: [vmId.uuidString: .managed(.running)])
        let reconciler = makeReconciler(actuator)

        await reconciler.apply(Self.sync([]))
        _ = await actuator.waitForReports(1)

        // Nothing was actuated, the VM is still running, and the control plane
        // has been told about it.
        let performedWhileHeld = await actuator.performed
        #expect(performedWhileHeld.isEmpty)
        let heldPresence = await actuator.presence
        #expect(heldPresence.count == 1)
        let held = await reconciler.unrecognizedWorkloads()
        #expect(held.map(\.workloadID) == [vmId.uuidString])
        // The hold is reported immediately rather than waiting for the next
        // heartbeat: it is one half of a round trip the control plane can't
        // finish until it has seen it.
        #expect(await actuator.reportCount == 1)

        await reconciler.apply(
            Self.sync(
                [],
                tombstones: [DesiredWorkloadTombstone(kind: .vm, workloadId: vmId, generation: 1)]))
        // Two more reports: the held set emptying, and the delete finishing.
        _ = await actuator.waitForReports(3)

        let performed = await actuator.performed
        #expect(performed.map(\.step) == [.delete])
        let presence = await actuator.presence
        #expect(presence.isEmpty)
        // Gone from the host, so no longer held either.
        let stillHeld = await reconciler.unrecognizedWorkloads()
        #expect(stillHeld.isEmpty)
    }

    // MARK: - Confirmed absences (STR-386)

    @Test("A restarted agent confirms a deletion that finished before it could report it")
    func confirmsDeletionFoundAlreadyDone() async {
        // The host is empty because the previous process finished the teardown.
        // Nothing is left to do, so saying so is all this process can offer.
        let vmId = UUID()
        let actuator = MockActuator(presence: [:])
        let reconciler = makeReconciler(actuator)
        #expect(await reconciler.confirmedAbsences().isEmpty)

        await reconciler.apply(Self.sync([Self.desired(vmId, status: .absent, generation: 4)]))
        _ = await actuator.waitForReports(1)

        #expect(await actuator.performed.isEmpty)
        #expect(
            await reconciler.confirmedAbsences()
                == [ConfirmedWorkloadAbsence(kind: .vm, workloadId: vmId, generation: 4)])
        // Reported at once, not on the next heartbeat.
        #expect(await actuator.reportCount == 1)

        // Repeats while the control plane still asks, and stops once it does not.
        await reconciler.apply(Self.sync([Self.desired(vmId, status: .absent, generation: 4)]))
        #expect(await reconciler.confirmedAbsences().count == 1)
        await reconciler.apply(Self.sync([]))
        #expect(await reconciler.confirmedAbsences().isEmpty)
    }

    @Test("A deletion is confirmed only after it succeeds")
    func confirmsDeletionOnlyOnceDone() async {
        struct Boom: Error {}
        let vmId = UUID()
        let actuator = MockActuator(presence: [vmId.uuidString: .managed(.running)])
        await actuator.setFailure(Boom())
        let reconciler = makeReconciler(actuator)

        await reconciler.apply(Self.sync([Self.desired(vmId, status: .absent, generation: 2)]))
        _ = await actuator.waitForReports(1)
        #expect(await reconciler.confirmedAbsences().isEmpty)

        await actuator.setFailure(nil)
        await reconciler.apply(Self.sync([Self.desired(vmId, status: .absent, generation: 3)]))
        _ = await actuator.waitForReports(2)
        #expect(
            await reconciler.confirmedAbsences()
                == [ConfirmedWorkloadAbsence(kind: .vm, workloadId: vmId, generation: 3)])
    }

    @Test("A host that cannot see itself confirms nothing, not even what it confirmed before")
    func blindHostConfirmsNothing() async {
        let vmId = UUID()
        let actuator = MockActuator(presence: [:])
        let reconciler = makeReconciler(actuator)
        let sync = Self.sync([Self.desired(vmId, status: .absent, generation: 2)])
        await reconciler.apply(sync)
        #expect(await reconciler.confirmedAbsences().count == 1)

        await actuator.setPresenceComplete(false)
        await reconciler.apply(sync)
        #expect(await reconciler.confirmedAbsences().isEmpty)
    }

    @Test("A report never confirms an artifact it lists, or one in a store it could not read")
    func confirmationsYieldToTheReport() {
        let listed = UUID()
        let gone = UUID()
        let volume = UUID()
        let checkpoint = UUID()
        let all = [
            ConfirmedWorkloadAbsence(kind: .vm, workloadId: listed, generation: 2),
            ConfirmedWorkloadAbsence(kind: .vm, workloadId: gone, generation: 2),
            ConfirmedWorkloadAbsence(kind: .volume, workloadId: volume, generation: 2),
            ConfirmedWorkloadAbsence(kind: .vmCheckpoint, workloadId: checkpoint, generation: 2),
        ]
        let vms = [ObservedVMState(vmId: listed, status: .unknown, observedGeneration: 0)]
        #expect(
            all.omittingListed(vms: vms, sandboxes: [], volumes: nil, snapshots: nil).map(\.workloadID)
                == [gone.uuidString])
        #expect(
            all.omittingListed(vms: vms, sandboxes: [], volumes: [], snapshots: []).map(\.workloadID)
                == [gone.uuidString, volume.uuidString, checkpoint.uuidString])
    }

    // MARK: - Blast-radius guard (STR-98 phase 2)

    @Test("A sync tombstoning the whole host is refused and reported")
    func teardownGuardRefusesWholeHost() async {
        let ids = (0..<5).map { _ in UUID() }
        let actuator = MockActuator(
            presence: Dictionary(uniqueKeysWithValues: ids.map { ($0.uuidString, .managed(.running)) }))
        let reconciler = makeReconciler(actuator)

        let tombstones = ids.map {
            DesiredWorkloadTombstone(kind: .vm, workloadId: $0, generation: 1)
        }
        await reconciler.apply(Self.sync([], tombstones: tombstones))
        _ = await actuator.waitForReports(1)

        let performed = await actuator.performed
        #expect(performed.isEmpty)
        let presence = await actuator.presence
        #expect(presence.count == 5)
        let refusal = await reconciler.lastTeardownRefusal()
        #expect(refusal?.requestedTeardowns == 5)
        #expect(refusal?.presentWorkloads == 5)
    }

    @Test("A small share of the host tears down normally, and clears a prior refusal")
    func teardownGuardAllowsSmallBatch() async {
        let ids = (0..<20).map { _ in UUID() }
        let actuator = MockActuator(
            presence: Dictionary(uniqueKeysWithValues: ids.map { ($0.uuidString, .managed(.running)) }))
        let reconciler = makeReconciler(actuator)

        // Refuse first, so the next sync has a refusal to clear.
        await reconciler.apply(
            Self.sync(
                [],
                tombstones: ids.map { DesiredWorkloadTombstone(kind: .vm, workloadId: $0, generation: 1) }))
        _ = await actuator.waitForReports(1)
        #expect(await reconciler.lastTeardownRefusal() != nil)

        await reconciler.apply(
            Self.sync(
                [],
                tombstones: [DesiredWorkloadTombstone(kind: .vm, workloadId: ids[0], generation: 1)]))
        // The refusal clearing reports, and so does the delete finishing.
        _ = await actuator.waitForReports(3)

        let performed = await actuator.performed
        #expect(performed.map(\.step) == [.delete])
        let presence = await actuator.presence
        #expect(presence.count == 19)
        #expect(await reconciler.lastTeardownRefusal() == nil)
    }

    @Test("A refused sync still converges everything that isn't a teardown")
    func teardownGuardDoesNotBlockOtherWork() async {
        let ids = (0..<5).map { _ in UUID() }
        let bootId = UUID()
        var presence = Dictionary(
            uniqueKeysWithValues: ids.map { ($0.uuidString, VMPresence.managed(.running)) })
        presence[bootId.uuidString] = .managed(.shutdown)
        let actuator = MockActuator(presence: presence)
        let reconciler = makeReconciler(actuator)

        await reconciler.apply(
            Self.sync(
                [Self.desired(bootId, status: .running, generation: 1)],
                tombstones: ids.map { DesiredWorkloadTombstone(kind: .vm, workloadId: $0, generation: 1) }))
        // One report for the refusal, one for the boot that still ran.
        _ = await actuator.waitForReports(2)

        let performed = await actuator.performed
        #expect(performed.map(\.step) == [.boot])
        #expect(await reconciler.lastTeardownRefusal() != nil)
    }

    @Test("The operator override converges a full-host teardown")
    func teardownGuardOverride() async {
        let ids = (0..<5).map { _ in UUID() }
        let actuator = MockActuator(
            presence: Dictionary(uniqueKeysWithValues: ids.map { ($0.uuidString, .managed(.running)) }))
        let reconciler = Reconciler(
            actuator: actuator, queue: SerialTaskQueue(), logger: Logger(label: "test"),
            teardownGuard: TeardownGuard(allowBulkTeardown: true), metadataStore: MetadataStore())

        await reconciler.apply(
            Self.sync(
                [],
                tombstones: ids.map { DesiredWorkloadTombstone(kind: .vm, workloadId: $0, generation: 1) }))
        _ = await actuator.waitForReports(5)

        let presence = await actuator.presence
        #expect(presence.isEmpty)
        #expect(await reconciler.lastTeardownRefusal() == nil)
    }

    @Test("The guard needs both halves: three teardowns on a three-VM host proceed")
    func teardownGuardHonorsTheAbsoluteFloor() async {
        let ids = (0..<3).map { _ in UUID() }
        let actuator = MockActuator(
            presence: Dictionary(uniqueKeysWithValues: ids.map { ($0.uuidString, .managed(.running)) }))
        let reconciler = makeReconciler(actuator)

        await reconciler.apply(
            Self.sync(
                [],
                tombstones: ids.map { DesiredWorkloadTombstone(kind: .vm, workloadId: $0, generation: 1) }))
        _ = await actuator.waitForReports(3)

        let presence = await actuator.presence
        #expect(presence.isEmpty)
        #expect(await reconciler.lastTeardownRefusal() == nil)
    }

    // MARK: - Online resize (issue #568)

    @Test("Running VM whose desired spec grew plans a resize")
    func planResizesGrownRunningVM() {
        let vmId = UUID()
        let plan = Reconciler.plan(
            desired: [Self.desiredSized(vmId, generation: 2, cpus: 6)],
            present: [vmId.uuidString: .managed(.running)],
            lastApplied: [vmId.uuidString: 1],
            presentSizing: [vmId.uuidString: VMSizing(cpus: 2, memoryBytes: 1 << 30)]
        )
        #expect(plan.items.count == 1)
        #expect(plan.items[0].steps == [.resize])
        #expect(plan.items[0].generation == 2)
    }

    @Test("Memory-only change on a running VM plans a resize")
    func planResizesMemoryChange() {
        let vmId = UUID()
        let plan = Reconciler.plan(
            desired: [Self.desiredSized(vmId, generation: 2, cpus: 2, memoryBytes: 4 << 30)],
            present: [vmId.uuidString: .managed(.running)],
            lastApplied: [vmId.uuidString: 1],
            presentSizing: [vmId.uuidString: VMSizing(cpus: 2, memoryBytes: 1 << 30)]
        )
        #expect(plan.items.map(\.steps) == [[.resize]])
    }

    @Test("Matching sizing on a converged VM plans nothing")
    func planSkipsResizeWhenSizeMatches() {
        let vmId = UUID()
        let plan = Reconciler.plan(
            desired: [Self.desiredSized(vmId, generation: 2, cpus: 2)],
            present: [vmId.uuidString: .managed(.running)],
            lastApplied: [vmId.uuidString: 2],
            presentSizing: [vmId.uuidString: VMSizing(cpus: 2, memoryBytes: 1 << 30)],
            appliedEdges: [vmId.uuidString: AppliedEdgeNonces()]
        )
        #expect(plan.items.isEmpty)
    }

    // MARK: - Balloon targets (issue #567 phase 2)

    @Test("Setting a balloon target on a running VM plans a resize")
    func planResizesForNewBalloonTarget() {
        let vmId = UUID()
        let plan = Reconciler.plan(
            desired: [Self.desiredSized(vmId, generation: 2, cpus: 2, balloonTargetBytes: 512 << 20)],
            present: [vmId.uuidString: .managed(.running)],
            lastApplied: [vmId.uuidString: 1],
            presentSizing: [vmId.uuidString: VMSizing(cpus: 2, memoryBytes: 1 << 30)]
        )
        #expect(plan.items.map(\.steps) == [[.resize]])
    }

    /// Clearing a target is a real convergence step — the balloon has to
    /// deflate — not the same as never having had one.
    @Test("Clearing a balloon target on a running VM plans a resize")
    func planResizesWhenBalloonTargetCleared() {
        let vmId = UUID()
        let plan = Reconciler.plan(
            desired: [Self.desiredSized(vmId, generation: 2, cpus: 2)],
            present: [vmId.uuidString: .managed(.running)],
            lastApplied: [vmId.uuidString: 1],
            presentSizing: [
                vmId.uuidString: VMSizing(cpus: 2, memoryBytes: 1 << 30, balloonTargetBytes: 512 << 20)
            ]
        )
        #expect(plan.items.map(\.steps) == [[.resize]])
    }

    @Test("A balloon target already applied plans nothing")
    func planSkipsResizeWhenBalloonTargetMatches() {
        let vmId = UUID()
        let plan = Reconciler.plan(
            desired: [Self.desiredSized(vmId, generation: 2, cpus: 2, balloonTargetBytes: 512 << 20)],
            present: [vmId.uuidString: .managed(.running)],
            lastApplied: [vmId.uuidString: 2],
            presentSizing: [
                vmId.uuidString: VMSizing(cpus: 2, memoryBytes: 1 << 30, balloonTargetBytes: 512 << 20)
            ],
            appliedEdges: [vmId.uuidString: AppliedEdgeNonces()]
        )
        #expect(plan.items.isEmpty)
    }

    @Test("A stopped VM boots into the new size instead of resizing")
    func planBootsRatherThanResizesStoppedVM() {
        let vmId = UUID()
        let plan = Reconciler.plan(
            desired: [Self.desiredSized(vmId, generation: 2, cpus: 6)],
            present: [vmId.uuidString: .managed(.shutdown)],
            lastApplied: [vmId.uuidString: 1],
            presentSizing: [vmId.uuidString: VMSizing(cpus: 2, memoryBytes: 1 << 30)]
        )
        #expect(plan.items.map(\.steps) == [[.boot]])
    }

    @Test("A stopped vCPU shrink is applied before its generation converges")
    func stoppedVCPUShrinkConvergesOnlyAfterResize() async {
        let vmId = UUID()
        let key = vmId.uuidString
        let actuator = MockActuator(presence: [key: .managed(.shutdown)])
        await actuator.setSizing([key: VMSizing(cpus: 2, memoryBytes: 1 << 30)])
        let reconciler = makeReconciler(actuator)

        await reconciler.apply(
            Self.sync([
                Self.desiredSized(vmId, status: .shutdown, generation: 2, cpus: 1)
            ]))
        _ = await actuator.waitForReports(1)

        #expect(await actuator.performed.map(\.step) == [.resize])
        #expect(await reconciler.observedGeneration(for: key) == 2)
    }

    @Test("A failed stopped vCPU shrink cannot advance the observed generation")
    func failedStoppedVCPUShrinkDoesNotConverge() async {
        let vmId = UUID()
        let key = vmId.uuidString
        let actuator = MockActuator(presence: [key: .managed(.shutdown)])
        await actuator.setSizing([key: VMSizing(cpus: 2, memoryBytes: 1 << 30)])
        await actuator.setFailure(
            HypervisorServiceError.invalidConfiguration("persistent definition unchanged"))
        let reconciler = makeReconciler(actuator)

        await reconciler.apply(
            Self.sync([
                Self.desiredSized(vmId, status: .shutdown, generation: 2, cpus: 1)
            ]))
        _ = await actuator.waitForReports(1)

        #expect(await reconciler.observedGeneration(for: key) == 0)
        #expect(await reconciler.lastError(for: key)?.contains("persistent definition unchanged") == true)
    }

    @Test("A stopped vCPU shrink is applied before boot")
    func stoppedVCPUShrinkPrecedesBoot() {
        let vmId = UUID()
        let plan = Reconciler.plan(
            desired: [Self.desiredSized(vmId, generation: 2, cpus: 1)],
            present: [vmId.uuidString: .managed(.shutdown)],
            lastApplied: [vmId.uuidString: 1],
            presentSizing: [vmId.uuidString: VMSizing(cpus: 2, memoryBytes: 1 << 30)]
        )

        #expect(plan.items.map(\.steps) == [[.resize, .boot]])
    }

    @Test("A stale resize sync is dropped")
    func planDropsStaleResize() {
        let vmId = UUID()
        let plan = Reconciler.plan(
            desired: [Self.desiredSized(vmId, generation: 1, cpus: 6)],
            present: [vmId.uuidString: .managed(.running)],
            lastApplied: [vmId.uuidString: 4],
            presentSizing: [vmId.uuidString: VMSizing(cpus: 2, memoryBytes: 1 << 30)]
        )
        #expect(plan.items.isEmpty)
    }

    @Test("Applying a resize sync drives the step and advances the generation")
    func resizeConverges() async {
        let vmId = UUID()
        let key = vmId.uuidString
        let actuator = MockActuator(presence: [key: .managed(.running)])
        await actuator.setSizing([key: VMSizing(cpus: 2, memoryBytes: 1 << 30)])
        let reconciler = makeReconciler(actuator)

        await reconciler.apply(Self.sync([Self.desiredSized(vmId, generation: 2, cpus: 6)]))
        _ = await actuator.waitForReports(1)

        let performed = await actuator.performed
        #expect(performed.map(\.step) == [.resize])
        let applied = await reconciler.observedGeneration(for: key)
        #expect(applied == 2)

        // Re-applying the same sync is a no-op now that the VM runs the size
        // the spec asks for.
        await reconciler.apply(Self.sync([Self.desiredSized(vmId, generation: 2, cpus: 6)]))
        let stillOnce = await actuator.performed
        #expect(stillOnce.count == 1)
    }

    // MARK: - Bug hunt: probes and outcomes (STR-477)

    @Test(
        "A VM whose status probe did not answer plans nothing and keeps its generation unapplied",
        arguments: [DesiredVMStatus.running, .paused, .shutdown])
    func unreadableStatusPlansNothing(desired: DesiredVMStatus) {
        let vmId = UUID()
        let plan = Reconciler.plan(
            desired: [Self.desired(vmId, status: desired, generation: 3)],
            present: [vmId.uuidString: .managed(.unknown)],
            lastApplied: [vmId.uuidString: 2],
            presentNetworks: [vmId.uuidString: [NetworkSpec(network: "a", networkId: UUID())]])
        #expect(plan.items.isEmpty)
        #expect(plan.unrecognized.isEmpty)
    }

    @Test("A delete does not wait for a status probe to answer")
    func unreadableStatusStillDeletes() {
        let wanted = UUID()
        let tombstoned = UUID()
        let plan = Reconciler.plan(
            desired: [Self.desired(wanted, status: .absent, generation: 3)],
            present: [wanted.uuidString: .managed(.unknown), tombstoned.uuidString: .managed(.unknown)],
            lastApplied: [:],
            tombstones: [DesiredWorkloadTombstone(kind: .vm, workloadId: tombstoned, generation: 4)])
        #expect(Set(plan.items.map(\.id)) == [wanted.uuidString, tombstoned.uuidString])
        #expect(plan.items.allSatisfy { $0.steps == [.delete] })
    }

    @Test("A running VM behind a slow hypervisor is not booted, and converges once its status is read")
    func unreadableStatusDoesNotBootARunningVM() async {
        let vmId = UUID()
        let key = vmId.uuidString
        let actuator = MockActuator(presence: [key: .managed(.unknown)])
        let reconciler = makeReconciler(actuator)
        let message = Self.sync([Self.desired(vmId, status: .running, generation: 5)])

        await reconciler.apply(message)
        #expect(await actuator.performed.isEmpty)
        #expect(await reconciler.observedGeneration(for: key) == 0)
        #expect(await reconciler.lastError(for: key) == nil)

        await actuator.setPresence(key, .managed(.running))
        await reconciler.apply(message)
        #expect(await actuator.performed.isEmpty)
        #expect(await reconciler.observedGeneration(for: key) == 5)
    }

    @Test("A failure at the applied generation clears once the VM is observed converged, without waiting out backoff")
    func selfHealedFailureClears() async {
        let vmId = UUID()
        let key = vmId.uuidString
        let clock = TestClock()
        let actuator = MockActuator(presence: [key: .managed(.running)])
        let reconciler = makeReconciler(actuator, now: clock.now)
        let message = Self.sync([Self.desired(vmId, status: .running, generation: 4)])

        await reconciler.apply(message)
        #expect(await reconciler.observedGeneration(for: key) == 4)

        // The guest powers off, and the one boot that drift plans fails.
        await actuator.setPresence(key, .managed(.shutdown))
        await actuator.setFailure(HypervisorServiceError.timeout("boot"))
        await reconciler.apply(message)
        _ = await actuator.waitForReports(2)
        #expect(await reconciler.failedGeneration(for: key) == 4)
        #expect(await reconciler.observedGeneration(for: key) == 4)

        // It comes back by itself. Nothing is left to do, and the report must
        // stop saying both "converged at 4" and "failed at 4".
        await actuator.setFailure(nil)
        await actuator.setPresence(key, .managed(.running))
        await reconciler.apply(message)
        #expect(await reconciler.failedGeneration(for: key) == nil)
        #expect(await reconciler.lastError(for: key) == nil)
        #expect(await reconciler.observedGeneration(for: key) == 4)
        #expect(await actuator.performed.isEmpty)
        #expect(await actuator.reportCount == 3)

        // Settled: later syncs plan nothing for it.
        await reconciler.apply(message)
        #expect(await actuator.reportCount == 3)
    }

    @Test("A permanent failure is not lifted by observing the VM")
    func permanentFailureSurvivesObservation() async {
        let vmId = UUID()
        let key = vmId.uuidString
        let actuator = MockActuator(presence: [key: .managed(.running)])
        let reconciler = makeReconciler(actuator)
        let message = Self.sync([Self.desired(vmId, status: .running, generation: 4)])
        await reconciler.apply(message)

        await actuator.setPresence(key, .managed(.shutdown))
        await actuator.setFailure(ConvergenceError.unsupported("this host cannot start it"))
        await reconciler.apply(message)
        _ = await actuator.waitForReports(2)

        await actuator.setFailure(nil)
        await actuator.setPresence(key, .managed(.running))
        await reconciler.apply(message)
        #expect(await reconciler.failedGeneration(for: key) == 4)
        #expect(await reconciler.failureClassification(for: key) == .permanent)
    }

    @Test(
        "A step cut short by agent shutdown records no outcome and sends no report",
        arguments: [ReconcileStep.boot, .convergeGuestConfig])
    func shutdownIsNotAVerdict(step: ReconcileStep) async {
        let vmId = UUID()
        let key = vmId.uuidString
        let actuator = MockActuator(presence: [key: .managed(.shutdown)])
        await actuator.setFailure(ConvergenceInterrupted(), onStep: step)
        let reconciler = makeReconciler(actuator)
        let message = Self.sync([
            DesiredVMState(
                vmId: vmId, hypervisorType: .qemu, spec: Self.spec(), desiredStatus: .running,
                generation: 7,
                guestConfig: GuestConfig(packages: [GuestPackage(name: "curl", state: .present)]))
        ])

        await reconciler.apply(message)
        var waited = 0
        while await !reconciler.inFlightWorkloads(kind: .vm).isEmpty, waited < 5000 {
            try? await Task.sleep(nanoseconds: 5_000_000)
            waited += 5
        }
        #expect(await reconciler.inFlightWorkloads(kind: .vm).isEmpty)
        let facts = await reconciler.facts(for: key)
        #expect(facts.lastError == nil)
        #expect(facts.failedGeneration == nil)
        #expect(facts.guestConfigFailedGeneration == nil)
        #expect(facts.observedGeneration == 0)
        #expect(await actuator.reportCount == 0)
        #expect(await reconciler.failedConvergences(kind: .vm).isEmpty)

        // Nothing was decided, so the same generation is simply planned again.
        await actuator.setFailure(nil)
        await reconciler.apply(message)
        _ = await actuator.waitForReports(1)
        #expect(await reconciler.observedGeneration(for: key) == 7)
    }
}
