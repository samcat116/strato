import Foundation
import Testing

@testable import StratoAgentRuntime

@Suite("libvirt live migration sockets")
struct LibvirtLiveMigrationTests {
    @Test("A local mirror requires a positively idle disk")
    func diskJobFence() throws {
        try MigrationMirror.requireIdle(found: 0)
        for result: Int32 in [1, -1, 2] {
            #expect(throws: (any Error).self) { try MigrationMirror.requireIdle(found: result) }
        }
    }

    private let vmId = UUID().uuidString

    /// The pattern is what `virt-aa-helper` writes into every guest's AppArmor
    /// profile: `/run/libvirt/**/*.tunnelmigrate.dest.<name>`.
    @Test("Both sides meet QEMU at a path its AppArmor profile allows", arguments: ["incoming", "outgoing"])
    func usesAllowedPath(side: String) throws {
        let runtime = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: runtime, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: runtime) }

        let path = LibvirtMigration.socketPath(
            try #require(.init(rawValue: side)), vmId: vmId, vmDirectory: "/vms/\(vmId)", runtimeDirectory: runtime.path
        )
        let name = "/strato-\(side).tunnelmigrate.dest.\(vmId)"
        #expect(path == runtime.path + name)
        #expect("/run/libvirt/qemu\(name)".utf8.count < 108, "a Unix socket address holds no more")
    }

    @Test("Without libvirt's runtime directory the socket goes next to the VM's other files")
    func fallsBackToVMDirectory() {
        let path = LibvirtMigration.socketPath(
            .outgoing, vmId: vmId, vmDirectory: "/vms/\(vmId)", runtimeDirectory: "/nonexistent/\(vmId)")
        #expect(path == "/vms/\(vmId)/outgoing.sock")
    }
}
