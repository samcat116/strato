import Foundation
import Testing

@testable import StratoShared

/// The wire shape of snapshot artifacts as desired state (ADR 0001 stage 8,
/// STR-150).
///
/// The tests that matter most here are the two absence tests. Both new lists
/// are `Optional` rather than `[]`-defaulted, and that difference is the whole
/// safety property: nil means "the sender has no opinion", never "delete every
/// checkpoint on this host". Read wrong, silence here destroys a point in time
/// nothing can recreate, so each direction is pinned separately.
@Suite("Snapshot artifacts on the wire (STR-150)")
struct SnapshotReconciliationTests {

    @Test("A desired entry survives the envelope with its capture strategy")
    func desiredEntryRoundTrips() throws {
        let entry = DesiredSnapshotState(
            snapshotId: Fixtures.uuidA,
            kind: .sandboxSnapshot,
            parentId: Fixtures.uuidB,
            desiredStatus: .present,
            generation: 7,
            capture: DesiredSnapshotCapture(sandboxMode: .stop),
            export: DesiredSnapshotExport(uploads: [
                SandboxSnapshotArtifactUploadTarget(kind: .memory, uploadURL: "/api/…/memory")
            ]))

        let decoded = try throughProtobuf(entry)
        #expect(decoded._jsonSnapshotId == Fixtures.uuidA)
        #expect(decoded._jsonKind == .sandboxSnapshot)
        #expect(decoded._jsonParentId == Fixtures.uuidB)
        #expect(decoded._jsonGeneration == 7)
        #expect(decoded._jsonCapture?._jsonSandboxMode == .stop)
        #expect(decoded._jsonExport?._jsonUploads.count == 1)
        #expect(decoded._jsonVolumeStorage == nil)
    }

    @Test("A volume snapshot carries its Ceph backend without a parent volume entry")
    func volumeSnapshotStorageRoundTrips() throws {
        let storage = DesiredVolumeStorage.ceph(
            CephVolumeStorage(
                clusterId: Fixtures.uuidA,
                fsid: "11111111-2222-4333-8444-555555555555",
                pool: "volumes",
                namespace: "project-a",
                clientName: "client.strato-project-a",
                monEndpoints: ["v2:mon.example:3300"],
                credentialId: Fixtures.uuidB,
                keyring: "[client.strato-project-a]\nkey = secret",
                messengerMode: .secure))
        let entry = DesiredSnapshotState(
            snapshotId: UUID(), kind: .volumeSnapshot, parentId: UUID(),
            desiredStatus: .absent, generation: 8, volumeStorage: storage)

        #expect(try throughProtobuf(entry)._jsonVolumeStorage == storage)
    }

    /// The strict decode is deliberate and shared with `DesiredVMStatus`: an
    /// unknown value must fail rather than route an artifact to the wrong
    /// backend, where a delete would find nothing and quietly succeed.
    @Test("An unknown artifact kind fails to decode rather than defaulting")
    func unknownKindThrows() {
        #expect(throws: DecodingError.self) {
            try decodeJSON([SnapshotArtifactKind].self, from: #"["RBDSnapshot"]"#)
        }
    }

    @Test("An unknown desired status fails to decode rather than defaulting")
    func unknownDesiredStatusThrows() {
        #expect(throws: DecodingError.self) {
            try decodeJSON([DesiredSnapshotStatus].self, from: #"["Archived"]"#)
        }
    }

    @Test("The current desired schema requires an authoritative snapshot list")
    func desiredSnapshotsAreRequired() throws {
        var missing = DesiredStateMessage(syncId: "s", vms: [])
        missing.clearSnapshots()
        #expect(throws: AgentProtocolDecodeError.self) { try throughEnvelope(missing) }

        let empty = DesiredStateMessage(syncId: "s", vms: [], snapshots: [])
        #expect(try throughProtobuf(empty)._jsonSnapshots.isEmpty)
    }

    /// Unlike desired state, a current observation may omit snapshots when the
    /// local artifact store cannot be enumerated. Nil means unknown; `[]` is an
    /// authoritative empty inventory that can confirm deletion.
    @Test("An unavailable observed snapshot inventory remains semantically optional")
    func observedSnapshotsAbsenceIsNotEmptiness() throws {
        let unavailable = ObservedStateReport(agentId: "a", vms: [], resources: Fixtures.resources)
        #expect(try throughEnvelope(unavailable)._jsonSnapshots == nil)

        let empty = ObservedStateReport(
            agentId: "a", vms: [], resources: Fixtures.resources, snapshots: [])
        #expect(try throughProtobuf(empty)._jsonSnapshots?.isEmpty == true)
    }

    /// Every captured fact is optional, and absence means "unknown" rather than
    /// "zero" at every consumer: a footprint the agent could not measure must
    /// not silently become a free one in quota accounting.
    @Test("Observed facts round-trip and tolerate a sparse capture")
    func observedFactsRoundTrip() throws {
        let full = ObservedSnapshotState(
            snapshotId: Fixtures.uuidA,
            kind: .vmCheckpoint,
            parentId: Fixtures.uuidB,
            present: true,
            exported: false,
            facts: ObservedSnapshotFacts(
                sizeBytes: 2_147_483_648,
                architecture: .x86_64,
                qemuVersion: "9.1.0"),
            observedGeneration: 3)
        let decoded = try throughProtobuf(full)
        #expect(decoded._jsonFacts?._jsonSizeBytes == 2_147_483_648)
        #expect(decoded._jsonFacts?._jsonQemuVersion == "9.1.0")

        // A QEMU build that reported no size for the tag it just wrote leaves
        // the field nil — the checkpoint is still valid.
        let sizeless = ObservedSnapshotState(
            snapshotId: Fixtures.uuidA,
            kind: .vmCheckpoint,
            parentId: Fixtures.uuidB,
            present: true,
            facts: ObservedSnapshotFacts(),
            observedGeneration: 3)
        let decodedSizeless = try throughProtobuf(sizeless)
        #expect(decodedSizeless._jsonFacts?._jsonSizeBytes == nil)
        #expect(decodedSizeless._jsonFacts?._jsonQemuVersion == nil)
    }

    /// `SnapshotArtifactKind` and `WorkloadKind` are in bijection, and both
    /// halves are load-bearing: the reconciler namespaces generations by
    /// workload kind, and the control plane keys a claim on it.
    @Test("Artifact kinds map both ways to workload kinds")
    func kindBijection() {
        for kind in SnapshotArtifactKind.knownCases {
            #expect(SnapshotArtifactKind(kind.workloadKind) == kind)
            #expect(kind.workloadKind.isSnapshotArtifact)
        }
        for kind in [WorkloadKind.vm, .sandbox, .volume] {
            #expect(SnapshotArtifactKind(kind) == nil)
            #expect(!kind.isSnapshotArtifact)
        }
    }

    /// A parent's kind decides which lane a capture holds, which is what keeps
    /// it from interleaving with that parent's own convergence.
    @Test("Each artifact family names its parent's workload kind")
    func parentKinds() {
        #expect(SnapshotArtifactKind.volumeSnapshot.parentKind == .volume)
        #expect(SnapshotArtifactKind.vmCheckpoint.parentKind == .vm)
        #expect(SnapshotArtifactKind.sandboxSnapshot.parentKind == .sandbox)
    }

}
