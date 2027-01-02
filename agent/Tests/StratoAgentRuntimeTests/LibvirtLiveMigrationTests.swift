import Foundation
import Logging
import StratoAgentCore
import StratoShared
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

private extension Agent {
    func reloadArrival(_ backend: FileSystemStorageBackend, vm: String, entry: VMManifestEntry) async throws {
        storageBackend = backend
        try #require(manifestStore.save([vm: entry]))
        await applyManifestLoad(manifestStore.load())
        liveMigrations = makeLiveMigrationCoordinator()
        await liveMigrations?.loadJournal()
    }

    func checkArrival(_ id: String, _ inventory: MigrationArrivalInventory) async -> VMStatus {
        await recoveredArrivalStatus(id) { _ in inventory }
    }
}

extension LibvirtLiveMigrationTests {
    @Test("A recovered local arrival reports only its own verified domain while adoption stays frozen")
    func recoveredLocalArrival() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let logger = Logger(label: "test.arrival")
        let storage = root.appendingPathComponent("volumes").path
        let backend = FileSystemStorageBackend(
            logger: logger, volumeStoragePath: storage,
            runSubprocess: { _, arguments, _ in
                try Data().write(to: URL(fileURLWithPath: arguments[3]))
                return ProcessResult(terminationStatus: 0, standardOutput: Data(), standardError: Data())
            })
        let agent = Agent(
            agentID: "target", webSocketURL: "ws://127.0.0.1:1/agent",
            configuration: runtimeTestConfiguration(path: root.path, volumeStoragePath: storage), logger: logger)
        let move = UUID()
        let id = UUID()
        let disk = try #require(
            MigrationDisk(
                DesiredVolumeState(
                    volumeId: id, desiredStatus: .present, generation: 1, sizeBytes: 4096, format: "raw",
                    storage: .local)))
        let file = try await backend.stageMigrationDisk(disk, move: move, source: nil)
        let volume = VolumeSpec(volumeId: id, deviceName: .disk(0), attachment: file)
        let spec = VMSpec(cpus: 1, memoryBytes: 1 << 30, boot: .disk(firmware: nil), volumes: [volume])
        var record = LiveMigrationRecord(
            id: move, vmId: vmId, role: .target, peerSPIFFEID: "spiffe://strato.local/agent/source",
            volumeIds: [id.uuidString])
        record.phase = .handedOver
        record.localDisk = disk
        let journal = LiveMigrationJournal(path: root.path + "/" + LiveMigrationJournal.fileName, logger: logger)
        try journal.save([record])
        try await agent.reloadArrival(backend, vm: vmId, entry: VMManifestEntry(hypervisorType: .qemu, spec: spec))
        let path = await backend.volumePath(volumeId: id.uuidString, format: .raw)
        let xml = """
            <domain><name>\(vmId)</name><uuid>\(vmId)</uuid><devices>
              <disk type="file" device="disk">
                <driver name="qemu" type="raw"/><source file="\(path)"/>
                <serial>vol-\(id.uuidString.lowercased())</serial><target dev="vda" bus="virtio"/>
              </disk>
            </devices></domain>
            """
        func status(_ state: LibvirtDomain.State, current: String? = nil) async -> VMStatus {
            await agent.checkArrival(vmId, .init(rawState: state.rawValue, persistent: xml, current: current ?? xml))
        }
        #expect(await status(.running) == .unknown)
        #expect(await status(.shutoff) == .unknown)
        record.phase = .arrived
        try journal.save([record])
        await agent.liveMigrations?.loadJournal()
        #expect(await status(.running) == .running)
        #expect(await status(.shutoff) == .shutdown)
        #expect(await status(.paused) == .unknown)
        #expect(await status(.noState) == .unknown)
        let other = xml.replacingOccurrences(of: "<uuid>\(vmId)", with: "<uuid>\(UUID())")
        #expect(await status(.running, current: other) == .unknown)
        #expect(await status(.running, current: xml.replacingOccurrences(of: path, with: "/other")) == .unknown)
        try Data().write(to: URL(fileURLWithPath: path), options: .atomic)
        #expect(await status(.running) == .unknown)
        #expect(await agent.managedVMs.isEmpty)
        #expect(await agent.liveMigrationFreeze().volumeIds.contains(id.uuidString))
        try await agent.eventLoopGroup.shutdownGracefully()
    }
}
