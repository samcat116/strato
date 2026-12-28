#if os(Linux)
import Foundation
import Logging
import StratoAgentCore
import StratoShared
import SwiftFirecracker
import Testing

@testable import StratoAgentRuntime

private actor CountingFirecrackerDiskRealizer: FirecrackerDiskRealizing {
    private var realizeCount = 0
    private var releaseCount = 0
    private var references = 0
    private let adoptionError: HypervisorServiceError?

    init(adoptionError: HypervisorServiceError? = nil) {
        self.adoptionError = adoptionError
    }

    func realize(
        _ attachment: DiskAttachment, readOnly: Bool
    ) async throws -> FirecrackerRealizedDisk {
        realizeCount += 1
        references += 1
        return FirecrackerRealizedDisk(
            canonical: attachment, realized: attachment, readOnly: readOnly)
    }

    func release(_: FirecrackerRealizedDisk) async throws {
        releaseCount += 1
        references -= 1
    }

    func adopt(
        _ attachment: DiskAttachment, readOnly: Bool
    ) async throws -> FirecrackerRealizedDisk {
        if let adoptionError { throw adoptionError }
        return try await realize(attachment, readOnly: readOnly)
    }

    func counts() -> (realized: Int, released: Int, references: Int) {
        (realizeCount, releaseCount, references)
    }
}

/// A Ceph pool with one volume, whose cluster can stop answering.
private actor SwitchableCeph: CephStorageBackend {
    let attachment: DiskAttachment
    private var answering = true
    private(set) var failedReads = 0

    init(path: String) { attachment = .file(path: path, format: .raw) }

    func setAnswering(_ answering: Bool) { self.answering = answering }

    private func read<Value>(_ value: Value) throws -> Value {
        guard answering else {
            failedReads += 1
            throw StorageBackendError.infoFailed("the cluster does not answer")
        }
        return value
    }

    func inspectVolume(volumeId _: String) async throws -> DiskAttachment? { try read(attachment) }
    func volumeInfo(attachment _: DiskAttachment) async throws -> VolumeInfoResult {
        try read(VolumeInfoResult(actualSize: 0, virtualSize: 1024, format: "raw", dirty: false, encrypted: false))
    }

    func listVolumes() async throws -> [String: DiskAttachment] { throw StorageBackendError.infoFailed("unused") }
    func createVolume(volumeId _: String, sizeBytes _: Int64, format _: DiskFormat) async throws -> DiskAttachment {
        attachment
    }
    func createVolumeFromImage(
        volumeId _: String, imageInfo _: ImageInfo, format _: DiskFormat, artifactKind _: ArtifactKind
    ) async throws -> DiskAttachment { attachment }
    func cloneImageBase(baseVolumeId _: String, targetVolumeId _: String) async throws -> DiskAttachment? { nil }
    func cloneVolume(
        sourceVolumeId _: String, sourceAttachment _: DiskAttachment, targetVolumeId _: String
    ) async throws -> DiskAttachment { attachment }
    func deleteVolume(volumeId _: String) async throws {}
    func rejectVolume(volumeId _: String) async throws {}
    func resizeVolume(attachment _: DiskAttachment, newSizeBytes _: Int64) async throws {}
    func createSnapshot(
        volumeId _: String, snapshotId _: String, attachment _: DiskAttachment
    ) async throws -> String { "" }
    func deleteSnapshot(volumeId _: String, snapshotId _: String) async throws {}
    func invalidateForCredentialRevocation() async {}
}

@Suite("Firecracker service disk lifecycle")
struct FirecrackerServiceLifecycleTests {
    @Test("A pre-configuration process-create failure releases each krbd reference")
    func processCreateFailureDoesNotAccumulateDiskReferences() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("firecracker-create-failure-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let diskPath = directory.appendingPathComponent("root.raw").path
        #expect(FileManager.default.createFile(atPath: diskPath, contents: Data()))

        let realizer = CountingFirecrackerDiskRealizer()
        let missingBinary = directory.appendingPathComponent("missing-firecracker").path
        let client = FirecrackerClient(
            firecrackerBinaryPath: missingBinary,
            socketDirectory: directory.appendingPathComponent("sockets").path,
            logger: Logger(label: "firecracker-create-failure-client"))
        let service = FirecrackerService(
            logger: Logger(label: "firecracker-create-failure-service"),
            diskRealizer: realizer,
            vmStoragePath: directory.path,
            firecrackerBinaryPath: missingBinary,
            socketDirectory: directory.appendingPathComponent("sockets").path,
            firecrackerClient: client)
        let volumeId = UUID()
        let spec = VMSpec(
            cpus: 1, memoryBytes: 256 * 1024 * 1024,
            boot: .directKernel(kernel: "/kernel", initramfs: nil, cmdline: nil),
            volumes: [
                VolumeSpec(
                    volumeId: volumeId, deviceName: .disk(0),
                    attachment: .file(path: diskPath, format: .raw), bootOrder: 0)
            ])

        for attempt in 1...2 {
            await #expect(throws: Error.self) {
                try await service.createVM(vmId: UUID().uuidString, spec: spec)
            }
            let counts = await realizer.counts()
            #expect(counts.realized == attempt)
            #expect(counts.released == attempt)
            #expect(counts.references == 0)
        }
    }
}

/// A stand-in for the `firecracker` binary: serves the API socket it was given
/// and, like the real one, refuses resource IDs with anything but alphanumerics
/// and underscores, reads a drive's size only when it is configured, and exits
/// when the guest is told to shut down. It writes the size its guest started
/// with to `<binary>.disk-size`.
let fakeFirecrackerScript = """
    #!/usr/bin/env python3
    import json, os, re, socket, sys, threading
    path = sys.argv[sys.argv.index("--api-sock") + 1]
    state = "Not started"
    disk_size = None
    server = socket.socket(socket.AF_UNIX)
    server.bind(path)
    server.listen(8)

    def serve(connection):
        global state, disk_size
        stream = connection.makefile("rwb")
        while True:
            request = stream.readline().split()
            if not request:
                return
            length = 0
            while True:
                header = stream.readline().strip().lower()
                if not header:
                    break
                if header.startswith(b"content-length:"):
                    length = int(header.split(b":")[1])
            body = json.loads(stream.read(length)) if length else {}
            action = body.get("action_type")
            resource = re.match(rb"/(?:drives|network-interfaces)/(.*)", request[1])
            invalid_id = resource and not re.fullmatch(rb"[A-Za-z0-9_]+", resource[1])
            if request[1] == b"/boot-source":
                open(sys.argv[0] + ".boot-source", "w").close()
            if "path_on_host" in body:
                disk_size = os.path.getsize(body["path_on_host"])
            if action == "InstanceStart":
                state = "Running"
                with open(sys.argv[0] + ".disk-size", "w") as report:
                    report.write(str(disk_size))
            if request[0] == b"GET":
                reply = json.dumps(
                    {"id": "x", "state": state, "vmm_version": "1", "app_name": "Firecracker"}).encode()
                stream.write(b"HTTP/1.1 200 OK\\r\\nContent-Type: application/json\\r\\nContent-Length: %d\\r\\n\\r\\n" % len(reply))
                stream.write(reply)
            elif invalid_id or os.path.exists(sys.argv[0] + ".refuse"):
                stream.write(b"HTTP/1.1 400 Bad Request\\r\\nContent-Length: 0\\r\\n\\r\\n")
            else:
                stream.write(b"HTTP/1.1 204 No Content\\r\\n\\r\\n")
            stream.flush()
            if action == "SendCtrlAltDel":
                os._exit(0)

    while True:
        threading.Thread(target=serve, args=(server.accept()[0],), daemon=True).start()
    """

private enum ReplacementFailure: CaseIterable {
    /// The new process does not start.
    case spawn
    /// The new process starts but refuses its configuration.
    case configuration
}

@Suite("Firecracker VMs whose process is gone or out of reach")
struct FirecrackerServiceProcessEvidenceTests {
    @Test("a live process that lost its API socket is not reported as gone")
    func liveProcessWithoutSocketIsNotGone() async throws {
        try await withHost { host in
            let vmm = try host.startUnreachableVMM()
            defer { vmm.terminate() }

            await #expect { try await host.service().adoptVM(vmId: host.vmId, spec: host.spec) } throws: {
                OrphanDeleteAdoption.classify(adoptionFailure: $0) == .indeterminate
            }
            #expect(vmm.isRunning)
        }
    }

    @Test("a live process behind a dead API socket is not reported as gone")
    func liveProcessBehindDeadSocketIsNotGone() async throws {
        try await withHost { host in
            let vmm = try host.startUnreachableVMM()
            defer { vmm.terminate() }
            #expect(FileManager.default.createFile(atPath: host.socketPath, contents: Data()))

            await #expect { try await host.service().adoptVM(vmId: host.vmId, spec: host.spec) } throws: {
                OrphanDeleteAdoption.classify(adoptionFailure: $0) == .indeterminate
            }
        }
    }

    @Test("a VM without a process is reported as gone")
    func missingProcessIsGone() async throws {
        try await withHost { host in
            await #expect { try await host.service().adoptVM(vmId: host.vmId, spec: host.spec) } throws: {
                OrphanDeleteAdoption.classify(adoptionFailure: $0) == .processGone
            }
        }
    }

    @Test("losing the disk mapping and the process together, as in a host reboot, is reported as gone")
    func lostDiskMappingWithoutProcessIsGone() async throws {
        try await withHost { host in
            let service = host.service(
                realizer: CountingFirecrackerDiskRealizer(adoptionError: .diskError("no mapping")))
            await #expect { try await service.adoptVM(vmId: host.vmId, spec: host.spec) } throws: {
                OrphanDeleteAdoption.classify(adoptionFailure: $0) == .processGone
            }

            let vmm = try host.startUnreachableVMM()
            defer { vmm.terminate() }
            await #expect { try await service.adoptVM(vmId: host.vmId, spec: host.spec) } throws: {
                OrphanDeleteAdoption.classify(adoptionFailure: $0) == .indeterminate
            }
        }
    }

    @Test("deleting a VM kills a process that has no API socket before removing its files")
    func deleteKillsUnreachableProcess() async throws {
        try await withHost { host in
            let vmm = try host.startUnreachableVMM()
            defer { vmm.terminate() }
            let vmDirectory = VMDirectoryLayout.directory(vmStoragePath: host.directory, vmId: host.vmId)
            try FileManager.default.createDirectory(atPath: vmDirectory, withIntermediateDirectories: true)

            try await host.service().deleteVM(vmId: host.vmId)

            try await host.expectKilled(vmm)
            #expect(!FileManager.default.fileExists(atPath: vmDirectory))
        }
    }

    @Test("a VM whose guest shut down reads as stopped and starts again")
    func shutDownVMStartsAgain() async throws {
        try await withHost { host in
            let realizer = CountingFirecrackerDiskRealizer()
            let service = host.service(realizer: realizer)
            for _ in 1...2 {
                try await service.createVM(vmId: host.vmId, spec: host.spec)
                try await service.bootVM(vmId: host.vmId)
                #expect(try await service.getVMStatus(vmId: host.vmId) == .running)
                await #expect(throws: (any Error).self) {
                    try await service.createVM(vmId: host.vmId, spec: host.spec)
                }
                #expect(try await service.getVMStatus(vmId: host.vmId) == .running)

                try await service.shutdownVM(vmId: host.vmId)
                try await host.waitUntilStopped(service)
            }
            #expect(await realizer.counts().references == 1)
            try await service.deleteVM(vmId: host.vmId)
            #expect(await realizer.counts().references == 0)
        }
    }

    @Test("An inherited VMM that never started is replaced before boot")
    func interruptedRestart() async throws {
        try await withAgent { host, agent, item in
            let previous = FirecrackerClient(
                firecrackerBinaryPath: host.binary, socketDirectory: host.directory, logger: Logger(label: "previous"))
            // Stop at spawn, before even the boot source is installed.
            _ = try await previous.createVM(vmId: host.vmId)
            let service = host.service()
            try await agent.install(service, spec: host.spec, storagePath: host.directory)
            await agent.seedOrphan(vmId: host.vmId, spec: host.spec)
            #expect(try await agent.adoptVM(item([.adopt])) == .created)
            // The inherited process was never configured. Only a fresh
            // create can have sent it a boot source.
            #expect(FileManager.default.fileExists(atPath: host.binary + ".boot-source"))
            try await agent.reconcileBoot(item([.boot]))
            #expect(try await service.getVMStatus(vmId: host.vmId) == .running)
            try await agent.reconcileDelete(item([.delete]))
        }
    }

    @Test("reconciliation boots a VM again after its guest shut down")
    func reconciliationRestartsStoppedVM() async throws {
        try await withAgent { host, agent, item in
            let service = host.service()
            try await agent.install(service, spec: host.spec, storagePath: host.directory)
            try await agent.reconcileCreate(item([.create]))
            try await agent.reconcileBoot(item([.boot]))
            try await service.shutdownVM(vmId: host.vmId)
            try await host.waitUntilStopped(service)

            let presence = await agent.observedPresence()
            #expect(presence[host.vmId] == .managed(.shutdown))
            try await agent.reconcileBoot(item([.boot]))

            #expect(try await service.getVMStatus(vmId: host.vmId) == .running)
            try await agent.reconcileDelete(item([.delete]))
            #expect(await agent.managedVMs.isEmpty)
        }
    }

    @Test("a VM on local disks starts while Ceph does not answer, and a VM with a Ceph disk waits for it")
    func startsWithoutUnusedCeph() async throws {
        try await withAgent { host, agent, item in
            let ceph = SwitchableCeph(path: host.directory + "/ceph.raw")
            let service = host.service()
            try await agent.install(service, spec: host.spec, storagePath: host.directory, ceph: ceph)
            try await agent.reconcileCreate(item([.create]))
            let cephVolume = try await agent.addCephVolume(ceph)

            await ceph.setAnswering(false)
            #expect(await agent.observedVolumePresence() == nil)
            try await agent.reconcileBoot(item([.boot]))
            #expect(try await service.getVMStatus(vmId: host.vmId) == .running)
            #expect(await ceph.failedReads == 1)
            try await service.shutdownVM(vmId: host.vmId)
            try await host.waitUntilStopped(service)

            let mixed = DesiredVMState(
                vmId: UUID(uuidString: host.vmId)!, hypervisorType: .firecracker,
                spec: host.spec.withVolumes(host.spec.volumes.values + [cephVolume]),
                desiredStatus: .running, generation: 2)
            let boot = ReconcileWorkItem(
                kind: .vm, id: host.vmId, generation: 2, steps: [.boot], target: .vm(mixed))
            func expectWait(_ boot: ReconcileWorkItem) async throws {
                await #expect {
                    try await agent.reconcileBoot(boot)
                } throws: { error in
                    guard case ConvergenceError.sourceNotReady(let reason) = error else { return false }
                    return reason.contains(cephVolume.volumeID)
                }
                #expect(try await service.getVMStatus(vmId: host.vmId) == .shutdown)
            }
            try await expectWait(boot)

            await ceph.setAnswering(true)
            try await agent.reconcileBoot(boot)
            #expect(try await service.getVMStatus(vmId: host.vmId) == .running)
            try await service.shutdownVM(vmId: host.vmId)
            try await host.waitUntilStopped(service)

            // The Ceph disk is no longer wanted, but its detach has not run yet.
            await ceph.setAnswering(false)
            try await expectWait(item([.boot]))
            try await agent.reconcileDelete(item([.delete]))
        }
    }

    @Test("disks from before managed volumes are adopted while Ceph does not answer")
    func adoptsLocalDisksWithoutCeph() async throws {
        try await withHost { host in
            let agent = Agent(
                agentID: "local-adoption", webSocketURL: "wss://localhost/agent/ws",
                configuration: runtimeTestConfiguration(path: host.directory, volumeStoragePath: host.directory),
                logger: Logger(label: "local-adoption"))
            let ceph = SwitchableCeph(path: host.directory + "/ceph.raw")
            await ceph.setAnswering(false)
            let (local, desiredLocal) = await agent.installLocalStore(host.directory, ceph: ceph, spec: host.spec)
            let cephVolume = try await agent.addCephVolume(ceph)
            let desiredCeph = try #require(await agent.desiredVolumeStates[cephVolume.volumeID])

            await agent.prepareManagedVolumeInventory(
                from: [
                    DesiredVMState(
                        vmId: UUID(uuidString: host.vmId)!, hypervisorType: .qemu, spec: host.spec,
                        desiredStatus: .running, generation: 1)
                ], desiredVolumes: [desiredLocal, desiredCeph])

            #expect(await agent.volumeAdoptionFailures.isEmpty)
            #expect(try await Set(local.listVolumes().keys) == [desiredLocal.volumeID])
            #expect(await ceph.failedReads == 0)
            try await agent.eventLoopGroup.shutdownGracefully()
        }
    }

    @Test("a disk larger than its image grows after the VM is created, and the guest starts with the new size")
    func diskGrowsBeforeFirstBoot() async throws {
        try await withAgent { host, agent, item in
            let service = host.service()
            try await agent.install(service, spec: host.spec, storagePath: host.directory)
            try await agent.reconcileCreate(item([.create]))
            await agent.requestVolumeSize(4096, vmId: host.vmId)
            await #expect(throws: ConvergenceError.self) { try await agent.reconcileBoot(item([.boot])) }

            #expect(try await agent.attachedVolumeSteps(vmId: host.vmId, sizeBytes: 4096) == [.resize])
            try await agent.growVolume(vmId: host.vmId, to: 4096)
            #expect(try await agent.attachedVolumeSteps(vmId: host.vmId, sizeBytes: 4096) == [])
            try await agent.reconcileBoot(item([.boot]))

            #expect(try await service.getVMStatus(vmId: host.vmId) == .running)
            #expect(try String(contentsOfFile: host.binary + ".disk-size", encoding: .utf8) == "4096")
            await #expect(throws: ConvergenceError.self) { try await agent.growVolume(vmId: host.vmId, to: 8192) }
            try await agent.reconcileDelete(item([.delete]))
        }
    }

    @Test("an attached volume needs no steps unless it asks for I/O limits Firecracker cannot apply")
    func attachedVolumeConverges() async throws {
        try await withAgent { host, agent, item in
            let service = host.service()
            try await agent.install(service, spec: host.spec, storagePath: host.directory)
            try await agent.reconcileCreate(item([.create]))
            try await agent.reconcileBoot(item([.boot]))
            #expect(try await agent.attachedVolumeSteps(vmId: host.vmId) == [])
            #expect(
                try await agent.attachedVolumeSteps(vmId: host.vmId, limits: VolumeIOLimits(iopsTotal: 100))
                    == [.throttle])

            try await service.shutdownVM(vmId: host.vmId)
            try await host.waitUntilStopped(service)
            #expect(try await agent.attachedVolumeSteps(vmId: host.vmId) == [])
            try await agent.reconcileDelete(item([.delete]))
        }
    }

    @Test(
        "a restart that failed to build the new VMM succeeds on the next attempt",
        arguments: ReplacementFailure.allCases)
    fileprivate func restartRecoversFromFailedReplacement(_ failure: ReplacementFailure) async throws {
        try await withAgent { host, agent, item in
            let service = host.service()
            try await agent.install(service, spec: host.spec, storagePath: host.directory)
            try await agent.reconcileCreate(item([.create]))
            try await agent.reconcileBoot(item([.boot]))
            try await service.shutdownVM(vmId: host.vmId)
            try await host.waitUntilStopped(service)

            let hidden = host.binary + ".hidden"
            let refusal = host.binary + ".refuse"
            switch failure {
            case .spawn: try FileManager.default.moveItem(atPath: host.binary, toPath: hidden)
            case .configuration: #expect(FileManager.default.createFile(atPath: refusal, contents: nil))
            }
            for _ in 1...2 {
                await #expect(throws: (any Error).self) { try await agent.reconcileBoot(item([.boot])) }
                #expect(await agent.observedPresence()[host.vmId] == .managed(.shutdown))
            }
            switch failure {
            case .spawn: try FileManager.default.moveItem(atPath: hidden, toPath: host.binary)
            case .configuration: try FileManager.default.removeItem(atPath: refusal)
            }
            try await agent.reconcileBoot(item([.boot]))

            #expect(try await service.getVMStatus(vmId: host.vmId) == .running)
            try await agent.reconcileDelete(item([.delete]))
            #expect(await agent.managedVMs.isEmpty)
        }
    }

    @Test("deleting an orphan keeps no process that this agent could not re-adopt")
    func orphanDeleteKillsUnreachableProcess() async throws {
        try await withAgent { host, agent, item in
            let vmm = try host.startUnreachableVMM()
            defer { vmm.terminate() }
            try await agent.install(host.service(), spec: host.spec, storagePath: host.directory)
            await agent.seedOrphan(vmId: host.vmId, spec: host.spec)

            try await agent.reconcileDelete(item([.delete]))

            try await host.expectKilled(vmm)
            #expect(await agent.orphanedVMs.isEmpty)
        }
    }

    private typealias MakeItem = @Sendable ([ReconcileStep]) -> ReconcileWorkItem

    private func withAgent(_ body: (Host, Agent, MakeItem) async throws -> Void) async throws {
        try await withHost { host in
            let agent = Agent(
                agentID: "firecracker-restart", webSocketURL: "wss://localhost/agent/ws",
                configuration: runtimeTestConfiguration(
                    path: host.directory, volumeStoragePath: host.directory, hypervisorType: .firecracker,
                    hostMemoryReserveBytes: 0),
                logger: Logger(label: "firecracker-restart"))
            let desired = DesiredVMState(
                vmId: UUID(uuidString: host.vmId)!, hypervisorType: .firecracker, spec: host.spec,
                desiredStatus: .running, generation: 1)
            do {
                try await body(host, agent) { steps in
                    ReconcileWorkItem(
                        kind: .vm, id: desired.vmID, generation: 1, steps: steps, target: .vm(desired))
                }
                try await agent.eventLoopGroup.shutdownGracefully()
            } catch {
                try? await agent.eventLoopGroup.shutdownGracefully()
                throw error
            }
        }
    }

    private func withHost(_ body: (Host) async throws -> Void) async throws {
        let host = try Host()
        defer { try? FileManager.default.removeItem(atPath: host.directory) }
        try await body(host)
    }

    private struct Host {
        // Short, because a Unix socket path is limited to 107 bytes.
        let directory = "/tmp/fc-svc-\(UUID().uuidString.prefix(8))"
        let vmId = UUID().uuidString
        let spec: VMSpec
        var binary: String { directory + "/firecracker" }
        var socketPath: String { FirecrackerClient.socketPath(socketDirectory: directory, vmId: vmId) }

        init() throws {
            try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
            let disk = directory + "/root.raw"
            #expect(FileManager.default.createFile(atPath: disk, contents: Data()))
            spec = VMSpec(
                cpus: 1, memoryBytes: 256 * 1024 * 1024,
                boot: .directKernel(kernel: "/kernel", initramfs: nil, cmdline: nil),
                volumes: [
                    VolumeSpec(
                        volumeId: UUID(), deviceName: .disk(0),
                        attachment: .file(path: disk, format: .raw), bootOrder: 0)
                ])
            // Another process writes the binary. A test that forks while this one
            // holds it open for writing makes executing it fail with ETXTBSY.
            let script = directory + "/firecracker.py"
            try fakeFirecrackerScript.write(toFile: script, atomically: true, encoding: .utf8)
            let install = try Process.run(
                URL(fileURLWithPath: "/usr/bin/install"), arguments: ["-m", "755", script, binary])
            install.waitUntilExit()
            #expect(install.terminationStatus == 0)
        }

        func service(
            realizer: CountingFirecrackerDiskRealizer = CountingFirecrackerDiskRealizer()
        ) -> FirecrackerService {
            FirecrackerService(
                logger: Logger(label: "firecracker-evidence"), diskRealizer: realizer,
                vmStoragePath: directory, firecrackerBinaryPath: binary, socketDirectory: directory)
        }

        /// A process with a VMM's exact arguments that serves no API.
        func startUnreachableVMM() throws -> Process {
            let vmm = Process()
            vmm.executableURL = URL(fileURLWithPath: "/bin/sh")
            vmm.arguments = [
                "-c", "while :; do sleep 0.1; done",
                "firecracker", "--api-sock", socketPath, "--id", vmId,
            ]
            try vmm.run()
            return vmm
        }

        func expectKilled(_ vmm: Process) async throws {
            let deadline = ContinuousClock.now + .seconds(2)
            while vmm.isRunning, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(20))
            }
            try #require(!vmm.isRunning, "the process outlived the delete")
            #expect(vmm.terminationReason == .uncaughtSignal)
        }

        func waitUntilStopped(_ service: FirecrackerService) async throws {
            let deadline = ContinuousClock.now + .seconds(10)
            while (try? await service.getVMStatus(vmId: vmId)) != .shutdown {
                try #require(ContinuousClock.now < deadline, "the VM never read as stopped")
                try await Task.sleep(for: .milliseconds(50))
            }
        }
    }
}

extension Agent {
    fileprivate func install(
        _ service: FirecrackerService, spec: VMSpec, storagePath: String, ceph: (any CephStorageBackend)? = nil
    ) async throws {
        let backend = MockStorageBackend(logger: logger, volumeStoragePath: storagePath)
        storageBackend = backend
        storageBackends = StorageBackendRegistry(
            local: backend, makeCeph: { _ in ceph ?? { fatalError("unexpected Ceph volume") }() })
        hypervisorServices[.firecracker] = service
        let volume = try #require(spec.volumes.values.first)
        let volumeId = try #require(UUID(uuidString: volume.volumeID))
        let attachment = try await backend.createVolume(
            volumeId: volume.volumeID, sizeBytes: 1024, format: .raw)
        // The mock records volumes without creating files.
        let path = try FirecrackerDiskAttachment.hostPath(for: attachment)
        try FileManager.default.createDirectory(
            at: URL(fileURLWithPath: path).deletingLastPathComponent(), withIntermediateDirectories: true)
        #expect(FileManager.default.createFile(atPath: path, contents: Data()))
        desiredVolumeStates[volume.volumeID] = DesiredVolumeState(
            volumeId: volumeId, desiredStatus: .present, generation: 1, sizeBytes: 1024, format: "raw")
    }

    /// A store without the VM's disk, and the managed volume that disk is meant to become.
    fileprivate func installLocalStore(
        _ path: String, ceph: any CephStorageBackend, spec: VMSpec
    ) -> (FileSystemStorageBackend, DesiredVolumeState) {
        let store = FileSystemStorageBackend(logger: logger, volumeStoragePath: path + "/volumes", imageSource: nil)
        storageBackend = store
        storageBackends = StorageBackendRegistry(local: store, makeCeph: { _ in ceph })
        let desired = DesiredVolumeState(
            volumeId: UUID(uuidString: spec.volumes.values[0].volumeID)!, desiredStatus: .present, generation: 1,
            sizeBytes: 1024, format: "raw")
        return (store, desired)
    }

    /// A volume in a Ceph pool that this host is told to hold.
    fileprivate func addCephVolume(_ ceph: SwitchableCeph) throws -> VolumeSpec {
        let id = UUID()
        #expect(
            FileManager.default.createFile(
                atPath: try FirecrackerDiskAttachment.hostPath(for: ceph.attachment), contents: Data()))
        desiredVolumeStates[id.uuidString] = DesiredVolumeState(
            volumeId: id, desiredStatus: .present, generation: 1, sizeBytes: 1024, format: "raw",
            storage: .ceph(
                CephVolumeStorage(
                    clusterId: UUID(), fsid: UUID().uuidString, pool: "strato", namespace: "p1",
                    clientName: "client.p1", monEndpoints: ["v2:127.0.0.1:3300"], credentialId: UUID(),
                    keyring: "unused", messengerMode: .secure)))
        return VolumeSpec(volumeId: id, deviceName: .disk(1), attachment: ceph.attachment)
    }

    /// What the planner makes of the VM's boot volume as this agent observes it.
    fileprivate func attachedVolumeSteps(
        vmId: String, sizeBytes: Int64 = 1024, limits: VolumeIOLimits? = nil
    ) async throws -> [ReconcileStep] {
        let volume = try #require(managedVMs[vmId]?.spec.volumes.values.first)
        let presence = try #require(await observedVolumePresence()?[volume.volumeID])
        guard case .managed(let facts) = presence else {
            Issue.record("the volume is not managed")
            return []
        }
        let desired = try attachedVolume(volume.volumeID, vmId: vmId, sizeBytes: sizeBytes, limits: limits)
        return Reconciler.volumeSteps(desired: desired, observed: facts)
    }

    private func attachedVolume(
        _ volumeId: String, vmId: String, sizeBytes: Int64, limits: VolumeIOLimits? = nil
    ) throws -> DesiredVolumeState {
        DesiredVolumeState(
            volumeId: try #require(UUID(uuidString: volumeId)), desiredStatus: .present, generation: 1,
            sizeBytes: sizeBytes, format: "raw",
            attachment: DesiredVolumeAttachment(vmId: try #require(UUID(uuidString: vmId)), deviceName: .disk(0)),
            ioLimits: limits)
    }

    fileprivate func requestVolumeSize(_ sizeBytes: Int64, vmId: String) {
        for volume in managedVMs[vmId]?.spec.volumes.values ?? [] {
            desiredVolumeStates[volume.volumeID]?.sizeBytes = sizeBytes
        }
    }

    fileprivate func growVolume(vmId: String, to sizeBytes: Int64) async throws {
        let volume = try #require(managedVMs[vmId]?.spec.volumes.values.first)
        let desired = try attachedVolume(volume.volumeID, vmId: vmId, sizeBytes: sizeBytes)
        try await performVolume(
            .resize,
            item: ReconcileWorkItem(
                kind: .volume, id: volume.volumeID, generation: 1, steps: [.resize], target: .volume(desired)))
        // The mock records the new size without touching the file.
        #expect(truncate(try FirecrackerDiskAttachment.hostPath(for: volume.attachment), off_t(sizeBytes)) == 0)
    }

    fileprivate func seedOrphan(vmId: String, spec: VMSpec) {
        orphanedVMs[vmId] = VMManifestEntry(hypervisorType: .firecracker, spec: spec)
    }
}
#endif
