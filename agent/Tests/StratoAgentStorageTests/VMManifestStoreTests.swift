import Foundation
import Logging
import StratoShared
import Testing
import StratoAgentTestSupport

@testable import StratoAgentCore

/// Test-only readers for the load result. Deliberately not on the production
/// type: an `entries`-that-defaults-to-empty accessor is exactly the collapse
/// STR-138 removed, and callers must keep being made to handle `.unreadable`.
extension ManifestLoad {
    fileprivate var loadedEntries: [String: VMManifestEntry] {
        guard case .loaded(let entries, _) = self else { return [:] }
        return entries
    }

    fileprivate var loadedQuarantined: [String: QuarantinedManifestEntry] {
        guard case .loaded(_, let quarantined) = self else { return [:] }
        return quarantined
    }

    fileprivate var readFailure: ManifestReadFailure? {
        guard case .unreadable(let failure) = self else { return nil }
        return failure
    }

    fileprivate var isAbsent: Bool {
        if case .absent = self { return true }
        return false
    }
}

@Suite("VMManifestStore Tests")
struct VMManifestStoreTests {

    private func makeStore(dir: String) -> VMManifestStore {
        VMManifestStore(
            path: dir + "/vm-manifest.json",
            logger: Logger(label: "test")
        )
    }

    private func makeSpec(cpus: Int = 2, memoryBytes: Int64 = 2_147_483_648) -> VMSpec {
        VMSpec(cpus: cpus, memoryBytes: memoryBytes, boot: .disk(firmware: nil))
    }

    /// Rewrites the manifest on disk the way another build would have left it.
    private func editManifest(
        _ store: VMManifestStore, _ edit: (inout [String: [String: Any]]) -> Void
    ) throws {
        let url = URL(fileURLWithPath: store.path)
        var raw = try #require(
            JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: [String: Any]])
        edit(&raw)
        try JSONSerialization.data(withJSONObject: raw).write(to: url)
    }

    /// `StateFileCompatibilityTests` checks that no field of a full entry gets
    /// lost between a load and a save.
    @Test("Save and load round-trips entries with their hypervisor types")
    func roundTrip() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let store = makeStore(dir: dir)

        store.save([
            "vm-a": VMManifestEntry(
                hypervisorType: .qemu,
                spec: makeSpec(cpus: 2),
                realizedMemoryReservationBytes: 8_589_934_592,
                vsockCID: 7),
            "vm-b": VMManifestEntry(
                hypervisorType: .firecracker,
                spec: makeSpec(cpus: 4, memoryBytes: 1_073_741_824),
                firecrackerMMDSPolicyApplied: true,
                firecrackerMMDSInterfaces: ["eth0", "eth2"]),
        ])

        let loaded = store.load().loadedEntries
        #expect(loaded.count == 2)
        #expect(loaded["vm-a"]?.hypervisorType == .qemu)
        #expect(loaded["vm-a"]?.spec.cpus == 2)
        #expect(loaded["vm-a"]?.realizedMemoryReservationBytes == 8_589_934_592)
        // A restarted agent that forgot this would hand the CID to a new VM,
        // and the two would share a control channel (STR-72).
        #expect(loaded["vm-a"]?.vsockCID == 7)
        #expect(loaded["vm-b"]?.hypervisorType == .firecracker)
        #expect(loaded["vm-b"]?.spec.cpus == 4)
        #expect(loaded["vm-b"]?.spec.memoryBytes == 1_073_741_824)
        #expect(loaded["vm-b"]?.firecrackerMMDSPolicyApplied == true)
        #expect(loaded["vm-b"]?.firecrackerMMDSInterfaces == ["eth0", "eth2"])
        // Firecracker's vsock never touches the host namespace, so it takes no CID.
        #expect(loaded["vm-b"]?.vsockCID == nil)
    }

    /// Entries from before these fields existed are the normal state of a host
    /// being upgraded: routable, not quarantined.
    @Test("An entry written before its optional fields existed loads without them")
    func entriesWithoutLaterFieldsLoad() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let store = makeStore(dir: dir)
        let laterFields = [
            "vsockCID", "firecrackerMMDSPolicyApplied", "firecrackerMMDSInterfaces", "jailUID", "jailerUsed",
        ]

        store.save([
            "vm-a": VMManifestEntry(
                hypervisorType: .firecracker, spec: makeSpec(cpus: 2), vsockCID: 7,
                firecrackerMMDSPolicyApplied: true, firecrackerMMDSInterfaces: ["eth0"]),
            "sb-a": VMManifestEntry(
                sandboxSpec: SandboxSpec(image: "alpine:3", cpus: 2, memoryBytes: 2048),
                jailUID: 250_123, jailerUsed: true),
        ])
        var removed: Set<String> = []
        try editManifest(store) { raw in
            for id in raw.keys {
                for field in laterFields where raw[id]?.removeValue(forKey: field) != nil { removed.insert(field) }
            }
        }
        #expect(removed == Set(laterFields))

        let loaded = store.load().loadedEntries
        #expect(loaded.count == 2)
        let vm = try #require(loaded["vm-a"])
        #expect(vm.hypervisorType == .firecracker)
        #expect(vm.spec.cpus == 2)
        #expect(vm.vsockCID == nil)
        #expect(vm.firecrackerMMDSPolicyApplied == nil)
        #expect(vm.firecrackerMMDSInterfaces == nil)
        let sandbox = try #require(loaded["sb-a"])
        #expect(sandbox.kind == .sandbox)
        #expect(sandbox.jailUID == nil)
        #expect(sandbox.jailerUsed == nil)
    }

    /// A spec change must not cost a workload anything else its entry records:
    /// losing the CID would free it for a second guest (STR-72), and losing the
    /// applied edges would discard a reboot the user asked for (STR-151).
    @Test("Re-specing an entry keeps everything else it carries")
    func withSpecKeepsTheRest() {
        let vm = VMManifestEntry(
            hypervisorType: .firecracker, spec: makeSpec(cpus: 2),
            realizedMemoryReservationBytes: 8_589_934_592, vsockCID: 11,
            appliedEdges: AppliedEdgeNonces(reboot: 3, restore: 1),
            firecrackerMMDSPolicyApplied: true, firecrackerMMDSInterfaces: ["eth0"]
        ).with(spec: makeSpec(cpus: 8))
        #expect(vm.spec.cpus == 8)
        #expect(vm.kind == .vm)
        #expect(vm.hypervisorType == .firecracker)
        #expect(vm.realizedMemoryReservationBytes == 8_589_934_592)
        #expect(vm.vsockCID == 11)
        #expect(vm.appliedEdges == AppliedEdgeNonces(reboot: 3, restore: 1))
        #expect(vm.firecrackerMMDSPolicyApplied == true)
        #expect(vm.firecrackerMMDSInterfaces == ["eth0"])

        let sandbox = VMManifestEntry(
            sandboxSpec: SandboxSpec(image: "alpine:3", cpus: 2, memoryBytes: 2048), jailUID: 250_123
        ).with(spec: makeSpec(cpus: 4))
        #expect(sandbox.spec.cpus == 4)
        #expect(sandbox.kind == .sandbox)
        #expect(sandbox.hypervisorType == .firecracker)
        #expect(sandbox.sandboxSpec?.image == "alpine:3")
        #expect(sandbox.vsockCID == nil)
        #expect(sandbox.jailUID == 250_123)
    }

    @Test("Firecracker adoption preserves the MMDS policy realized before restart")
    func firecrackerAdoptionPreservesRealizedMMDSPolicy() {
        let interfaceId = UUID()
        let networkId = UUID()
        func network(metadataEnabled: Bool) -> NetworkSpec {
            NetworkSpec(
                interfaceId: interfaceId, deviceName: "net0", orderIndex: 0,
                network: "management", networkId: networkId,
                metadataEnabled: metadataEnabled)
        }
        let realized = makeSpec().withNetworks([network(metadataEnabled: true)])
        let desired = makeSpec(cpus: 8).withNetworks([network(metadataEnabled: false)])
        let entry = VMManifestEntry(
            hypervisorType: .firecracker, spec: realized,
            firecrackerMMDSPolicyApplied: true,
            firecrackerMMDSInterfaces: ["eth0"])

        let adopted = entry.recordingAdoption(of: desired)

        #expect(adopted.spec.cpus == 8)
        #expect(adopted.spec.networks.values.count == 1)
        #expect(adopted.spec.networks.values[0].metadataEnabled == true)
        #expect(adopted.firecrackerMMDSPolicyApplied == true)
        #expect(adopted.firecrackerMMDSInterfaces == ["eth0"])
    }

    @Test("QEMU adoption preserves the block policy realized before restart")
    func qemuAdoptionPreservesRealizedBlockPolicy() throws {
        let volumeId = UUID()
        let policy = AppliedBlockDevicePolicy(
            active: true, requestedMode: .direct,
            cacheMode: BlockDeviceCacheMode.none, ioMode: .ioUring,
            discard: true, nonRotational: true, queueCount: 4)
        let realized = makeSpec().withVolumes([
            VolumeSpec(
                volumeId: volumeId, deviceName: .disk(0),
                attachment: .file(path: "/volumes/root.qcow2", format: .qcow2),
                bootOrder: 0, blockMode: .direct, appliedBlockPolicy: policy)
        ])
        let desired = makeSpec(cpus: 4).withVolumes([
            VolumeSpec(
                volumeId: volumeId, deviceName: .disk(0), bootOrder: 0,
                blockMode: .direct)
        ])
        let entry = VMManifestEntry(hypervisorType: .qemu, spec: realized)

        let adopted = entry.recordingAdoption(of: desired)

        #expect(adopted.spec.cpus == 4)
        #expect(try #require(adopted.spec.volumes.values.first).appliedBlockPolicy == policy)
    }

    @Test("QEMU adoption leaves missing policy unknown, including interrupted hot attach")
    func qemuAdoptionPreservesUnknownPolicy() throws {
        let legacyVolumeId = UUID()
        let newVolumeId = UUID()
        let realized = makeSpec().withVolumes([
            VolumeSpec(
                volumeId: legacyVolumeId, deviceName: .disk(0),
                attachment: .file(path: "/volumes/root.qcow2", format: .qcow2),
                bootOrder: 0)
        ])
        let desired = makeSpec().withVolumes([
            VolumeSpec(
                volumeId: legacyVolumeId, deviceName: .disk(0), bootOrder: 0,
                blockMode: .direct),
            VolumeSpec(
                volumeId: newVolumeId, deviceName: .disk(1),
                blockMode: .direct),
        ])

        let adopted = VMManifestEntry(hypervisorType: .qemu, spec: realized)
            .recordingAdoption(of: desired)

        let legacy = try #require(adopted.spec.volumes.values.first { $0.volumeID == legacyVolumeId.uuidString })
        #expect(!legacy.hasAppliedBlockPolicy)

        let notYetAttached = try #require(
            adopted.spec.volumes.values.first { $0.volumeID == newVolumeId.uuidString })
        #expect(!notYetAttached.hasAppliedBlockPolicy)
    }

    @Test("Boot reservation records growth without crediting a mixed shrink")
    func bootReservationKeepsShrink() {
        let current = makeSpec(cpus: 4, memoryBytes: 2_147_483_648)
        let desired = VMSpec(
            cpus: 2,
            maxCpus: 8,
            memoryBytes: 4_294_967_296,
            maxMemoryBytes: 8_589_934_592,
            boot: .disk(firmware: nil))
        let reserved = VMManifestEntry(hypervisorType: .qemu, spec: current)
            .reservingPositiveSizingGrowth(toward: desired)

        #expect(reserved.spec.cpus == 4)
        #expect(reserved.spec.maxCpus == 8)
        #expect(reserved.spec.memoryBytes == 4_294_967_296)
        #expect(reserved.spec.maxMemoryBytes == 8_589_934_592)
    }

    /// A quarantined workload may still be running on its CID and under its jail
    /// uid, so both are salvaged for the same reason its CPU and memory are.
    @Test("Quarantined entries still surrender their vsock CID and jail identity")
    func quarantinedEntriesSalvageHostIdentities() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let store = makeStore(dir: dir)
        let sandboxSpec = SandboxSpec(image: "alpine:3", cpus: 1, memoryBytes: 1024)

        store.save([
            "vm": VMManifestEntry(hypervisorType: .qemu, spec: makeSpec(cpus: 8), vsockCID: 42),
            "jailed": VMManifestEntry(sandboxSpec: sandboxSpec, jailUID: 250_123, jailerUsed: true),
            "unjailed": VMManifestEntry(sandboxSpec: sandboxSpec, jailerUsed: false),
        ])
        try editManifest(store) { raw in
            for id in raw.keys { raw[id]?["hypervisorType"] = "future-hypervisor" }
        }

        let quarantined = store.load().loadedQuarantined
        #expect(quarantined.count == 3)
        #expect(quarantined["vm"]?.vsockCID == 42)
        #expect(quarantined["vm"]?.cpus == 8)
        let jailed = try #require(quarantined["jailed"])
        #expect(jailed.kind == .sandbox)
        #expect(jailed.jailUID == 250_123)
        #expect(jailed.jailerUsed == true)
        let unjailed = try #require(quarantined["unjailed"])
        #expect(unjailed.kind == .sandbox)
        #expect(unjailed.jailUID == nil)
        #expect(unjailed.jailerUsed == false)
    }

    @Test("A path-only manifest disk recovers only from a managed desired identity")
    func recoversPathOnlyVolumeIdentity() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let store = makeStore(dir: dir)
        let volumeId = UUID()
        let legacyPath = "/var/lib/strato/vms/vm-a/disk.qcow2"
        let managedPath = "/var/lib/strato/vms/vm-a/rootfs.raw"
        let legacySpec = VMSpec(
            cpus: 2, memoryBytes: 1_073_741_824, boot: .disk(firmware: nil),
            volumes: [
                VolumeSpec(
                    volumeId: volumeId, deviceName: .disk(0),
                    attachment: .file(path: legacyPath, format: .qcow2),
                    bootOrder: nil)
            ])
        store.save([
            "vm-a": VMManifestEntry(
                hypervisorType: .firecracker, spec: legacySpec, vsockCID: 19)
        ])

        var raw = try #require(
            JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: store.path)))
                as? [String: Any])
        var entry = try #require(raw["vm-a"] as? [String: Any])
        var spec = try #require(entry["spec"] as? [String: Any])
        var volumes = try #require(spec["volumes"] as? [[String: Any]])
        volumes[0].removeValue(forKey: "volumeId")
        volumes[0].removeValue(forKey: "attachment")
        volumes[0]["storagePath"] = legacyPath
        spec["volumes"] = volumes
        entry["spec"] = spec
        raw["vm-a"] = entry
        try JSONSerialization.data(withJSONObject: raw).write(to: URL(fileURLWithPath: store.path))

        let quarantined = try #require(store.load().loadedQuarantined["vm-a"])
        let desired = legacySpec.withVolumes([
            VolumeSpec(
                volumeId: volumeId, deviceName: .disk(0),
                attachment: .file(path: managedPath, format: .raw),
                bootOrder: 0)
        ])
        let recovered = try #require(
            quarantined.recoveringManagedVolumeIdentities(from: desired))
        #expect(recovered.vsockCID == 19)
        #expect(recovered.spec.volumes.values.count == 1)
        #expect(recovered.spec.volumes.values[0].volumeID == volumeId.uuidString)
        #expect(recovered.spec.volumes.values[0].attachment == .file(path: managedPath, format: .raw))
    }

    @Test("Reserved-disk total treats missing diskBytes and sandbox entries as zero")
    func totalReservedDiskTreatsMissingAsZero() {
        let withDisk = VMSpec(
            cpus: 1, memoryBytes: 268_435_456, diskBytes: 5_368_709_120, boot: .disk(firmware: nil))
        let entries: [String: VMManifestEntry] = [
            "vm-new": VMManifestEntry(hypervisorType: .qemu, spec: withDisk),
            // A spec persisted before diskBytes existed (issue #473).
            "vm-old": VMManifestEntry(hypervisorType: .qemu, spec: makeSpec()),
            // Sandboxes reserve no disk, matching the scheduler.
            "sb-a": VMManifestEntry(
                sandboxSpec: SandboxSpec(image: "ghcr.io/acme/worker:v3", cpus: 1, memoryBytes: 268_435_456)),
        ]
        #expect(entries.values.totalReservedDiskBytes == 5_368_709_120)
    }

    @Test("A missing manifest is unproven, not a fresh host")
    func absentWhenMissing() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }

        // A repointed or unmounted state directory has the same shape as a
        // new host. The store cannot distinguish them without outside evidence.
        let load = makeStore(dir: dir).load()
        #expect(load.isAbsent)
        #expect(load.readFailure == nil)
        #expect(load.loadedEntries.isEmpty)
    }

    @Test("An empty manifest object still reads as an empty host")
    func emptyObjectLoadsAsEmpty() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let store = makeStore(dir: dir)

        try Data("{}".utf8).write(to: URL(fileURLWithPath: store.path))
        let load = store.load()
        #expect(load.readFailure == nil)
        #expect(load.loadedEntries.isEmpty)
        #expect(!load.isAbsent)
    }

    // MARK: - Unreadable manifests (STR-138)

    @Test(
        "An unreadable manifest is never an empty host, and is preserved byte for byte",
        arguments: [
            "not json",
            // What a host that lost power mid-write, or filled its filesystem, leaves behind.
            "{\"vm-a\": {\"hypervisorType\"",
            "",
        ])
    func unreadableManifestIsPreserved(contents: String) throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let store = makeStore(dir: dir)

        let original = Data(contents.utf8)
        try original.write(to: URL(fileURLWithPath: store.path))

        let load = store.load()
        #expect(!load.isAbsent)
        #expect(load.loadedEntries.isEmpty)
        let failure = try #require(load.readFailure)
        #expect(failure.path == store.path)
        let preservedPath = try #require(failure.preservedCopyPath)
        #expect(try Data(contentsOf: URL(fileURLWithPath: preservedPath)) == original)
        // A copy, not a move: the original is what a build that understands
        // the file needs to find after an upgrade or late storage mount.
        #expect(try Data(contentsOf: URL(fileURLWithPath: store.path)) == original)
    }

    @Test("A crash-looping agent leaves one preserved copy, not one per restart")
    func preservationIsDedupedByContent() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let store = makeStore(dir: dir)

        try Data("garbage".utf8).write(to: URL(fileURLWithPath: store.path))
        let first = try #require(store.load().readFailure?.preservedCopyPath)
        let second = try #require(store.load().readFailure?.preservedCopyPath)
        #expect(first == second)

        let copies = try FileManager.default.contentsOfDirectory(atPath: dir)
            .filter { $0.contains(VMManifestStore.preservedSuffix) }
        #expect(copies.count == 1)
    }

    // MARK: - Quarantined entries (STR-138)

    @Test("One entry this build cannot route costs one entry, not the host")
    func unknownHypervisorTypeQuarantinesOneEntry() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let store = makeStore(dir: dir)

        // The rollback scenario: an agent downgraded past a hypervisor backend
        // it once wrote here. The whole dictionary used to decode as a unit, so
        // this single entry discarded every QEMU and Firecracker VM with it.
        let futureSpec = VMSpec(
            cpus: 8, memoryBytes: 8_589_934_592, diskBytes: 10_737_418_240, boot: .disk(firmware: nil))
        store.save([
            "vm-a": VMManifestEntry(hypervisorType: .qemu, spec: makeSpec(cpus: 2)),
            "vm-b": VMManifestEntry(hypervisorType: .qemu, spec: makeSpec(cpus: 4)),
            "vm-c": VMManifestEntry(hypervisorType: .firecracker, spec: makeSpec(cpus: 1)),
            "vm-future": VMManifestEntry(hypervisorType: .qemu, spec: futureSpec),
        ])
        // Rewrite one entry's backend to a case this build has never heard of,
        // leaving everything else exactly as the newer agent wrote it.
        try editManifest(store) { $0["vm-future"]?["hypervisorType"] = "libvirt" }

        let load = store.load()
        #expect(load.readFailure == nil)
        #expect(load.loadedEntries.count == 3)
        #expect(load.loadedEntries["vm-a"]?.spec.cpus == 2)
        #expect(load.loadedEntries["vm-c"]?.hypervisorType == .firecracker)

        let quarantined = try #require(load.loadedQuarantined["vm-future"])
        #expect(load.loadedQuarantined.count == 1)
        #expect(quarantined.hypervisorTypeRawValue == "libvirt")
        #expect(quarantined.reason.contains("libvirt"))
        // The safety-critical half: the entry still reserves what it is using,
        // so the scheduler cannot hand that capacity to a new placement.
        #expect(quarantined.cpus == 8)
        #expect(quarantined.memoryBytes == 8_589_934_592)
        #expect(quarantined.diskBytes == 10_737_418_240)
        #expect(quarantined.effectiveKind == .vm)
    }

    @Test("An entry whose spec this build cannot decode is quarantined, not dropped")
    func undecodableSpecQuarantinesOneEntry() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let store = makeStore(dir: dir)

        // A required VMSpec field that isn't there — what rolling back past a
        // spec change looks like on disk.
        let json = """
            {
              "vm-a": {"kind": "vm", "hypervisorType": "qemu", "spec": {"cpus": 3, "memoryBytes": 1024}},
              "sb-a": {"kind": "sandbox", "hypervisorType": "firecracker", "spec": "not-an-object",
                       "sandboxSpec": {"cpus": 2, "memoryBytes": 2048}}
            }
            """
        try Data(json.utf8).write(to: URL(fileURLWithPath: store.path))

        let load = store.load()
        #expect(load.readFailure == nil)
        #expect(load.loadedEntries.isEmpty)
        #expect(load.loadedQuarantined.count == 2)
        #expect(load.loadedQuarantined["vm-a"]?.cpus == 3)
        #expect(load.loadedQuarantined["vm-a"]?.memoryBytes == 1024)
        // Sandbox entries salvage their reservation from `sandboxSpec` when
        // the projected `spec` is the unreadable part.
        #expect(load.loadedQuarantined["sb-a"]?.effectiveKind == .sandbox)
        #expect(load.loadedQuarantined["sb-a"]?.cpus == 2)
        #expect(load.loadedQuarantined["sb-a"]?.memoryBytes == 2048)
    }

    @Test("An entry that is not an object at all is still quarantined")
    func nonObjectEntryIsQuarantined() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let store = makeStore(dir: dir)

        try Data("{\"vm-a\": 7}".utf8).write(to: URL(fileURLWithPath: store.path))

        let load = store.load()
        #expect(load.readFailure == nil)
        // Nothing can be salvaged but the id — which is still enough to refuse
        // to create a second copy of whatever is running under it.
        let quarantined = try #require(load.loadedQuarantined["vm-a"])
        #expect(quarantined.cpus == 0)
        #expect(quarantined.kind == nil)
        #expect(quarantined.effectiveKind == .vm)
    }

    @Test("Saving re-emits quarantined entries verbatim, so rolling forward restores them")
    func savePreservesQuarantinedEntriesVerbatim() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let store = makeStore(dir: dir)

        let json = """
            {"vm-future": {"kind": "vm", "hypervisorType": "libvirt",
                           "spec": {"cpus": 4, "memoryBytes": 4096}, "domainXML": "<domain/>"}}
            """
        try Data(json.utf8).write(to: URL(fileURLWithPath: store.path))

        let quarantined = store.load().loadedQuarantined
        #expect(quarantined.count == 1)

        // The agent creates a VM it *can* route; the write must not drop the
        // entry it cannot, nor rewrite it into a shape this build prefers —
        // the newer build needs the original routing field back.
        store.save(
            ["vm-b": VMManifestEntry(hypervisorType: .qemu, spec: makeSpec())],
            preserving: quarantined)

        let written = try #require(
            JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: store.path)))
                as? [String: Any])
        let future = try #require(written["vm-future"] as? [String: Any])
        #expect(future["hypervisorType"] as? String == "libvirt")
        #expect(future["domainXML"] as? String == "<domain/>")
        #expect(written["vm-b"] != nil)

        // And it still quarantines the same way on the next read.
        let reloaded = store.load()
        #expect(reloaded.loadedEntries.keys.sorted() == ["vm-b"])
        #expect(reloaded.loadedQuarantined["vm-future"]?.hypervisorTypeRawValue == "libvirt")
    }

    @Test("Sandbox entries round-trip with their kind, spec, and synthesized reservation")
    func sandboxEntryRoundTrip() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let store = makeStore(dir: dir)

        let sandboxSpec = SandboxSpec(
            image: "ghcr.io/acme/worker:v3", imageDigest: "sha256:abc", cpus: 3, memoryBytes: 536_870_912)
        store.save([
            "vm-a": VMManifestEntry(hypervisorType: .qemu, spec: makeSpec(cpus: 2)),
            "sb-a": VMManifestEntry(sandboxSpec: sandboxSpec, jailUID: 250_123, jailerUsed: true),
            // Explicitly without a jail, which is not the same as not knowing.
            "sb-b": VMManifestEntry(sandboxSpec: sandboxSpec, jailerUsed: false),
        ])

        let loaded = store.load().loadedEntries
        #expect(loaded.count == 3)
        #expect(loaded["vm-a"]?.kind == .vm)
        #expect(loaded["vm-a"]?.sandboxSpec == nil)
        #expect(loaded["sb-a"]?.kind == .sandbox)
        #expect(loaded["sb-a"]?.hypervisorType == .firecracker)
        #expect(loaded["sb-a"]?.sandboxSpec?.image == "ghcr.io/acme/worker:v3")
        #expect(loaded["sb-a"]?.sandboxSpec?.imageDigest == "sha256:abc")
        // The reservation projection is what restart-survival capacity
        // accounting reads, for both kinds.
        #expect(loaded["sb-a"]?.spec.cpus == 3)
        #expect(loaded["sb-a"]?.spec.memoryBytes == 536_870_912)
        #expect(loaded["sb-a"]?.jailUID == 250_123)
        #expect(loaded["sb-a"]?.jailerUsed == true)
        #expect(loaded["sb-a"]?.vsockCID == nil)
        let unjailed = try #require(loaded["sb-b"])
        #expect(unjailed.jailUID == nil)
        #expect(unjailed.jailerUsed == false)
    }

    @Test("An entry missing its required kind is quarantined instead of accepted")
    func kindlessEntryIsQuarantined() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let store = makeStore(dir: dir)

        struct KindlessEntry: Encodable {
            let hypervisorType: HypervisorType
            let spec: VMSpec
        }
        let kindless = ["vm-old": KindlessEntry(hypervisorType: .firecracker, spec: makeSpec(cpus: 5))]
        try JSONEncoder().encode(kindless).write(to: URL(fileURLWithPath: store.path))

        let load = store.load()
        #expect(load.loadedEntries.isEmpty)
        let quarantined = try #require(load.loadedQuarantined["vm-old"])
        #expect(quarantined.kind == nil)
        #expect(quarantined.hypervisorTypeRawValue == HypervisorType.firecracker.protocolValue)
        #expect(quarantined.cpus == 5)
        #expect(quarantined.effectiveKind == .vm)
    }

    @Test("Save creates intermediate directories")
    func savesIntoMissingDirectory() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let store = VMManifestStore(
            path: dir + "/nested/deeper/vm-manifest.json",
            logger: Logger(label: "test")
        )

        store.save(["vm-a": VMManifestEntry(hypervisorType: .qemu, spec: makeSpec())])
        #expect(store.load().loadedEntries["vm-a"]?.spec.cpus == 2)
    }
}
