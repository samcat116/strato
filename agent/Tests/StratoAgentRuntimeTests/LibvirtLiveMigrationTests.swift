import Foundation
import Testing

@testable import StratoAgentRuntime

@Suite("libvirt live migration sockets")
struct LibvirtLiveMigrationTests {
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
        #expect(path == "\(runtime.path)/strato-\(side).tunnelmigrate.dest.\(vmId)")
    }

    @Test("Without libvirt's runtime directory the socket goes next to the VM's other files")
    func fallsBackToVMDirectory() {
        let path = LibvirtMigration.socketPath(
            .outgoing, vmId: vmId, vmDirectory: "/vms/\(vmId)", runtimeDirectory: "/nonexistent/\(vmId)")
        #expect(path == "/vms/\(vmId)/outgoing.sock")
    }

    @Test("The path fits into a Unix socket address")
    func fitsSocketAddress() {
        let name = "strato-\(LibvirtMigration.Side.incoming.rawValue).tunnelmigrate.dest.\(vmId)"
        #expect("/run/libvirt/qemu/\(name)".utf8.count < 108)
    }
}
