import Foundation
import Libvirt
import StratoShared
import Testing

@testable import StratoAgentCore
@testable import StratoAgentDomainXML

/// The checkpoint document and the two readings taken off the result (STR-134,
/// issue #564).
///
/// A wrong document here is not a subtle failure — `<memory snapshot='internal'/>`
/// on an inactive domain is refused outright, and omitting it on a running one
/// captures the disks and silently drops the guest's RAM, which is the whole
/// thing a checkpoint exists to hold.
@Suite("libvirt checkpoint documents")
struct DomainSnapshotXMLTests {

    static let snapshotId = "3f2a1b0c-9d8e-4f70-a1b2-c3d4e5f60718"

    /// Guest RAM can only come from a live domain; libvirt rejects
    /// `<memory snapshot='internal'/>` on an inactive one, where the checkpoint
    /// is the disks alone.
    @Test("the document asks for memory only when the guest is running")
    func document() {
        let name = VMSnapshotTag.tag(for: Self.snapshotId)

        #expect(
            DomainSnapshotXML.document(name: name, includesMemory: true) == """
                <domainsnapshot>
                  <name>strato-\(Self.snapshotId)</name>
                  <memory snapshot='internal'/>
                </domainsnapshot>

                """)
        #expect(
            DomainSnapshotXML.document(name: name, includesMemory: false) == """
                <domainsnapshot>
                  <name>strato-\(Self.snapshotId)</name>
                </domainsnapshot>

                """)
    }

    /// Naming no disks lets libvirt capture every disk it can — the selection
    /// a QMP-driven capture's block-node rules spent their effort arriving at.
    @Test("the document names no disks")
    func documentSelectsNoDisks() {
        #expect(!DomainSnapshotXML.document(name: "strato-x", includesMemory: true).contains("<disks"))
    }

    // MARK: - Reading the result back

    static let capturedSnapshot = """
        <domainsnapshot>
          <name>strato-\(snapshotId)</name>
          <state>running</state>
          <creationTime>1780000000</creationTime>
          <memory snapshot='internal'/>
          <disks>
            <disk name='vda' snapshot='internal'/>
            <disk name='vdb' snapshot='no'/>
            <disk name='vdc' snapshot='internal'/>
          </disks>
          <domain type='kvm'>
            <name>vm</name>
          </domain>
        </domainsnapshot>
        """

    @Test("the captured disks are reported, and the skipped ones are not")
    func deviceNodes() {
        #expect(DomainSnapshotXML.deviceNodes(inSnapshotXML: Self.capturedSnapshot) == ["vda", "vdc"])
    }

    /// Diagnostics only, and the checkpoint already exists by the time this
    /// runs — failing a captured checkpoint because its description would not
    /// parse would leave an artifact on the host that no row describes.
    @Test("an unreadable snapshot document reports no disks rather than failing")
    func deviceNodesTolerateGarbage() {
        #expect(DomainSnapshotXML.deviceNodes(inSnapshotXML: "<domainsnapshot><disks>").isEmpty)
        #expect(DomainSnapshotXML.deviceNodes(inSnapshotXML: "").isEmpty)
    }

    static func stat(_ field: String, _ value: UInt64) -> TypedParam {
        TypedParam(field: field, value: .ullong(value))
    }

    /// `memory_processed` is what the job actually wrote; `memory_total` is
    /// what it expected to. The first wins where both are present.
    @Test("the state size comes from what the job wrote")
    func stateSize() {
        #expect(
            DomainSnapshotXML.vmStateSizeBytes(fromJobStats: [
                Self.stat("memory_total", 999), Self.stat("memory_processed", 4096),
                Self.stat("disk_processed", 1 << 30),
            ]) == 4096)
        #expect(
            DomainSnapshotXML.vmStateSizeBytes(fromJobStats: [Self.stat("memory_total", 8192)]) == 8192)
    }

    /// Nil is "unknown", never "empty": the control plane keeps its own
    /// estimate rather than recording a zero for a checkpoint that exists.
    @Test("an unreported state size is unknown, not zero")
    func stateSizeUnknown() {
        #expect(DomainSnapshotXML.vmStateSizeBytes(fromJobStats: []) == nil)
        #expect(DomainSnapshotXML.vmStateSizeBytes(fromJobStats: [Self.stat("memory_processed", 0)]) == nil)
        #expect(
            DomainSnapshotXML.vmStateSizeBytes(fromJobStats: [
                TypedParam(field: "operation", value: .int(3))
            ]) == nil)
        // A count that cannot be represented is corrupt rather than large;
        // reporting it wrapped would be worse than reporting nothing.
        #expect(DomainSnapshotXML.vmStateSizeBytes(fromJobStats: [Self.stat("memory_processed", .max)]) == nil)
    }

    /// The hypervisor's version, not libvirtd's: a restore needs a compatible
    /// QEMU, which is what `virConnectGetVersion` reports.
    @Test("the packed hypervisor version is unpacked")
    func hypervisorVersion() {
        #expect(DomainSnapshotXML.hypervisorVersion(packed: 9_002_000) == "9.2.0")
        #expect(DomainSnapshotXML.hypervisorVersion(packed: 10_000_050) == "10.0.50")
        // Zero is libvirt saying it has no version to report.
        #expect(DomainSnapshotXML.hypervisorVersion(packed: 0) == nil)
    }

    // MARK: - Disks that cannot hold a checkpoint (STR-161)

    static let bootVolumeId = "0a1b2c3d-4e5f-4a6b-8c7d-8e9f0a1b2c3d"
    static let rbdVolumeId = "1b2c3d4e-5f6a-4b7c-8d9e-0f1a2b3c4d5e"
    static let rawVolumeId = "2c3d4e5f-6a7b-4c8d-9e0f-1a2b3c4d5e6f"

    /// A domain document whose disks are rendered by the real builder, so the
    /// predicate is tested against the shape libvirt is actually handed.
    static func domain(_ fragments: [String]) -> String {
        "<domain type='kvm'><name>vm</name><devices>\n" + fragments.joined() + "</devices></domain>"
    }

    static func disk(_ attachment: DiskAttachment, target: String, readonly: Bool = false, volumeId: String)
        throws -> String
    {
        try DomainDeviceXML.hotplugDisk(
            attachment: attachment, target: target, readonly: readonly, volumeId: volumeId)
    }

    static var rbdAttachment: DiskAttachment {
        .rbd(
            pool: "volumes", image: "volume-1", namespace: "project-1", user: "project-1",
            monEndpoints: ["v2:mon-1:3300"],
            clusterId: UUID(uuidString: "11111111-2222-4333-8444-555555555555")!,
            credentialId: UUID(uuidString: "aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee")!,
            configPath: "/var/lib/strato/ceph/client/ceph.conf")
    }

    /// The config drive is a read-only raw disk on every VM with metadata;
    /// libvirt leaves it out of the snapshot, so it must not block one.
    @Test("qcow2 disks and a read-only raw config drive can hold a checkpoint")
    func qcow2DomainHasNoBlockers() throws {
        let xml = Self.domain([
            try Self.disk(.file(path: "/v/boot.qcow2", format: .qcow2), target: "vda", volumeId: Self.bootVolumeId),
            try Self.disk(
                .file(path: "/v/config.iso", format: .raw), target: "vdb", readonly: true,
                volumeId: Self.rawVolumeId),
        ])
        let disks = try DomainDiskInventory.disks(inDomainXML: xml)
        #expect(disks.map(\.readonly) == [false, true])
        #expect(DomainSnapshotXML.internalSnapshotBlockers(in: disks).isEmpty)
    }

    @Test("a writable Ceph RBD volume blocks the checkpoint, and the reason names it")
    func rbdVolumeBlocks() throws {
        let xml = Self.domain([
            try Self.disk(.file(path: "/v/boot.qcow2", format: .qcow2), target: "vda", volumeId: Self.bootVolumeId),
            try Self.disk(Self.rbdAttachment, target: "vdb", volumeId: Self.rbdVolumeId),
        ])
        let blockers = DomainSnapshotXML.internalSnapshotBlockers(
            in: try DomainDiskInventory.disks(inDomainXML: xml))

        #expect(blockers.map(\.target) == ["vdb"])
        #expect(blockers.first?.sourceProtocol == "rbd")
        #expect(blockers.first?.volumeId == Self.rbdVolumeId)
        let reason = DomainSnapshotXML.refusalReason(vmId: "vm-1", blockers: blockers)
        #expect(reason.contains("vdb (volume \(Self.rbdVolumeId)) on a Ceph RBD pool"))
        #expect(reason.contains("writable disk "))
    }

    /// A read-only RBD disk is excluded by libvirt like any other read-only
    /// disk, so it is not a blocker either.
    @Test("a read-only Ceph RBD volume does not block the checkpoint")
    func readonlyRBDDoesNotBlock() throws {
        let xml = Self.domain([
            try Self.disk(.file(path: "/v/boot.qcow2", format: .qcow2), target: "vda", volumeId: Self.bootVolumeId),
            try Self.disk(Self.rbdAttachment, target: "vdb", readonly: true, volumeId: Self.rbdVolumeId),
        ])
        #expect(
            DomainSnapshotXML.internalSnapshotBlockers(in: try DomainDiskInventory.disks(inDomainXML: xml)).isEmpty)
    }

    @Test("writable raw files and block devices block the checkpoint too")
    func rawFileAndBlockDeviceBlock() throws {
        let xml = Self.domain([
            try Self.disk(.file(path: "/v/boot.raw", format: .raw), target: "vda", volumeId: Self.bootVolumeId),
            try Self.disk(.blockDevice(path: "/dev/rbd0"), target: "vdb", volumeId: Self.rawVolumeId),
        ])
        let blockers = DomainSnapshotXML.internalSnapshotBlockers(
            in: try DomainDiskInventory.disks(inDomainXML: xml))

        #expect(blockers.map(\.target) == ["vda", "vdb"])
        let reason = DomainSnapshotXML.refusalReason(vmId: "vm-1", blockers: blockers)
        #expect(reason.contains("writable disks "))
        #expect(reason.contains("vda (volume \(Self.bootVolumeId)) in raw format"))
    }

    /// libvirt skips a drive with no medium; refusing over one would block
    /// every VM that ever had a cdrom ejected.
    @Test("an empty drive does not block the checkpoint")
    func emptyDriveDoesNotBlock() throws {
        let xml = """
            <domain type='kvm'><name>vm</name><devices>
              <disk type='file' device='cdrom'><driver name='qemu' type='raw'/><target dev='sda' bus='sata'/></disk>
            </devices></domain>
            """
        #expect(
            DomainSnapshotXML.internalSnapshotBlockers(in: try DomainDiskInventory.disks(inDomainXML: xml)).isEmpty)
    }
}
