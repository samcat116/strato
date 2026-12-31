import Foundation
import Logging
import StratoShared
import Testing

@testable import StratoAgentCore

/// The parts of a live migration (STR-13) that are only data: the journal, the
/// messages, the freeze, the port options and the CPU comparison.
@Suite("Live migration state")
struct LiveMigrationStateTests {
    private static let logger = Logger(label: "test.live-migration-state")

    private func withDirectory(_ body: (String) throws -> Void) throws {
        let directory = NSTemporaryDirectory() + "lm-state-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: directory) }
        try body(directory)
    }

    // MARK: - Journal

    @Test("The journal gives back what was written, readable by the agent alone")
    func journalRoundTrip() throws {
        try withDirectory { directory in
            let path = directory + "/" + LiveMigrationJournal.fileName
            let journal = LiveMigrationJournal(path: path, logger: Self.logger)
            var record = LiveMigrationRecord(
                id: UUID(), vmId: UUID().uuidString, role: .source, peerSPIFFEID: "spiffe://strato.local/agent/b",
                peerEndpoint: "10.0.0.2:16510", volumeIds: ["v"])
            record.phase = .handedOver
            record.downtimeMs = 22
            try journal.save([record])
            guard case .loaded(let records) = journal.load() else {
                Issue.record("the journal did not load")
                return
            }
            #expect(records == [record])
            let mode = try FileManager.default.attributesOfItem(atPath: path)[.posixPermissions] as? Int
            #expect(mode == 0o600)
        }
    }

    @Test("A missing journal means no migrations; a damaged one means nobody knows")
    func journalLoadOutcomes() throws {
        try withDirectory { directory in
            let path = directory + "/" + LiveMigrationJournal.fileName
            let journal = LiveMigrationJournal(path: path, logger: Self.logger)
            guard case .loaded(let none) = journal.load(), none.isEmpty else {
                Issue.record("a missing journal is an empty one")
                return
            }
            for damaged in ["", "{", #"{"version":1,"migrations":[{"phase":"teleported"}]}"#] {
                try Data(damaged.utf8).write(to: URL(fileURLWithPath: path))
                guard case .unreadable = journal.load() else {
                    Issue.record("\(damaged) must not read as empty")
                    return
                }
            }
        }
    }

    @Test("A desired entry without a usable role or identity makes no record")
    func recordFromDesired() {
        let vm = UUID()
        let good = DesiredVMMigration.source(
            migrationId: UUID(), vmId: vm, directive: .run, peerSPIFFEID: "spiffe://a/b", peerEndpoint: nil)
        #expect(LiveMigrationRecord(good, volumeIds: [])?.vmId == vm.uuidString)
        #expect(LiveMigrationRecord(good, volumeIds: [])?.peerEndpoint == nil)
        var bad = good
        bad.role = .unspecified
        #expect(LiveMigrationRecord(bad, volumeIds: []) == nil)
        bad = good
        bad.vmID = "not-a-uuid"
        #expect(LiveMigrationRecord(bad, volumeIds: []) == nil)
    }

    // MARK: - Messages

    @Test("An agent that speaks another version is refused before its message is read")
    func messageVersion() throws {
        let id = UUID()
        let data = try LiveMigrationEnvelope(.status(migrationId: id)).encoded()
        guard case .status(let decoded) = try LiveMigrationEnvelope.decode(data) else {
            Issue.record("wrong message")
            return
        }
        #expect(decoded == id)
        #expect(throws: LiveMigrationError.unsupportedPeerVersion(2)) {
            try LiveMigrationEnvelope.decode(Data(#"{"version":2,"message":{"somethingNew":{}}}"#.utf8))
        }
    }

    // MARK: - CPU

    @Test("Only features a guest could use count as missing")
    func cpuFeatures() {
        let intel = HostCPUFeatures.parse(
            cpuinfo:
                "processor\t: 0\nmodel name\t: X\nflags\t\t: sse4_2 avx2 avx512f ept ida\n\nprocessor\t: 1\nflags\t: x")
        #expect(intel == ["sse4_2", "avx2", "avx512f", "ept", "ida"])
        #expect(HostCPUFeatures.parse(cpuinfo: "Features\t: fp asimd") == ["fp", "asimd"])
        #expect(HostCPUFeatures.missing(from: ["sse4_2", "avx2"], neededBy: Array(intel)) == ["avx512f"])
        #expect(HostCPUFeatures.missing(from: intel, neededBy: ["sse4_2"]).isEmpty)
    }

    // MARK: - OVN port options

    @Test("A port is offered to both chassis, then only to the target, then to anyone")
    func portHandoff() {
        let original = ["mcast_flood": "true"]
        let both = LogicalPortHandoff.begin(original, from: "a", to: "b")
        #expect(both == ["mcast_flood": "true", "requested-chassis": "a,b", "activation-strategy": "rarp"])
        let moved = LogicalPortHandoff.complete(both, on: "b")
        #expect(moved == ["mcast_flood": "true", "requested-chassis": "b"])
        #expect(LogicalPortHandoff.clear(moved, for: "b", as: .target) == original)
        #expect(LogicalPortHandoff.clear(both, for: "a", as: .source) == original)
        #expect(LogicalPortHandoff.clear(both, for: "b", as: .target) == original)
    }

    @Test("A chassis does not clear a later migration's hold on the port")
    func portHandoffForeign() {
        let later = LogicalPortHandoff.begin([:], from: "bb", to: "c")
        #expect(LogicalPortHandoff.clear(later, for: "b", as: .target) == later)
        // "bb" received the guest earlier, and is late to clean up after that.
        #expect(LogicalPortHandoff.clear(later, for: "bb", as: .target) == later)
        #expect(LogicalPortHandoff.clear([:], for: "b", as: .target).isEmpty)
    }

    // MARK: - Freeze

    private actor Recorder: ReconcileActuator {
        let vms: [String: VMPresence]
        let volumes: [String: VolumePresence]
        let freeze: LiveMigrationFreeze
        private(set) var performed: [String] = []

        init(vms: [String: VMPresence], volumes: [String: VolumePresence], freeze: LiveMigrationFreeze) {
            self.vms = vms
            self.volumes = volumes
            self.freeze = freeze
        }
        func liveMigrationFreeze() -> LiveMigrationFreeze { freeze }
        func presenceIsComplete() -> Bool { true }
        func observedPresence() -> [String: VMPresence] { vms }
        func observedSizing() -> [String: VMSizing] { [:] }
        func observedNetworkSpecs() -> [String: [NetworkSpec]] { [:] }
        func adoptVM(_ item: ReconcileWorkItem) throws -> VMStatus {
            performed.append(item.id)
            return .running
        }
        func observedSandboxPresence() -> [String: SandboxPresence] { [:] }
        func adoptSandbox(_ item: ReconcileWorkItem) throws -> SandboxStatus { .running }
        func observedVolumePresence() -> [String: VolumePresence]? { volumes }
        func observedSnapshotPresence() -> [String: SnapshotPresence]? { [:] }
        func observedEdgeNonces() -> [String: AppliedEdgeNonces] { [:] }
        func recordAppliedEdges(_ item: ReconcileWorkItem, _ nonces: AppliedEdgeNonces) {}
        func perform(_ step: ReconcileStep, item: ReconcileWorkItem) throws { performed.append(item.id) }
        func convergenceDidChange() {}
    }

    @Test("Reconciliation leaves a migrating VM and its volumes alone, whatever the sync says, and nothing else")
    func freeze() async throws {
        let (moving, other) = (UUID(), UUID())
        let (movingVolume, otherVolume) = (UUID(), UUID())
        let facts = ObservedVolumeFacts(
            attachment: .file(path: "/v", format: .qcow2), sizeBytes: 1, attachedVMId: nil, deviceName: nil,
            ioLimits: VolumeIOLimits())
        let actuator = Recorder(
            // Paused on the source, as after a hand-over.
            vms: [moving.uuidString: .managed(.paused), other.uuidString: .managed(.paused)],
            volumes: [movingVolume.uuidString: .managed(facts), otherVolume.uuidString: .managed(facts)],
            freeze: LiveMigrationFreeze(vmIds: [moving.uuidString], volumeIds: [movingVolume.uuidString]))
        let reconciler = Reconciler(
            actuator: actuator, queue: SerialTaskQueue(), logger: Self.logger, metadataStore: MetadataStore())
        func vm(_ id: UUID) -> DesiredVMState {
            DesiredVMState(
                vmId: id, hypervisorType: .qemu,
                spec: VMSpec(cpus: 1, memoryBytes: 1 << 30, boot: .disk(firmware: nil)), desiredStatus: .running,
                generation: 5)
        }
        func gone(_ id: UUID) -> DesiredVolumeState {
            DesiredVolumeState(volumeId: id, desiredStatus: .absent, generation: 9, sizeBytes: 1, format: "qcow2")
        }
        await reconciler.apply(
            DesiredStateMessage(
                vms: [vm(moving), vm(other)], tombstones: [], volumes: [gone(movingVolume), gone(otherVolume)]))
        let deadline = ContinuousClock.now + .seconds(60)
        while await Set(actuator.performed).count < 2, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(await Set(actuator.performed) == [other.uuidString, otherVolume.uuidString])
    }
}
