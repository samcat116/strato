import Foundation
import Logging
import StratoAgentTestSupport
import StratoShared
import Testing

@testable import StratoAgentCore

/// Work that stops at `waitingOnDependency` is planned again as soon as other
/// work on the host may have satisfied it (STR-385). Every test here applies
/// exactly one sync: before the fix, anything that waited needed a second one,
/// which an idle control-plane poll holds back for up to 45 seconds.
@Suite("Dependency retries")
struct DependencyRetryTests {
    /// Models the parts of the host a dependency wait turns on: a volume cannot
    /// attach to a VM that is not here, an image-backed volume starts at the
    /// image's size, a VM does not boot until its root disk is attached at the
    /// admitted size, and a boot may need one of a fixed number of permits.
    private actor Host: ReconcileActuator {
        private var vms: [String: VMPresence]
        private var volumes: [String: ObservedVolumeFacts] = [:]
        private let imageSize: Int64
        private var permits: Int
        private(set) var attempts: [(step: ReconcileStep, id: String)] = []
        /// Runs before the step does anything; throwing fails the step.
        private let onStep: @Sendable (ReconcileStep, String) async throws -> Void

        init(
            vms: [String: VMPresence] = [:], imageSize: Int64 = 1 << 30, permits: Int = .max,
            onStep: @escaping @Sendable (ReconcileStep, String) async throws -> Void = { _, _ in }
        ) {
            self.vms = vms
            self.imageSize = imageSize
            self.permits = permits
            self.onStep = onStep
        }

        func isRunning(_ id: UUID) -> Bool { vms[id.uuidString] == .managed(.running) }
        func attemptCount(_ step: ReconcileStep, _ id: UUID) -> Int {
            attempts.count { $0.step == step && $0.id == id.uuidString }
        }

        func presenceIsComplete() -> Bool { true }
        func observedPresence() -> [String: VMPresence] { vms }
        func observedSizing() -> [String: VMSizing] { [:] }
        func observedNetworkSpecs() -> [String: [NetworkSpec]] { [:] }
        func adoptVM(_ item: ReconcileWorkItem) -> VMStatus { .running }
        func observedSandboxPresence() -> [String: SandboxPresence] { [:] }
        func adoptSandbox(_ item: ReconcileWorkItem) throws -> SandboxStatus {
            throw UnsupportedTestActuation.sandbox
        }
        func observedVolumePresence() -> [String: VolumePresence]? { volumes.mapValues { .managed($0) } }
        func observedSnapshotPresence() -> [String: SnapshotPresence]? { [:] }
        func observedEdgeNonces() -> [String: AppliedEdgeNonces] { [:] }
        func recordAppliedEdges(_ item: ReconcileWorkItem, _ nonces: AppliedEdgeNonces) {}
        func convergenceDidChange() {}

        func perform(_ step: ReconcileStep, item: ReconcileWorkItem) async throws {
            attempts.append((step, item.id))
            if item.kind == .volume {
                try await onStep(step, item.id)
                try performVolume(step, item: item)
                return
            }
            switch step {
            case .create:
                try await onStep(step, item.id)
                vms[item.id] = .managed(.created)
                // The domain's disk set comes from the VM spec.
                for volume in item.desired?.spec.volumes.values ?? [] {
                    setAttachment(volume.volumeID, vmId: item.id, deviceName: volume.deviceName)
                }
            case .boot:
                for volume in item.desired?.spec.volumes.values ?? [] {
                    guard let facts = volumes[volume.volumeID], facts.attachedVMId == item.id,
                        facts.sizeBytes == item.desired?.spec.diskBytes
                    else { throw ConvergenceError.sourceNotReady("root disk is not ready") }
                }
                guard permits > 0 else { throw ConvergenceError.sourceNotReady("no permit is free") }
                permits -= 1
                defer { permits += 1 }
                try await onStep(step, item.id)
                vms[item.id] = .managed(.running)
            default:
                try await onStep(step, item.id)
            }
        }

        private func performVolume(_ step: ReconcileStep, item: ReconcileWorkItem) throws {
            guard let desired = item.desiredVolume else { return }
            switch step {
            case .create:
                volumes[item.id] = ObservedVolumeFacts(
                    attachment: .file(path: "/volumes/\(item.id)", format: .qcow2), sizeBytes: imageSize,
                    ioLimits: VolumeIOLimits())
            case .attach:
                guard vms[desired.attachment.vmID] != nil else {
                    throw ConvergenceError.sourceNotReady("VM is not present on this agent yet")
                }
                setAttachment(item.id, vmId: desired.attachment.vmID, deviceName: desired.attachment.deviceName)
            case .resize:
                guard let current = volumes[item.id] else { return }
                volumes[item.id] = ObservedVolumeFacts(
                    attachment: current.attachment, sizeBytes: desired.sizeBytes,
                    attachedVMId: current.attachedVMId, deviceName: current.deviceName, ioLimits: current.ioLimits)
            default: break
            }
        }

        private func setAttachment(_ id: String, vmId: String, deviceName: String) {
            guard let current = volumes[id] else { return }
            volumes[id] = ObservedVolumeFacts(
                attachment: current.attachment, sizeBytes: current.sizeBytes,
                attachedVMId: vmId, deviceName: deviceName, ioLimits: current.ioLimits)
        }
    }

    private static func reconciler(_ host: Host) -> Reconciler {
        Reconciler(
            actuator: host, queue: SerialTaskQueue(), logger: Logger(label: "test"), metadataStore: MetadataStore())
    }

    private static func desiredVM(_ id: UUID, diskBytes: Int64 = 0, volumes: [VolumeSpec] = []) -> DesiredVMState {
        DesiredVMState(
            vmId: id, hypervisorType: .qemu,
            spec: VMSpec(
                cpus: 1, memoryBytes: 1 << 30, diskBytes: diskBytes, boot: .disk(firmware: nil), volumes: volumes),
            desiredStatus: .running, generation: 1)
    }

    private static func eventually(
        timeout: Duration = .seconds(60), _ condition: @Sendable () async -> Bool
    ) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if await condition() { return true }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return await condition()
    }

    /// The create measured at 43 seconds on real hardware. The volume waits for
    /// the VM, then the VM waits for the volume to reach its admitted size.
    @Test("A VM on a volume smaller than its admitted size boots from one sync")
    func imageBackedCreateConvergesFromOneSync() async {
        let vm = UUID()
        let volume = UUID()
        let size: Int64 = 10 << 30
        let host = Host()
        let reconciler = Self.reconciler(host)

        await reconciler.apply(
            DesiredStateMessage(
                vms: [
                    Self.desiredVM(
                        vm, diskBytes: size,
                        volumes: [VolumeSpec(volumeId: volume, deviceName: .disk(0), readonly: false, bootOrder: 0)])
                ],
                volumes: [
                    DesiredVolumeState(
                        volumeId: volume, desiredStatus: .present, generation: 1, sizeBytes: size, format: "qcow2",
                        attachment: DesiredVolumeAttachment(vmId: vm, deviceName: .disk(0)))
                ]))

        #expect(await Self.eventually { await host.isRunning(vm) })
        #expect(await Self.eventually { await reconciler.observedGeneration(for: vm.uuidString) == 1 })
        #expect(await reconciler.observedGeneration(for: volume.uuidString, kind: .volume) == 1)
        // The retry plans what is left to do. Neither workload is built twice.
        #expect(await host.attemptCount(.create, vm) == 1)
        #expect(await host.attemptCount(.create, volume) == 1)
    }

    /// The shape of the sandbox restore cap: more work than permits, where the
    /// excess is refused as a dependency wait.
    @Test("Work refused a permit runs when a holder finishes")
    func permitWaitersRunWhenAHolderFinishes() async {
        let ids = (0..<5).map { _ in UUID() }
        let host = Host(
            vms: Dictionary(uniqueKeysWithValues: ids.map { ($0.uuidString, .managed(.shutdown)) }), permits: 2,
            onStep: { _, _ in try await Task.sleep(for: .milliseconds(20)) })
        let reconciler = Self.reconciler(host)

        await reconciler.apply(DesiredStateMessage(vms: ids.map { Self.desiredVM($0) }))

        for id in ids {
            #expect(await Self.eventually { await host.isRunning(id) })
        }
    }

    @Test("Work refused a permit runs when the holder fails")
    func permitWaitersRunWhenTheHolderFails() async {
        let holder = UUID()
        let waiter = UUID()
        let refused = AsyncGate()
        let host = Host(
            vms: [holder.uuidString: .managed(.shutdown), waiter.uuidString: .managed(.shutdown)], permits: 1,
            onStep: { _, id in
                guard id == holder.uuidString else { return }
                await refused.wait()
                throw ConvergenceError.unsupported("this guest never boots")
            })
        let reconciler = Self.reconciler(host)

        await reconciler.apply(DesiredStateMessage(vms: [Self.desiredVM(holder)]))
        #expect(await Self.eventually { await host.attemptCount(.boot, holder) == 1 })
        await reconciler.apply(DesiredStateMessage(vms: [Self.desiredVM(holder), Self.desiredVM(waiter)]))
        #expect(await Self.eventually { await host.attemptCount(.boot, waiter) == 1 })
        #expect(await !host.isRunning(waiter))
        await refused.open()

        #expect(await Self.eventually { await host.isRunning(waiter) })
    }

    /// The dependency lands after the check that missed it but before the wait
    /// is recorded, so nothing converges afterwards to trigger a retry.
    @Test("A dependency that lands during the failing pass is not missed")
    func dependencyLandingMidPassIsNotMissed() async {
        let dependency = UUID()
        let waiter = UUID()
        let checked = AsyncGate()
        let landed = AsyncGate()
        let host = Host(
            vms: [dependency.uuidString: .managed(.shutdown), waiter.uuidString: .managed(.shutdown)],
            onStep: { _, id in
                if id == dependency.uuidString {
                    await checked.wait()
                } else if await !landed.isOpen {
                    await checked.open()
                    await landed.wait()
                    throw ConvergenceError.sourceNotReady("dependency was not here when checked")
                }
            })
        let reconciler = Self.reconciler(host)

        await reconciler.apply(DesiredStateMessage(vms: [Self.desiredVM(dependency), Self.desiredVM(waiter)]))
        #expect(await Self.eventually { await reconciler.observedGeneration(for: dependency.uuidString) == 1 })
        await landed.open()

        #expect(await Self.eventually { await host.isRunning(waiter) })
    }

    @Test("A wait nothing here can satisfy is not retried in a loop")
    func unsatisfiableWaitsDoNotSpin() async {
        let stuck = [UUID(), UUID()]
        let healthy = UUID()
        let host = Host(onStep: { step, id in
            if step == .boot, id != healthy.uuidString {
                throw ConvergenceError.sourceNotReady("another host has not realized the switch")
            }
        })
        let reconciler = Self.reconciler(host)

        await reconciler.apply(DesiredStateMessage(vms: (stuck + [healthy]).map { Self.desiredVM($0) }))
        #expect(await Self.eventually { await host.isRunning(healthy) })
        // A loop would never go quiet.
        #expect(
            await Self.eventually {
                let attempts = await host.attempts.count
                try? await Task.sleep(for: .milliseconds(200))
                return await host.attempts.count == attempts
            })

        // One pass each from the sync, plus at most one for each of the three
        // changes on this host: two stuck VMs created and one VM converging.
        for id in stuck {
            #expect(await host.attemptCount(.boot, id) <= 4)
            #expect(await reconciler.lastError(for: id.uuidString) == nil)
        }
    }

    @Test("Retrying a wait leaves blocked work to the next sync")
    func retryTouchesOnlyWaitingWork() async {
        let blocked = UUID()
        let waiter = UUID()
        let holder = UUID()
        let release = AsyncGate()
        let host = Host(
            vms: Dictionary(
                uniqueKeysWithValues: [blocked, waiter, holder].map { ($0.uuidString, .managed(.shutdown)) }),
            onStep: { _, id in
                if id == blocked.uuidString { throw ConvergenceError.blocked("not enough memory") }
                if id == holder.uuidString { await release.wait() }
                if id == waiter.uuidString, await !release.isOpen {
                    throw ConvergenceError.sourceNotReady("holder has not finished")
                }
            })
        let reconciler = Self.reconciler(host)

        await reconciler.apply(DesiredStateMessage(vms: [blocked, waiter, holder].map { Self.desiredVM($0) }))
        #expect(await Self.eventually { await reconciler.lastError(for: blocked.uuidString) != nil })
        #expect(await Self.eventually { await host.attemptCount(.boot, waiter) >= 1 })
        await release.open()

        #expect(await Self.eventually { await host.isRunning(waiter) })
        #expect(await host.attemptCount(.boot, blocked) == 1)
    }
}

/// Holds callers until opened, and stays open.
private actor AsyncGate {
    private(set) var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        guard !isOpen else { return }
        await withCheckedContinuation { waiters.append($0) }
    }

    func open() {
        isOpen = true
        for waiter in waiters { waiter.resume() }
        waiters = []
    }
}
