import Foundation
import Libvirt
import StratoShared
import Testing

@testable import StratoAgentCore
@testable import StratoAgentDomainXML

struct VolumeBackupTests {
    @Test("A push selects exactly one writable volume and owns only its attempt")
    func pushXML() throws {
        let id = UUID().uuidString
        let vm = UUID()
        let source = """
            <disk type='file' device='disk'><driver type='raw'/><source file='/boot.raw'/>
              <target dev='vda'/><serial>vol-\(id.lowercased())</serial></disk>
            """
        let seed = "<disk type='file' device='cdrom'><target dev='sda'/><readonly/></disk>"
        func plan(_ disks: String) throws -> DomainVolumeBackup {
            try DomainVolumeBackup(
                domainXML: "<domain><uuid>\(vm)</uuid><devices>\(disks)</devices></domain>", vm: vm, volumeID: id,
                path: "/boot.raw", format: "raw", destination: "/pool/a&b/attempt.qcow2")
        }
        let push = try plan(source + seed)
        #expect(push.target == "vda")
        #expect(push.xml.contains("name='sda' backup='no'"))
        #expect(push.xml.contains("a&amp;b"))
        #expect(try push.owns(push.xml))
        #expect(try !push.owns(push.xml.replacingOccurrences(of: "attempt", with: "other")))
        #expect(try !push.owns(push.xml.replacingOccurrences(of: "backup='no'", with: "backup='yes'")))
        for invalid in [
            seed, source + source, source.replacingOccurrences(of: "/boot.raw", with: "/other.raw"),
            source.replacingOccurrences(of: "<target", with: "<readonly/><target"),
        ] {
            #expect(throws: DomainInventoryError.self) { _ = try plan(invalid) }
        }
    }

    @Test("Only an unambiguous typed backup operation can match")
    func jobType() {
        let backup = TypedParam(field: "operation", value: .int(9))
        #expect(DomainVolumeBackup.isBackup([backup]))
        #expect(!DomainVolumeBackup.isBackup([]))
        #expect(!DomainVolumeBackup.isBackup([backup, backup]))
        #expect(!DomainVolumeBackup.isBackup([TypedParam(field: "operation", value: .int(1))]))
        #expect(!DomainVolumeBackup.isBackup([TypedParam(field: "operation", value: .string("9"))]))
    }

    @Test("A stale success, an untyped job or an idle domain cannot publish a push")
    func completion() {
        let op = TypedParam(field: "operation", value: .int(9))
        let success = TypedParam(field: "success", value: .boolean(1))
        let receipt = [op, success]
        #expect(DomainVolumeBackup.terminal(type: 3, params: receipt, witnessed: true) == .completed)
        #expect(DomainVolumeBackup.terminal(type: 3, params: receipt, witnessed: false) == .unknown)
        #expect(DomainVolumeBackup.terminal(type: 0, params: receipt, witnessed: true) == .unknown)
        #expect(DomainVolumeBackup.terminal(type: 3, params: [op], witnessed: true) == .unknown)
        #expect(DomainVolumeBackup.terminal(type: 3, params: [success], witnessed: true) == .unknown)
        #expect(DomainVolumeBackup.terminal(type: 4, params: [op], witnessed: true) == .failed)
        #expect(DomainVolumeBackup.terminal(type: 5, params: [op], witnessed: true) == .failed)
    }

    @Test("The durable fence covers the holder and disk but permits the owner to resume")
    func ownership() {
        let job = VolumeBackup(snapshot: UUID(), volume: UUID(), vm: UUID(), domainID: 4, bytes: 4096)
        func capture(_ id: UUID, _ volume: UUID, _ vm: UUID) -> ReconcileWorkItem {
            let entry = DesiredSnapshotState(
                snapshotId: id, kind: .volumeSnapshot, parentId: volume, desiredStatus: .present, generation: 1,
                capture: DesiredSnapshotCapture(attachedVMId: vm, liveBackup: true), volumeStorage: .local)
            return ReconcileWorkItem(
                kind: .volumeSnapshot, id: id.uuidString, generation: 1, steps: [.create], target: .snapshot(entry))
        }
        #expect(!job.conflicts(with: capture(job.snapshot, job.volume, job.vm)))
        #expect(job.conflicts(with: capture(UUID(), UUID(), job.vm)))
        #expect(job.conflicts(with: capture(UUID(), job.volume, UUID())))
        #expect(!job.conflicts(with: capture(UUID(), UUID(), UUID())))
    }

    @Test("Cancellation after shutdown requires an inactive matching domain and positive shutoff")
    func stoppedWriter() throws {
        let vm = UUID()
        func stopped(_ id: Int32, _ shutoff: Bool, _ identity: UUID) throws -> Bool {
            try DomainVolumeBackup.confirmsStoppedWriter(
                vm: vm, domainID: id, shutoff: shutoff, domainXML: "<domain><uuid>\(identity)</uuid></domain>")
        }
        #expect(try stopped(-1, true, vm))
        #expect(try !stopped(4, true, vm))
        #expect(try !stopped(-1, false, vm))
        #expect(try !stopped(-1, true, UUID()))
        #expect(try !DomainVolumeBackup.confirmsStoppedWriter(
            vm: vm, domainID: -1, shutoff: true, domainXML: "<domain/>"))
    }

    @Test("Restart preserves the attempt and stale completions cannot release a replacement")
    func restart() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = VolumeBackupJournal(root: root.path)
        let first = VolumeBackup(snapshot: UUID(), volume: UUID(), vm: UUID(), domainID: 4, bytes: 4096)
        try store.replace(nil, with: first)
        let reopened = VolumeBackupJournal(root: root.path)
        #expect(try reopened.load() == first)
        var copying = first
        copying.phase = .copying
        try reopened.replace(first, with: copying)
        #expect(throws: ConvergenceError.self) { try store.replace(first, with: nil) }
        #expect(try store.load() == copying)
        try reopened.replace(copying, with: nil)
        #expect(try store.load() == nil)
        try Data("broken".utf8).write(to: root.appendingPathComponent("volume-backup.json"))
        #expect(throws: DecodingError.self) { try store.replace(nil, with: first) }
    }
}
