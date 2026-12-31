import Foundation
import Logging
import StratoAgentCore
import StratoShared
import Testing

@testable import StratoAgentRuntime

/// The edge record across the real manifest boundary (STR-366).
///
/// `EdgeNonceReconciliationTests` pins the reconciler's half against a modeled
/// durable store. These pin the agent's half: what actually reaches
/// `vm-manifest.json`, what a restarted agent reads back, and what a failed
/// write leaves behind.
@Suite("Edge acknowledgement through the workload manifest")
struct EdgeAcknowledgementTests {
    private static let snapshotID = UUID()

    private struct Host {
        let root: String
        var manifestPath: String { root + "/vms/vm-manifest.json" }
        var store: VMManifestStore { VMManifestStore(path: manifestPath, logger: Logger(label: "test")) }

        func entry(_ id: String) -> VMManifestEntry? {
            guard case .loaded(let entries, _) = store.load() else { return nil }
            return entries[id]
        }

        /// Make the next manifest write fail the way a full or read-only state
        /// volume would: the atomic replace cannot land, and the previous file
        /// is what a restart finds. Returns a closure that undoes it.
        func breakManifestWrites() throws -> () throws -> Void {
            let previous = try Data(contentsOf: URL(fileURLWithPath: manifestPath))
            try FileManager.default.removeItem(atPath: manifestPath)
            try FileManager.default.createDirectory(
                atPath: manifestPath + "/blocker", withIntermediateDirectories: true)
            return {
                try FileManager.default.removeItem(atPath: manifestPath)
                try previous.write(to: URL(fileURLWithPath: manifestPath))
            }
        }
    }

    private static func withHost(_ body: (Host) async throws -> Void) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).path
        defer { try? FileManager.default.removeItem(atPath: root) }
        try FileManager.default.createDirectory(atPath: root + "/vms", withIntermediateDirectories: true)
        try await body(Host(root: root))
    }

    private static func withAgent(_ host: Host, _ body: (Agent) async throws -> Void) async throws {
        let agent = Agent(
            agentID: "edge-acknowledgement", webSocketURL: "ws://127.0.0.1:8080/agent",
            configuration: runtimeTestConfiguration(
                path: host.root + "/vms", volumeStoragePath: host.root + "/volumes",
                simulation: SimulationConfig(enabled: true, diskGB: 100)),
            logger: Logger(label: "edge-acknowledgement-test"))
        await agent.loadManifestForEdgeTest()
        do {
            try await body(agent)
        } catch {
            try await agent.closeEdgeTest()
            throw error
        }
        try await agent.closeEdgeTest()
    }

    private static func desired(_ vmId: UUID, reboot: Int64? = nil, restore: Int64? = nil) -> DesiredVMState {
        DesiredVMState(
            vmId: vmId, hypervisorType: .qemu,
            spec: VMSpec(cpus: 1, memoryBytes: 1 << 30, boot: .disk(firmware: nil)),
            desiredStatus: .running, generation: 2, rebootGeneration: reboot,
            restore: restore.map { DesiredRestore(generation: $0, snapshotId: snapshotID) })
    }

    private static func item(_ entry: DesiredVMState, steps: [ReconcileStep], final: AppliedEdgeNonces)
        -> ReconcileWorkItem
    {
        ReconcileWorkItem(
            kind: .vm, id: entry.vmID, generation: entry.generation, steps: steps, target: .vm(entry),
            appliedEdges: final)
    }

    /// Seed a host whose manifest already holds `applied` for one VM, and make
    /// that VM managed by the agent under test.
    private static func seed(_ host: Host, _ id: String, applied: AppliedEdgeNonces) {
        let entry = VMManifestEntry(
            hypervisorType: .qemu, spec: VMSpec(cpus: 1, memoryBytes: 1 << 30, boot: .disk(firmware: nil)),
            appliedEdges: applied)
        #expect(host.store.save([id: entry]))
    }

    @Test("an acknowledgement planned before a restore advances only the newer edge on disk")
    func staleAcknowledgementPreservesRestore() async throws {
        try await Self.withHost { host in
            let vmId = UUID()
            let id = vmId.uuidString
            Self.seed(host, id, applied: AppliedEdgeNonces(reboot: 1, restore: 2))
            try await Self.withAgent(host) { agent in
                await agent.manageForEdgeTest(id)
                let planned = AppliedEdgeNonces(reboot: 2, restore: 1)
                let work = Self.item(Self.desired(vmId, reboot: 2), steps: [], final: planned)
                await agent.recordAppliedEdges(work, planned)
                #expect(host.entry(id)?.appliedEdges == AppliedEdgeNonces(reboot: 2, restore: 2))
            }
        }
    }

    @Test("the intent reaches disk before the edge, and its acknowledgement settles it")
    func intentThenAcknowledgement() async throws {
        try await Self.withHost { host in
            let vmId = UUID()
            let id = vmId.uuidString
            Self.seed(host, id, applied: AppliedEdgeNonces(reboot: 1))
            try await Self.withAgent(host) { agent in
                await agent.manageForEdgeTest(id)
                let work = Self.item(
                    Self.desired(vmId, reboot: 2), steps: [.reboot], final: AppliedEdgeNonces(reboot: 2))

                #expect(await agent.recordEdgeIntent(work, AppliedEdgeNonces(reboot: 2)))
                #expect(host.entry(id)?.pendingEdges == AppliedEdgeNonces(reboot: 2))
                #expect(host.entry(id)?.appliedEdges == AppliedEdgeNonces(reboot: 1))

                await agent.recordAppliedEdges(work, AppliedEdgeNonces(reboot: 2))
                #expect(host.entry(id)?.pendingEdges == nil)
                #expect(host.entry(id)?.appliedEdges == AppliedEdgeNonces(reboot: 2))
            }
        }
    }

    @Test(
        "an acknowledgement that never reached disk is not replayed after a restart",
        arguments: [false, true])
    func failedAcknowledgementSurvivesRestart(restore: Bool) async throws {
        try await Self.withHost { host in
            let vmId = UUID()
            let id = vmId.uuidString
            Self.seed(host, id, applied: AppliedEdgeNonces(reboot: 1, restore: 1))
            let entry = restore ? Self.desired(vmId, reboot: 1, restore: 2) : Self.desired(vmId, reboot: 2, restore: 1)
            let after = restore ? AppliedEdgeNonces(reboot: 1, restore: 2) : AppliedEdgeNonces(reboot: 2, restore: 1)
            let edge: ReconcileStep = restore ? .restore : .reboot

            try await Self.withAgent(host) { agent in
                await agent.manageForEdgeTest(id)
                let work = Self.item(entry, steps: [edge], final: after)
                #expect(await agent.recordEdgeIntent(work, after))
                // The edge runs here. Then the write acknowledging it fails.
                let repair = try host.breakManifestWrites()
                await agent.recordAppliedEdges(work, after)
                #expect(await agent.manifestWriteIsPending())
                #expect(await agent.observedEdgeNonces()[id] == after)
                // The agent dies before the heartbeat retry: disk keeps what the
                // failed atomic replace left, the intent included.
                try repair()
            }

            #expect(host.entry(id)?.appliedEdges == AppliedEdgeNonces(reboot: 1, restore: 1))
            try await Self.withAgent(host) { restarted in
                let record = await restarted.observedEdgeNonces()
                #expect(record[id] == after)
                let plan = Reconciler.plan(
                    desired: [entry], present: [id: .managed(.running)], lastApplied: [:], appliedEdges: record)
                #expect(plan.items.allSatisfy { !$0.steps.contains(edge) })
            }
        }
    }

    @Test("a heartbeat retry makes the acknowledgement durable without another edge")
    func retriedAcknowledgement() async throws {
        try await Self.withHost { host in
            let vmId = UUID()
            let id = vmId.uuidString
            Self.seed(host, id, applied: AppliedEdgeNonces(reboot: 1))
            try await Self.withAgent(host) { agent in
                await agent.manageForEdgeTest(id)
                let work = Self.item(
                    Self.desired(vmId, reboot: 2), steps: [.reboot], final: AppliedEdgeNonces(reboot: 2))
                #expect(await agent.recordEdgeIntent(work, AppliedEdgeNonces(reboot: 2)))
                let repair = try host.breakManifestWrites()
                await agent.recordAppliedEdges(work, AppliedEdgeNonces(reboot: 2))
                try repair()

                // What the heartbeat does while a write is outstanding.
                #expect(await agent.persistManifest())
                #expect(host.entry(id)?.appliedEdges == AppliedEdgeNonces(reboot: 2))
                #expect(host.entry(id)?.pendingEdges == nil)
            }
            try await Self.withAgent(host) { restarted in
                let record = await restarted.observedEdgeNonces()
                let plan = Reconciler.plan(
                    desired: [Self.desired(vmId, reboot: 2)], present: [id: .managed(.running)], lastApplied: [:],
                    appliedEdges: record)
                #expect(plan.items.allSatisfy { !$0.steps.contains(.reboot) })
            }
        }
    }

    @Test("an intent that cannot be written refuses the edge and is not persisted later")
    func undurableIntent() async throws {
        try await Self.withHost { host in
            let vmId = UUID()
            let id = vmId.uuidString
            Self.seed(host, id, applied: AppliedEdgeNonces(reboot: 1))
            try await Self.withAgent(host) { agent in
                await agent.manageForEdgeTest(id)
                let work = Self.item(
                    Self.desired(vmId, reboot: 2), steps: [.reboot], final: AppliedEdgeNonces(reboot: 2))
                let repair = try host.breakManifestWrites()
                #expect(await agent.recordEdgeIntent(work, AppliedEdgeNonces(reboot: 2)) == false)
                try repair()

                // The heartbeat's retry must not write an intent for an edge
                // that never ran, or a restart would swallow the reboot.
                #expect(await agent.persistManifest())
                #expect(host.entry(id)?.pendingEdges == nil)
                #expect(host.entry(id)?.appliedEdges == AppliedEdgeNonces(reboot: 1))
            }
        }
    }

    @Test("recovering an intent takes the later nonce per edge and keeps a missing record missing")
    func recoveringEdgeIntent() {
        let spec = VMSpec(cpus: 1, memoryBytes: 1 << 30, boot: .disk(firmware: nil))
        var entry = VMManifestEntry(hypervisorType: .qemu, spec: spec, appliedEdges: AppliedEdgeNonces(reboot: 5))
        #expect(entry.recoveringEdgeIntent() == nil)

        entry.pendingEdges = AppliedEdgeNonces(reboot: 3, restore: 2)
        let recovered = entry.recoveringEdgeIntent()
        #expect(recovered?.appliedEdges == AppliedEdgeNonces(reboot: 5, restore: 2))
        #expect(recovered?.pendingEdges == nil)

        var unrecorded = VMManifestEntry(hypervisorType: .qemu, spec: spec)
        unrecorded.pendingEdges = AppliedEdgeNonces(reboot: 3)
        #expect(unrecorded.recoveringEdgeIntent()?.appliedEdges == nil)
    }
}

extension Agent {
    fileprivate func loadManifestForEdgeTest() async {
        for type in HypervisorType.knownCases {
            hypervisorServices[type] = MockHypervisorService(logger: logger, hypervisorType: type)
        }
        await applyManifestLoad(manifestStore.load())
    }

    /// Promote a recovered entry to managed, as adoption would.
    fileprivate func manageForEdgeTest(_ id: String) {
        guard let entry = orphanedVMs.removeValue(forKey: id) else {
            Issue.record("seeded VM \(id) was not recovered from the manifest")
            return
        }
        managedVMs[id] = entry
    }

    fileprivate func manifestWriteIsPending() -> Bool { manifestPersistFailed }

    fileprivate func closeEdgeTest() async throws { try await eventLoopGroup.shutdownGracefully() }
}
