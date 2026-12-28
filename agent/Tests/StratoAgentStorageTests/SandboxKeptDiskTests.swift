import Foundation
import Testing

@testable import StratoAgentCore

@Suite("Sandbox disk kept across a rebuild")
struct SandboxKeptDiskTests {
    private func withDisk(_ body: (_ jail: String, _ kept: SandboxKeptDisk) throws -> Void) throws {
        let base = NSTemporaryDirectory() + "kept-disk-\(UUID().uuidString)"
        defer { try? FileManager.default.removeItem(atPath: base) }
        let jail = base + "/firecracker/id/root"
        try FileManager.default.createDirectory(atPath: jail, withIntermediateDirectories: true)
        try Data("disk".utf8).write(to: URL(fileURLWithPath: jail + "/rootfs.ext4"))
        try Data("config".utf8).write(to: URL(fileURLWithPath: jail + "/config.img"))
        try body(jail, SandboxKeptDisk(baseDirectory: base, sandboxId: "id"))
    }

    private func keep(_ kept: SandboxKeptDisk, _ jail: String, owner: UInt32? = nil) throws {
        try kept.keep(rootfs: jail + "/rootfs.ext4", config: jail + "/config.img", owner: owner)
    }

    @Test("The disk outlives the jail it was in, and nothing is copied")
    func survivesTheJail() throws {
        try withDisk { jail, kept in
            #expect(try !kept.isComplete)
            try keep(kept, jail)
            #expect(try kept.isComplete)
            let own = try FileManager.default.attributesOfItem(atPath: jail + "/rootfs.ext4")[.systemFileNumber]
            let held = try FileManager.default.attributesOfItem(atPath: kept.rootfsPath)[.systemFileNumber]
            #expect(own as? NSNumber == held as? NSNumber)
            let mode = try FileManager.default.attributesOfItem(atPath: kept.directory)[.posixPermissions]
            #expect((mode as? NSNumber)?.intValue == 0o700)

            try FileManager.default.removeItem(atPath: jail)
            #expect(try Data(contentsOf: URL(fileURLWithPath: kept.rootfsPath)) == Data("disk".utf8))
            // The retry after a failed rebuild finds no jail.
            try keep(kept, jail)
            #expect(try kept.isComplete)
            try kept.remove()
            #expect(try !kept.isComplete)
            try kept.remove()
        }
    }

    @Test("Keeping a disk again after it stopped half way starts over")
    func halfKeptDiskIsNotUsed() throws {
        try withDisk { jail, kept in
            try FileManager.default.createDirectory(atPath: kept.directory, withIntermediateDirectories: true)
            try Data("stale".utf8).write(to: URL(fileURLWithPath: kept.configPath))
            #expect(try !kept.isComplete)
            try keep(kept, jail)
            #expect(try Data(contentsOf: URL(fileURLWithPath: kept.configPath)) == Data("config".utf8))
        }
    }

    /// A jailed process owns its jail, so what it leaves there may be a link to
    /// one of the host's files.
    @Test("A file the jail's user could have planted is refused")
    func plantedFilesAreRefused() throws {
        try withDisk { jail, kept in
            #expect(throws: SandboxKeptDisk.KeptDiskError.notTheSandboxsFile(jail + "/rootfs.ext4")) {
                try keep(kept, jail, owner: getuid() + 1)
            }
            let outside = kept.directory + "-outside"
            try FileManager.default.createDirectory(atPath: outside, withIntermediateDirectories: true)
            try FileManager.default.moveItem(atPath: jail + "/rootfs.ext4", toPath: outside + "/host-file")
            try FileManager.default.createSymbolicLink(
                atPath: jail + "/rootfs.ext4", withDestinationPath: outside + "/host-file")
            #expect(throws: SandboxKeptDisk.KeptDiskError.notTheSandboxsFile(jail + "/rootfs.ext4")) {
                try keep(kept, jail, owner: getuid())
            }
            #expect(try !kept.isComplete)
        }
    }

    @Test("A kept disk that can't be inspected is not taken for a missing one")
    func inspectionErrorsAreNotAbsence() throws {
        try withDisk { jail, kept in
            // A link to itself, so that looking inside it fails.
            let parent = (kept.directory as NSString).deletingLastPathComponent
            try FileManager.default.createSymbolicLink(atPath: parent, withDestinationPath: parent)
            let error = SandboxKeptDisk.KeptDiskError.io(operation: "inspecting \(kept.rootfsPath)", errno: ELOOP)
            #expect(throws: error) { try kept.isComplete }
            #expect(throws: error) { try keep(kept, jail) }
        }
    }
}
