import Foundation
import Logging
import Synchronization
import Testing
import StratoAgentTestSupport
import StratoShared

@testable import StratoAgentCore

/// Records qemu-img invocations and replays scripted results, so the backend's
/// full decision logic (path layout, copy vs convert, argument construction)
/// is exercised without qemu-img installed.
private actor SubprocessRecorder {
    struct Invocation: Sendable {
        let executable: String
        let arguments: [String]
    }

    private(set) var invocations: [Invocation] = []
    /// Results keyed by the qemu-img subcommand (first argument); unknown
    /// subcommands succeed with empty output.
    private var results: [String: ProcessResult] = [:]
    /// When set, an `info` that does not force-share fails the way qemu-img
    /// does against an image a running QEMU holds open (STR-193).
    ///
    /// Scoped to `info` on purpose, matching qemu-img 10.1: `create -b` opens
    /// the backing file read-only and takes no conflicting lock, so a snapshot
    /// overlay over a live volume needs no `-U` of its own — only the format
    /// detection ahead of it does.
    private var imageIsHeldByAnotherProcess = false
    private var snapshotBytes = qcow2Image
    private var cancelAfterConversion = false

    func truncateSnapshot() { snapshotBytes.removeLast() }
    func cancelConversion() { cancelAfterConversion = true }

    private var replacement: (String, Data)?

    func replaceBeforeProbe(path: String, bytes: Data) { replacement = (path, bytes) }

    func stub(subcommand: String, result: ProcessResult) {
        results[subcommand] = result
    }

    /// Simulates a live hypervisor holding the image's write lock.
    func holdImageLock() {
        imageIsHeldByAnotherProcess = true
    }

    func record(executable: URL, arguments: [String]) -> ProcessResult {
        invocations.append(Invocation(executable: executable.path, arguments: arguments))
        if arguments.first == "info", let (path, bytes) = replacement {
            try? bytes.write(to: URL(fileURLWithPath: path), options: .atomic)
            replacement = nil
        }
        if imageIsHeldByAnotherProcess, arguments.first == "info", !arguments.contains("-U") {
            return ProcessResult(
                terminationStatus: 1,
                standardOutput: Data(),
                standardError: Data(
                    """
                    qemu-img: Could not open 'volume.qcow2': Failed to get shared "write" lock
                    Is another process using the image [volume.qcow2]?
                    """.utf8))
        }
        let result =
            results[arguments.first ?? ""]
            ?? ProcessResult(terminationStatus: 0, standardOutput: Data(), standardError: Data())
        // Mirror qemu-img's side effect: a successful `convert` or `create`
        // produces its output file, which the backend then publishes with an
        // atomic rename.
        //
        // Locating that file needs care. `qemu-img create` puts it last for a
        // snapshot overlay (`create -f qcow2 -b <base> -F <fmt> <out>`) but
        // second-to-last for a sized volume (`create -f raw <out> <bytes>`), so
        // the size argument is what discriminates. Reading the wrong slot wrote
        // a file named after the *backing format* into the test's working
        // directory — which is how `agent/raw` got committed.
        if result.terminationStatus == 0, let subcommand = arguments.first,
            subcommand == "convert" || subcommand == "create"
        {
            let output: String? =
                (subcommand == "create" && Int64(arguments.last ?? "") != nil)
                ? (arguments.count >= 2 ? arguments[arguments.count - 2] : nil)
                : arguments.last
            if let output {
                let snapshotCopy = subcommand == "convert" && arguments.contains { $0.contains("/snapshots/") }
                let bytes = snapshotCopy ? snapshotBytes : Data("\(subcommand)d-bytes".utf8)
                FileManager.default.createFile(atPath: output, contents: bytes)
                if cancelAfterConversion && subcommand == "convert" {
                    withUnsafeCurrentTask { $0?.cancel() }
                }
            }
        }
        return result
    }
}

private func imageInfoJSON(
    format: String,
    virtualSize: Int64 = 1_073_741_824,
    actualSize: Int64 = 313_460
) -> ProcessResult {
    let json = """
        {"filename": "img", "format": "\(format)", "virtual-size": \(virtualSize), "actual-size": \(actualSize)}
        """
    return ProcessResult(terminationStatus: 0, standardOutput: Data(json.utf8), standardError: Data())
}

/// The smallest qcow2 file an import accepts: a version 3 header that names no
/// other file. Imports are read as what their own first bytes say they are.
private let qcow2Image: Data = {
    var bytes = [UInt8](repeating: 0, count: 512)
    bytes.replaceSubrange(0..<4, with: [0x51, 0x46, 0x49, 0xFB])
    bytes[7] = 3; bytes[23] = 9; bytes[103] = 104
    return Data(bytes)
}()

private struct StaticImageSource: ImageSource {
    let path: String
    func localImagePath(for imageInfo: ImageInfo, kind: ArtifactKind) async throws -> String { path }
}

/// Deterministically models the observed Foundation boundary: read the real
/// entries, remove one, then emit the observed Cocoa wrapper instead of relying
/// on scheduler timing to make the native call fail.
private final class DisappearingVolumeEnumerator: Sendable {
    private let disappearingDirectory: String

    init(disappearingDirectory: String) {
        self.disappearingDirectory = disappearingDirectory
    }

    func contents(atPath path: String) throws -> [String] {
        let entries = try FileManager.default.contentsOfDirectory(atPath: path)
        guard FileManager.default.fileExists(atPath: disappearingDirectory) else { return entries }

        try FileManager.default.removeItem(atPath: disappearingDirectory)
        throw NSError(
            domain: NSCocoaErrorDomain,
            code: NSFileReadUnknownError,
            userInfo: [NSUnderlyingErrorKey: POSIXError(.ENOENT)])
    }
}

/// A wrapped I/O failure has the same Cocoa surface as the disappearing-entry
/// race, but its underlying cause is store-level and must remain fatal.
private struct FailingVolumeEnumerator: Sendable {
    func contents(atPath path: String) throws -> [String] {
        throw NSError(
            domain: NSCocoaErrorDomain,
            code: NSFileReadUnknownError,
            userInfo: [NSUnderlyingErrorKey: POSIXError(.EIO)])
    }
}

private final class TemporarilyFailingVolumeRemover: Sendable {
    private let failuresRemaining = Mutex(2)
    private let rejectedVolumeDirectory: String

    init(rejectedVolumeDirectory: String) {
        self.rejectedVolumeDirectory = rejectedVolumeDirectory
    }

    func remove(atPath path: String) throws {
        let shouldFail = failuresRemaining.withLock { remaining in
            guard path == rejectedVolumeDirectory, remaining > 0 else { return false }
            remaining -= 1
            return true
        }
        if shouldFail { throw POSIXError(.EIO) }
        try FileManager.default.removeItem(atPath: path)
    }
}

private func makeImageInfo() -> ImageInfo {
    ImageInfo(
        imageId: UUID(),
        projectId: UUID(),
        architecture: .x86_64,
        artifacts: [
            ArtifactInfo(
                kind: .diskImage, filename: "debian.qcow2",
                checksum: String(repeating: "a", count: 64), size: 1024,
                downloadURL: "http://localhost:8080/images/x?artifact=disk-image")
        ]
    )
}

@Suite("FileSystemStorageBackend")
struct FileSystemStorageBackendTests {
    private func makeBackend(
        root: String,
        recorder: SubprocessRecorder,
        imageSource: (any ImageSource)? = nil,
        enumerateVolumeStore: @escaping @Sendable (String) throws -> [String] = {
            try FileManager.default.contentsOfDirectory(atPath: $0)
        },
        copyItem: @escaping @Sendable (String, String) throws -> Void = {
            try FileManager.default.copyItem(atPath: $0, toPath: $1)
        },
        removeItem: @escaping @Sendable (String) throws -> Void = {
            try FileManager.default.removeItem(atPath: $0)
        },
        freeDiskSpace: @escaping @Sendable (String) -> Int64? = { _ in Int64.max },
        publishItem: @escaping @Sendable (String, String) throws -> Void = {
            try DurableFileWriter().publish(stagingPath: $0, to: $1)
        }
    ) -> FileSystemStorageBackend {
        FileSystemStorageBackend(
            logger: Logger(label: "test"),
            volumeStoragePath: root,
            qemuImgPath: "/fake/qemu-img",
            imageSource: imageSource,
            enumerateVolumeStore: enumerateVolumeStore,
            copyItem: copyItem,
            removeItem: removeItem,
            freeDiskSpace: freeDiskSpace,
            publishItem: publishItem,
            runSubprocess: { executable, arguments, _ in
                await recorder.record(executable: executable, arguments: arguments)
            }
        )
    }

    @Test(arguments: [DiskFormat.qcow2, .raw])
    func createVolumeUsesCanonicalLayoutAndCreateArgs(format: DiskFormat) async throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let recorder = SubprocessRecorder()
        let backend = makeBackend(root: root, recorder: recorder)

        let attachment = try await backend.createVolume(volumeId: "vol-1", sizeBytes: 42, format: format)

        let path = "\(root)/vol-1/volume.\(format.fileExtension)"
        #expect(attachment == .file(path: path, format: format))
        let invocations = await recorder.invocations
        #expect(invocations.count == 1)
        #expect(invocations[0].executable == "/fake/qemu-img")
        // Written to a staging path and published with a rename, so the
        // canonical path only ever holds a finished volume (STR-148).
        #expect(invocations[0].arguments.prefix(3) == ["create", "-f", format.protocolValue])
        #expect(invocations[0].arguments[3].hasPrefix(path + ".partial."))
        #expect(invocations[0].arguments.last == "42")
        // The backend owns the layout: the volume directory holds the volume
        // and nothing that was staged.
        #expect(
            try FileManager.default.contentsOfDirectory(atPath: "\(root)/vol-1") == ["volume.\(format.fileExtension)"])
    }

    #if os(Linux)
    @Test("QEMU block capabilities probe the backing filesystem and exact direct-I/O mode")
    func qemuBlockCapabilityProbes() async throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let volumePath = "\(root)/volume.qcow2"
        FileManager.default.createFile(
            atPath: volumePath, contents: Data(repeating: 0, count: 4096))
        let recorder = SubprocessRecorder()
        let backend = makeBackend(root: root, recorder: recorder)

        let capabilities = await backend.qemuBlockCapabilities(
            for: .file(path: volumePath, format: .qcow2))

        #expect(capabilities.discardSupported)
        #expect(capabilities.directIOSupported)
        let invocations = await recorder.invocations
        let holePunch = try #require(
            invocations.first { $0.executable == "/usr/bin/fallocate" })
        #expect(
            Array(holePunch.arguments.dropLast())
                == ["--keep-size", "--punch-hole", "--offset", "0", "--length", "4096"])
        let direct = try #require(
            invocations.first { $0.arguments.first == "bench" })
        #expect(direct.executable == "/fake/qemu-img")
        #expect(
            direct.arguments
                == [
                    "bench", "-c", "1", "-d", "1", "-f", "qcow2",
                    "-i", "io_uring", "-t", "none", "-s", "512", volumePath,
                ])
        #expect(
            try FileManager.default.contentsOfDirectory(atPath: root)
                .allSatisfy { !$0.hasPrefix(".strato-discard-probe-") })
    }

    @Test("A rejected direct-I/O probe is a reasoned capability fallback")
    func qemuBlockDirectIOFallback() async throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let volumePath = "\(root)/volume.raw"
        FileManager.default.createFile(
            atPath: volumePath, contents: Data(repeating: 0, count: 4096))
        let recorder = SubprocessRecorder()
        await recorder.stub(
            subcommand: "bench",
            result: ProcessResult(
                terminationStatus: 1, standardOutput: Data(), standardError: Data()))
        let backend = makeBackend(root: root, recorder: recorder)

        let capabilities = await backend.qemuBlockCapabilities(
            for: .file(path: volumePath, format: .raw))

        #expect(capabilities.discardSupported)
        #expect(!capabilities.directIOSupported)
        #expect(capabilities.directIOUnavailableReason?.contains("exit 1") == true)
    }
    #else
    @Test("QEMU file optimizations fail closed away from Linux hypervisor hosts")
    func qemuBlockCapabilitiesAreLinuxOnly() async throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let recorder = SubprocessRecorder()
        let backend = makeBackend(root: root, recorder: recorder)

        let capabilities = await backend.qemuBlockCapabilities(
            for: .file(path: "\(root)/volume.qcow2", format: .qcow2))

        #expect(!capabilities.discardSupported)
        #expect(!capabilities.directIOSupported)
        #expect(capabilities.discardUnavailableReason?.contains("Linux") == true)
        #expect(capabilities.directIOUnavailableReason?.contains("Linux") == true)
        #expect(await recorder.invocations.isEmpty)
    }
    #endif

    @Test func adoptsHistoricalDiskByIdentityAndDeletesBothLinks() async throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let legacyPath = "\(root)/legacy-vm-disk.qcow2"
        let bytes = Data("guest-changed-bytes".utf8)
        FileManager.default.createFile(atPath: legacyPath, contents: bytes)
        let volumeId = UUID().uuidString
        let backend = makeBackend(root: root, recorder: SubprocessRecorder())

        let adopted = try await backend.adoptVolume(
            volumeId: volumeId, existingPath: legacyPath, format: .qcow2)

        #expect(adopted.filePath == "\(root)/\(volumeId)/volume.qcow2")
        #expect(FileManager.default.contents(atPath: adopted.filePath) == bytes)
        #expect(FileManager.default.contents(atPath: legacyPath) == bytes)
        #expect(try await backend.listVolumes()[volumeId] == adopted)

        try await backend.deleteVolume(volumeId: volumeId)
        #expect(!FileManager.default.fileExists(atPath: adopted.filePath))
        #expect(!FileManager.default.fileExists(atPath: legacyPath))
    }

    @Test("Failed restore staging leaves both names of an adopted disk intact", arguments: ["convert", "resize"])
    func failedRestorePreservesAdoptedDisk(failingStep: String) async throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let recorder = SubprocessRecorder()
        await recorder.stub(subcommand: "info", result: imageInfoJSON(format: "qcow2", virtualSize: 4096))
        let backend = makeBackend(root: root, recorder: recorder)
        let legacyPath = "\(root)/legacy-vm-disk.qcow2"
        let original = Data("original".utf8)
        try original.write(to: URL(fileURLWithPath: legacyPath))
        let id = UUID().uuidString
        let disk = try await backend.adoptVolume(volumeId: id, existingPath: legacyPath, format: .qcow2)
        _ = try await backend.createSnapshot(volumeId: id, snapshotId: "snap", attachment: disk)
        await recorder.stub(
            subcommand: failingStep,
            result: ProcessResult(
                terminationStatus: 1, standardOutput: Data(), standardError: Data("I/O error".utf8)))

        await #expect(throws: StorageBackendError.self) {
            try await backend.restoreSnapshot(
                volumeId: id, snapshotId: "snap", attachment: disk, sizeBytes: 8192, generation: 1)
        }

        #expect(try await backend.restoredGeneration(volumeId: id) == 0)
        #expect(FileManager.default.contents(atPath: disk.filePath) == original)
        #expect(FileManager.default.contents(atPath: legacyPath) == original)
    }

    @Test("A failed publication reconnects both names before or after rename", arguments: [false, true])
    func failedRestorePublicationPreservesBothNames(afterRename: Bool) async throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let recorder = SubprocessRecorder()
        await recorder.stub(subcommand: "info", result: imageInfoJSON(format: "qcow2", virtualSize: 4096))
        let backend = makeBackend(
            root: root, recorder: recorder,
            publishItem: { staged, path in
                if path.hasSuffix("/volume.qcow2") {
                    if afterRename { try DurableFileWriter().publish(stagingPath: staged, to: path) }
                    throw POSIXError(.EIO)
                }
                try DurableFileWriter().publish(stagingPath: staged, to: path)
            })
        let id = UUID().uuidString
        let legacyPath = "\(root)/legacy-vm-disk.qcow2"
        let original = Data("original".utf8)
        try original.write(to: URL(fileURLWithPath: legacyPath))
        let disk = try await backend.adoptVolume(volumeId: id, existingPath: legacyPath, format: .qcow2)
        let snapshot = try await backend.createSnapshot(volumeId: id, snapshotId: "snap", attachment: disk)
        let restored = try #require(FileManager.default.contents(atPath: snapshot))
        let expected = afterRename ? restored : original

        await #expect(throws: POSIXError.self) {
            try await backend.restoreSnapshot(
                volumeId: id, snapshotId: "snap", attachment: disk, sizeBytes: 4096, generation: 1)
        }

        #expect(try await backend.restoredGeneration(volumeId: id) == 0)
        #expect(FileManager.default.contents(atPath: disk.filePath) == expected)
        #expect(FileManager.default.contents(atPath: legacyPath) == expected)
    }

    @Test("Restoring an adopted disk updates only a link that still belongs to the VM", arguments: [false, true])
    func restoreRespectsReplacedLegacyPath(replaced: Bool) async throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let recorder = SubprocessRecorder()
        await recorder.stub(subcommand: "info", result: imageInfoJSON(format: "qcow2", virtualSize: 4096))
        let backend = makeBackend(root: root, recorder: recorder)
        let id = UUID().uuidString
        let legacyPath = "\(root)/legacy-vm-disk.qcow2"
        try Data("original".utf8).write(to: URL(fileURLWithPath: legacyPath))
        let disk = try await backend.adoptVolume(volumeId: id, existingPath: legacyPath, format: .qcow2)
        let snapshot = try await backend.createSnapshot(volumeId: id, snapshotId: "snap", attachment: disk)
        let restored = try #require(FileManager.default.contents(atPath: snapshot))
        let replacement = Data("operator replacement".utf8)
        if replaced { try replacement.write(to: URL(fileURLWithPath: legacyPath), options: .atomic) }

        try await backend.restoreSnapshot(
            volumeId: id, snapshotId: "snap", attachment: disk, sizeBytes: 4096, generation: 1)

        #expect(try await backend.restoredGeneration(volumeId: id) == 1)
        #expect(FileManager.default.contents(atPath: disk.filePath) == restored)
        #expect(FileManager.default.contents(atPath: legacyPath) == (replaced ? replacement : restored))
        try await backend.deleteVolume(volumeId: id)
        #expect(FileManager.default.fileExists(atPath: legacyPath) == replaced)
    }

    @Test(
        arguments: [
            ("qemu-img: vol: No space left on device", .blocked),
            ("qemu-img: vol: Permission denied", .permanent),
            ("qemu-img: vol: something else", .transient),
        ] as [(String, FailureClassification)])
    func qemuImgFailureIsClassifiedByItsOutput(output: String, classification: FailureClassification) async throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let recorder = SubprocessRecorder()
        await recorder.stub(
            subcommand: "create",
            result: ProcessResult(
                terminationStatus: 1, standardOutput: Data(), standardError: Data(output.utf8)))
        let backend = makeBackend(root: root, recorder: recorder)

        let error = await #expect(throws: StorageBackendError.self) {
            _ = try await backend.createVolume(volumeId: "vol-1", sizeBytes: 42, format: .qcow2)
        }

        #expect(error?.failureClassification == classification)
        #expect(error?.localizedDescription.contains(output) == true)
    }

    @Test func qemuImgSpawnFailureIsClassifiedWithInstallHint() async throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(atPath: root) }
        struct SpawnError: Error {}
        let backend = FileSystemStorageBackend(
            logger: Logger(label: "test"),
            volumeStoragePath: root,
            qemuImgPath: "/nonexistent/qemu-img",
            imageSource: nil,
            runSubprocess: { _, _, _ in throw SpawnError() }
        )

        do {
            _ = try await backend.createVolume(volumeId: "vol-1", sizeBytes: 42, format: .qcow2)
            Issue.record("expected createVolume to throw")
        } catch let error as StorageBackendError {
            #expect(error.failureClassification == .permanent)
            guard case .hostMisconfiguration(let reason) = error else {
                Issue.record("expected hostMisconfiguration, got \(error)")
                return
            }
            #expect(reason.contains("qemu-utils"))
            #expect(reason.contains("/nonexistent/qemu-img"))
        }
    }

    @Test(arguments: [UInt64(1) << 2, UInt64(1) << 63])
    func importRejectsUnsafeMetadataBeforeQemu(features: UInt64) async throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(atPath: root) }
        var bytes = [UInt8](repeating: 0, count: 512)
        bytes.replaceSubrange(0..<4, with: [0x51, 0x46, 0x49, 0xFB])
        bytes[7] = 3; bytes[23] = 9; bytes[103] = 104
        for index in 0..<8 { bytes[72 + index] = UInt8(truncatingIfNeeded: features >> ((7 - index) * 8)) }
        let source = "\(root)/unsafe.qcow2"
        try Data(bytes).write(to: URL(fileURLWithPath: source))
        let recorder = SubprocessRecorder()
        let backend = makeBackend(root: root, recorder: recorder, imageSource: StaticImageSource(path: source))
        let target = "\(root)/target.qcow2"
        await #expect(throws: StorageBackendError.self) {
            try await backend.materializeDisk(at: target, from: makeImageInfo(), format: .qcow2)
        }
        #expect(await recorder.invocations.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: target))
    }

    @Test func materializeDiskCopiesWhenFormatsMatch() async throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let sourcePath = "\(root)/cached-image.qcow2"
        var bytes = [UInt8](repeating: 0, count: 512)
        bytes.replaceSubrange(0..<4, with: [0x51, 0x46, 0x49, 0xFB])
        bytes[7] = 3; bytes[23] = 9; bytes[103] = 104
        try Data(bytes).write(to: URL(fileURLWithPath: sourcePath))

        let recorder = SubprocessRecorder()
        await recorder.stub(subcommand: "info", result: imageInfoJSON(format: "qcow2"))
        await recorder.replaceBeforeProbe(path: sourcePath, bytes: Data([0x51, 0x46, 0x49, 0xFB]))
        let backend = makeBackend(
            root: root, recorder: recorder, imageSource: StaticImageSource(path: sourcePath))

        let target = "\(root)/vms/vm-1/disk.qcow2"
        let attachment = try await backend.materializeDisk(at: target, from: makeImageInfo(), format: .qcow2)

        #expect(attachment == .file(path: target, format: .qcow2))
        // Same format: plain copy, no qemu-img convert.
        let subcommands = await recorder.invocations.map { $0.arguments.first }
        #expect(!subcommands.contains("convert"))
        #expect(FileManager.default.contents(atPath: target) == Data(bytes))
    }

    @Test(arguments: [true, false])
    func materializeDiskENOSPCIsBlocked(whileCopying: Bool) async throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let sourcePath = "\(root)/cached-image.qcow2"
        FileManager.default.createFile(atPath: sourcePath, contents: qcow2Image)

        let recorder = SubprocessRecorder()
        await recorder.stub(subcommand: "info", result: imageInfoJSON(format: "qcow2"))
        let backend = makeBackend(
            root: root, recorder: recorder, imageSource: StaticImageSource(path: sourcePath),
            copyItem: { source, target in
                if whileCopying { throw POSIXError(.ENOSPC) }
                try FileManager.default.copyItem(atPath: source, toPath: target)
            },
            publishItem: { stagingPath, _ in
                throw DurableFileWriteError(
                    operation: "synchronize", path: stagingPath, errorNumber: ENOSPC)
            })
        let target = "\(root)/vms/vm-full/disk.qcow2"

        let error = await #expect(throws: StorageBackendError.self) {
            _ = try await backend.materializeDisk(at: target, from: makeImageInfo(), format: .qcow2)
        }
        guard case .insufficientDiskSpace = error else {
            Issue.record("expected insufficientDiskSpace, got \(String(describing: error))")
            return
        }
        #expect(error?.failureClassification == .blocked)
        // Neither the disk nor what was staged for it is left.
        #expect(try FileManager.default.contentsOfDirectory(atPath: "\(root)/vms/vm-full").isEmpty)
    }

    @Test func materializeDiskCopiesReadOnlySource() async throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let sourcePath = "\(root)/cached-image.qcow2"
        FileManager.default.createFile(
            atPath: sourcePath, contents: qcow2Image)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o444], ofItemAtPath: sourcePath)

        let recorder = SubprocessRecorder()
        await recorder.stub(subcommand: "info", result: imageInfoJSON(format: "qcow2"))
        let backend = makeBackend(
            root: root, recorder: recorder, imageSource: StaticImageSource(path: sourcePath))

        let target = "\(root)/vms/vm-read-only/disk.qcow2"
        let attachment = try await backend.materializeDisk(
            at: target, from: makeImageInfo(), format: .qcow2)

        #expect(attachment.filePath == target)
        #expect(FileManager.default.contents(atPath: target) == qcow2Image)
        let mode = try FileManager.default.attributesOfItem(atPath: target)[.posixPermissions] as? NSNumber
        #expect(mode?.int16Value == 0o444)
    }

    @Test func materializeDiskConvertsWhenFormatsDiffer() async throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let sourcePath = "\(root)/cached-image.qcow2"
        FileManager.default.createFile(atPath: sourcePath, contents: qcow2Image)

        let recorder = SubprocessRecorder()
        await recorder.stub(subcommand: "info", result: imageInfoJSON(format: "qcow2"))
        let backend = makeBackend(
            root: root, recorder: recorder, imageSource: StaticImageSource(path: sourcePath))

        let target = "\(root)/vms/vm-1/rootfs.raw"
        let attachment = try await backend.materializeDisk(at: target, from: makeImageInfo(), format: .raw)

        #expect(attachment.fileFormat == .raw)
        // The conversion writes to a staging path, then publishes via rename.
        let convert = await recorder.invocations.first { $0.arguments.first == "convert" }
        #expect(convert?.arguments.prefix(5) == ["convert", "-f", "qcow2", "-O", "raw"])
        let inspected = try #require(await recorder.invocations.first { $0.arguments.first == "info" }?.arguments.last)
        #expect(inspected != sourcePath)
        #expect(convert?.arguments.dropLast().last == inspected)
        #expect(convert?.arguments.last?.hasPrefix("\(target).partial.") == true)
        #expect(try FileManager.default.contentsOfDirectory(atPath: "\(root)/vms/vm-1") == ["rootfs.raw"])
    }

    @Test func materializeDiskFailedConversionLeavesNoDisk() async throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let sourcePath = "\(root)/cached-image.qcow2"
        FileManager.default.createFile(atPath: sourcePath, contents: qcow2Image)

        let recorder = SubprocessRecorder()
        await recorder.stub(subcommand: "info", result: imageInfoJSON(format: "qcow2"))
        await recorder.stub(
            subcommand: "convert",
            result: ProcessResult(
                terminationStatus: 1, standardOutput: Data(), standardError: Data("no space".utf8)))
        let backend = makeBackend(
            root: root, recorder: recorder, imageSource: StaticImageSource(path: sourcePath))

        let target = "\(root)/vms/vm-1/rootfs.raw"
        await #expect(throws: StorageBackendError.self) {
            _ = try await backend.materializeDisk(at: target, from: makeImageInfo(), format: .raw)
        }
        // Nothing published, nothing staged — a retry starts clean instead of
        // mistaking a partial artifact for a materialized disk.
        #expect(try FileManager.default.contentsOfDirectory(atPath: "\(root)/vms/vm-1").isEmpty)
    }

    @Test func materializeDiskPreservesUnknownPriorStaging() async throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let sourcePath = "\(root)/cached-image.qcow2"
        FileManager.default.createFile(atPath: sourcePath, contents: qcow2Image)

        let recorder = SubprocessRecorder()
        await recorder.stub(subcommand: "info", result: imageInfoJSON(format: "qcow2"))
        let backend = makeBackend(
            root: root, recorder: recorder, imageSource: StaticImageSource(path: sourcePath))

        // Simulate a previous materialization that died mid-copy.
        let target = "\(root)/vms/vm-1/disk.qcow2"
        try FileManager.default.createDirectory(
            atPath: (target as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: "\(target).partial", contents: Data("truncated".utf8))

        let attachment = try await backend.materializeDisk(at: target, from: makeImageInfo(), format: .qcow2)

        #expect(attachment.filePath == target)
        #expect(FileManager.default.contents(atPath: target) == qcow2Image)
        #expect(FileManager.default.contents(atPath: "\(target).partial") == Data("truncated".utf8))
    }

    @Test func materializeDiskIsIdempotent() async throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let target = "\(root)/vms/vm-1/disk.qcow2"
        try FileManager.default.createDirectory(
            atPath: (target as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: target, contents: Data("existing".utf8))

        let recorder = SubprocessRecorder()
        let backend = makeBackend(root: root, recorder: recorder)  // no image source needed

        let attachment = try await backend.materializeDisk(at: target, from: makeImageInfo(), format: .qcow2)

        #expect(attachment.filePath == target)
        #expect(await recorder.invocations.isEmpty)
        #expect(FileManager.default.contents(atPath: target) == Data("existing".utf8))
    }

    @Test func materializeDiskWithoutImageSourceThrows() async throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let backend = makeBackend(root: root, recorder: SubprocessRecorder())

        await #expect(throws: StorageBackendError.self) {
            _ = try await backend.materializeDisk(
                at: "\(root)/vms/vm-1/disk.qcow2", from: makeImageInfo(), format: .qcow2)
        }
    }

    @Test func createVolumeFromImagePlacesDiskInVolumeLayout() async throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let sourcePath = "\(root)/cached-image.qcow2"
        FileManager.default.createFile(atPath: sourcePath, contents: qcow2Image)

        let recorder = SubprocessRecorder()
        await recorder.stub(subcommand: "info", result: imageInfoJSON(format: "qcow2"))
        let backend = makeBackend(
            root: root, recorder: recorder, imageSource: StaticImageSource(path: sourcePath))

        let attachment = try await backend.createVolumeFromImage(
            volumeId: "vol-9", imageInfo: makeImageInfo(), format: .qcow2,
            artifactKind: .diskImage)

        #expect(attachment == .file(path: "\(root)/vol-9/volume.qcow2", format: .qcow2))
        #expect(FileManager.default.fileExists(atPath: "\(root)/vol-9/volume.qcow2"))
    }

    @Test func cloneVolumeDerivesTargetPathAndConverts() async throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let recorder = SubprocessRecorder()
        await recorder.stub(subcommand: "info", result: imageInfoJSON(format: "qcow2"))
        let backend = makeBackend(root: root, recorder: recorder)

        let sourcePath = "\(root)/vol-1/volume.qcow2"
        let attachment = try await backend.cloneVolume(
            sourceVolumeId: "vol-1",
            sourceAttachment: .file(path: sourcePath, format: DiskFormat(volumePath: sourcePath)),
            targetVolumeId: "vol-2")

        #expect(attachment == .file(path: "\(root)/vol-2/volume.qcow2", format: .qcow2))
        let convert = await recorder.invocations.first { $0.arguments.first == "convert" }
        // Staged and renamed, like `createVolume`: a clone's target path is
        // also a presence signal the reconciler reads (STR-148).
        #expect(
            convert?.arguments == [
                "convert", "-f", "qcow2", "-O", "qcow2", sourcePath,
                convert?.arguments.last ?? "",
            ])
        #expect(convert?.arguments.last?.hasPrefix("\(root)/vol-2/volume.qcow2.partial.") == true)
        #expect(FileManager.default.fileExists(atPath: "\(root)/vol-2/volume.qcow2"))
    }

    /// STR-482: a guest writes the first bytes of its raw volume. If they were
    /// read to find the format, a qcow2 header there would give the volume a
    /// backing file anywhere on the host, and a copy would follow it.
    @Test func ownedRawVolumeIsNeverReadAsWhatItsBytesClaim() async throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let recorder = SubprocessRecorder()
        // What an unqualified probe of a guest-forged header would report.
        await recorder.stub(subcommand: "info", result: imageInfoJSON(format: "qcow2"))
        let backend = makeBackend(root: root, recorder: recorder)
        let volumePath = "\(root)/vol-1/volume.raw"
        let volume = DiskAttachment.file(path: volumePath, format: .raw)

        let clone = try await backend.cloneVolume(
            sourceVolumeId: "vol-1", sourceAttachment: volume, targetVolumeId: "vol-2")
        _ = try await backend.createSnapshot(volumeId: "vol-1", snapshotId: "snap-1", attachment: volume)
        let info = try await backend.volumeInfo(attachment: volume)
        try await backend.resizeVolume(attachment: volume, newSizeBytes: 99)

        #expect(clone == .file(path: "\(root)/vol-2/volume.raw", format: .raw))
        #expect(info.format == "raw")
        let invocations = await recorder.invocations
        for invocation in invocations where invocation.arguments.contains(volumePath) {
            let format = invocation.arguments.firstIndex(of: "-f").map { invocation.arguments[$0 + 1] }
            #expect(format == "raw", "\(invocation.arguments)")
        }
        #expect(invocations.filter { $0.arguments.contains(volumePath) }.count == 6)
    }

    @Test func importIsReadAsWhatItsSignatureSaysAndNeverProbed() async throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let sourcePath = "\(root)/cached-image.img"
        FileManager.default.createFile(atPath: sourcePath, contents: Data("no signature at all".utf8))
        let recorder = SubprocessRecorder()
        // What a probe would report for a format the signature does not show.
        await recorder.stub(subcommand: "info", result: imageInfoJSON(format: "vmdk"))
        let backend = makeBackend(
            root: root, recorder: recorder, imageSource: StaticImageSource(path: sourcePath))

        _ = try await backend.materializeDisk(
            at: "\(root)/vms/vm-1/disk.qcow2", from: makeImageInfo(), format: .qcow2)

        let invocations = await recorder.invocations
        let info = try #require(invocations.first { $0.arguments.first == "info" })
        #expect(info.arguments.dropLast() == ["info", "-f", "raw", "--output=json"])
        let convert = try #require(invocations.first { $0.arguments.first == "convert" })
        #expect(convert.arguments.prefix(5) == ["convert", "-f", "raw", "-O", "qcow2"])
    }

    /// STR-481: these name host files for `qemu-img` to read.
    @Test func importThatReachesOutsideItsOwnFileIsRefused() async throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let target = "\(root)/vms/vm-1/disk.qcow2"

        let descriptor = "\(root)/descriptor.vmdk"
        FileManager.default.createFile(
            atPath: descriptor,
            contents: Data("# Disk DescriptorFile\ncreateType=\"monolithicFlat\"\nRW 8 FLAT \"/etc/shadow\" 0\n".utf8))
        let untouched = SubprocessRecorder()
        await #expect(throws: StorageBackendError.self) {
            try await makeBackend(
                root: root, recorder: untouched, imageSource: StaticImageSource(path: descriptor)
            ).materializeDisk(at: target, from: makeImageInfo(), format: .qcow2)
        }
        #expect(await untouched.invocations.isEmpty)

        let backed = "\(root)/backed.qcow2"
        FileManager.default.createFile(atPath: backed, contents: qcow2Image)
        let recorder = SubprocessRecorder()
        await recorder.stub(
            subcommand: "info",
            result: ProcessResult(
                terminationStatus: 0,
                standardOutput: Data(
                    #"{"format": "qcow2", "virtual-size": 1, "backing-filename": "/etc/shadow"}"#.utf8),
                standardError: Data()))
        await #expect(throws: StorageBackendError.self) {
            try await makeBackend(
                root: root, recorder: recorder, imageSource: StaticImageSource(path: backed)
            ).materializeDisk(at: target, from: makeImageInfo(), format: .raw)
        }
        #expect(await recorder.invocations.allSatisfy { $0.arguments.first == "info" })
        #expect(!FileManager.default.fileExists(atPath: target))
    }

    @Test func cloneRefusesBeforeWritingWhenSourceFootprintExceedsFreeSpace() async throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let recorder = SubprocessRecorder()
        await recorder.stub(subcommand: "info", result: imageInfoJSON(format: "qcow2"))
        let backend = makeBackend(
            root: root,
            recorder: recorder,
            freeDiskSpace: { _ in 313_459 })

        await #expect(throws: StorageBackendError.self) {
            try await backend.cloneVolume(
                sourceVolumeId: "source",
                sourceAttachment: .file(path: "\(root)/source/volume.qcow2", format: .qcow2),
                targetVolumeId: "target")
        }

        let invocations = await recorder.invocations
        #expect(invocations.filter { $0.arguments.first == "convert" }.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: "\(root)/target"))
        #expect(!FileManager.default.fileExists(atPath: "\(root)/target/volume.qcow2.partial"))
    }

    /// The invariant `listVolumes` rests on: presence means *complete*. A
    /// directory a crashed create left behind is not a volume, so the next sync
    /// re-drives it rather than reading a truncated disk as converged.
    @Test func listVolumesReportsOnlyPublishedVolumes() async throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let recorder = SubprocessRecorder()
        let backend = makeBackend(root: root, recorder: recorder)

        let published = UUID().uuidString
        let halfWritten = UUID().uuidString
        _ = try await backend.createVolume(volumeId: published, sizeBytes: 42, format: .qcow2)
        try FileManager.default.createDirectory(
            atPath: "\(root)/\(halfWritten)", withIntermediateDirectories: true)
        FileManager.default.createFile(
            atPath: "\(root)/\(halfWritten)/volume.qcow2.partial", contents: Data("torn".utf8))
        // A non-UUID directory cannot be named on the wire, so it can never be
        // reconciled and is not reported.
        try FileManager.default.createDirectory(
            atPath: "\(root)/not-a-uuid", withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: "\(root)/not-a-uuid/volume.qcow2", contents: Data())

        let listed = try await backend.listVolumes()
        #expect(Set(listed.keys) == [published])
        #expect(listed[published]?.fileFormat == .qcow2)
        #expect(listed[published]?.filePath == "\(root)/\(published)/volume.qcow2")
    }

    /// STR-251: model teardown outside the backend actor removing a directory
    /// after it was enumerated. The observed ENOENT is wrapped as Cocoa 256;
    /// that child race must not turn the whole store into a host failure or
    /// prevent the create immediately following cleanup.
    @Test func teardownAndCreateSurviveAnEntryDisappearingDuringInventory() async throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let removedId = UUID().uuidString
        let removedDirectory = "\(root)/\(removedId)"
        try FileManager.default.createDirectory(atPath: removedDirectory, withIntermediateDirectories: true)
        FileManager.default.createFile(
            atPath: "\(removedDirectory)/volume.qcow2", contents: Data("old".utf8))

        let enumerator = DisappearingVolumeEnumerator(disappearingDirectory: removedDirectory)
        let backend = makeBackend(
            root: root,
            recorder: SubprocessRecorder(),
            enumerateVolumeStore: { try enumerator.contents(atPath: $0) })

        #expect(try await backend.listVolumes().isEmpty)

        let createdId = UUID().uuidString
        _ = try await backend.createVolume(volumeId: createdId, sizeBytes: 42, format: .qcow2)
        let listed = try await backend.listVolumes()
        #expect(Set(listed.keys) == [createdId])
    }

    /// A store that does not exist yet is genuinely empty — every host is in
    /// that state before its first volume.
    @Test func listVolumesTreatsAnAbsentStoreAsEmpty() async throws {
        let root = try makeTempDir()
        let backend = makeBackend(root: root, recorder: SubprocessRecorder())
        // Initialization creates the directory. Remove it before the scan.
        try FileManager.default.removeItem(atPath: root)

        #expect(try await backend.listVolumes().isEmpty)
    }

    /// A store that exists but cannot be *used* is not an empty store, and
    /// saying it is would be a data-loss bug: an empty inventory is
    /// authoritative to both consumers, so the reconciler would plan a create
    /// for every volume the control plane wants here and the observed report
    /// would confirm deletions that never happened.
    ///
    /// Provoked with a path that is a file rather than a directory. The other
    /// route into the same guard — a directory the agent user cannot read —
    /// is not testable everywhere, since a process holding `CAP_DAC_OVERRIDE`
    /// (which this project's containers do) is never denied one; this branch
    /// is deterministic and exercises the same refusal.
    @Test func listVolumesThrowsWhenTheStoreIsNotUsable() async throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let storePath = "\(root)/store"
        FileManager.default.createFile(atPath: storePath, contents: Data("not a directory".utf8))
        let backend = makeBackend(root: storePath, recorder: SubprocessRecorder())

        await #expect(throws: StorageBackendError.self) {
            try await backend.listVolumes()
        }
    }

    @Test func listVolumesStillThrowsForAGenuineIOFailure() async throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let enumerator = FailingVolumeEnumerator()
        let backend = makeBackend(
            root: root, recorder: SubprocessRecorder(),
            enumerateVolumeStore: { try enumerator.contents(atPath: $0) })

        await #expect(throws: StorageBackendError.self) {
            try await backend.listVolumes()
        }
    }

    @Test("A failed path lookup cannot confirm the absence of local volumes")
    func listVolumesThrowsWhenStoreParentIsAFile() async throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let parent = "\(root)/pool"
        try Data().write(to: URL(fileURLWithPath: parent))
        let backend = makeBackend(root: "\(parent)/volumes", recorder: SubprocessRecorder())

        await #expect(throws: StorageBackendError.self) {
            try await backend.listVolumes()
        }
    }

    @Test("An unreadable volume entry cannot be omitted from a complete inventory")
    func listVolumesThrowsWhenVolumeDirectoryIsAFile() async throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let backend = makeBackend(root: root, recorder: SubprocessRecorder())
        _ = try await backend.createVolume(volumeId: UUID().uuidString, sizeBytes: 4096, format: .qcow2)
        try Data().write(to: URL(fileURLWithPath: "\(root)/\(UUID().uuidString)"))

        await #expect(throws: StorageBackendError.self) {
            try await backend.listVolumes()
        }
    }

    /// Create is idempotent at the "already satisfied" level, which the
    /// actuator contract requires: a level-triggered sync may re-drive a create
    /// whose success report was lost.
    @Test func createVolumeIsIdempotent() async throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let recorder = SubprocessRecorder()
        let backend = makeBackend(root: root, recorder: recorder)

        _ = try await backend.createVolume(volumeId: "vol-1", sizeBytes: 42, format: .qcow2)
        _ = try await backend.createVolume(volumeId: "vol-1", sizeBytes: 42, format: .qcow2)

        let creates = await recorder.invocations.filter { $0.arguments.first == "create" }
        #expect(creates.count == 1)
    }

    /// STR-375: a snapshot is a flattened copy, not an overlay that reads
    /// through to the live volume.
    ///
    /// Its size check inspects the volume, which must work while another
    /// process holds the image open (STR-193). The copy itself must not
    /// force-share: reading an image a running guest is writing would produce a
    /// torn snapshot, and the lock is what refuses it.
    @Test func snapshotCopiesTheVolumeUsingItsOwnFormat() async throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let recorder = SubprocessRecorder()
        await recorder.stub(subcommand: "info", result: imageInfoJSON(format: "raw"))
        await recorder.holdImageLock()
        let backend = makeBackend(root: root, recorder: recorder)

        let volumePath = "\(root)/vol-1/volume.raw"
        let snapshotPath = try await backend.createSnapshot(
            volumeId: "vol-1", snapshotId: "snap-1",
            attachment: .file(path: volumePath, format: DiskFormat(volumePath: volumePath)))

        #expect(snapshotPath == "\(root)/vol-1/snapshots/snap-1.qcow2")
        let invocations = await recorder.invocations
        // No overlay: nothing may name the volume as a backing file.
        #expect(invocations.allSatisfy { !$0.arguments.contains("-b") })
        let convert = await recorder.invocations.first { $0.arguments.first == "convert" }
        // The copy is qcow2, but the source is read as the volume's format.
        #expect(
            convert?.arguments
                == ["convert", "-f", "raw", "-O", "qcow2", volumePath, convert?.arguments.last ?? ""])
        #expect(convert?.arguments.last?.hasPrefix(snapshotPath + ".partial.") == true)
        #expect(FileManager.default.contents(atPath: snapshotPath) == qcow2Image)
        #expect(
            try FileManager.default.contentsOfDirectory(atPath: "\(root)/vol-1/snapshots") == ["snap-1.qcow2"])
    }

    /// A copy occupies the volume's allocated footprint, so it is refused
    /// before the first write when that cannot fit, like a clone.
    @Test func snapshotRefusesBeforeWritingWhenVolumeFootprintExceedsFreeSpace() async throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let recorder = SubprocessRecorder()
        let gibibyte: Int64 = 1_073_741_824
        await recorder.stub(
            subcommand: "info",
            result: imageInfoJSON(
                format: "qcow2",
                virtualSize: 100 * gibibyte,
                actualSize: 70 * gibibyte))
        let backend = makeBackend(
            root: root,
            recorder: recorder,
            freeDiskSpace: { _ in 30 * gibibyte })

        await #expect(throws: StorageBackendError.self) {
            try await backend.createSnapshot(
                volumeId: "vol-1",
                snapshotId: "snap-1",
                attachment: .file(path: "\(root)/vol-1/volume.qcow2", format: .qcow2))
        }

        let invocations = await recorder.invocations
        #expect(invocations.filter { $0.arguments.first == "convert" }.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: "\(root)/vol-1/snapshots/snap-1.qcow2"))
    }

    @Test func snapshotFitsWhenOnlyTheAllocatedFootprintIsFree() async throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let recorder = SubprocessRecorder()
        let gibibyte: Int64 = 1_073_741_824
        await recorder.stub(
            subcommand: "info",
            result: imageInfoJSON(
                format: "qcow2",
                virtualSize: 100 * gibibyte,
                actualSize: 20 * gibibyte))
        let backend = makeBackend(
            root: root,
            recorder: recorder,
            freeDiskSpace: { _ in 30 * gibibyte })

        let snapshotPath = try await backend.createSnapshot(
            volumeId: "vol-1",
            snapshotId: "snap-1",
            attachment: .file(path: "\(root)/vol-1/volume.qcow2", format: .qcow2))

        let convert = try #require(await recorder.invocations.first { $0.arguments.first == "convert" })
        #expect(convert.arguments.last?.hasPrefix(snapshotPath + ".partial.") == true)
        #expect(FileManager.default.fileExists(atPath: snapshotPath))
    }

    @Test func createSnapshotIsIdempotent() async throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let recorder = SubprocessRecorder()
        await recorder.stub(subcommand: "info", result: imageInfoJSON(format: "raw"))
        let backend = makeBackend(root: root, recorder: recorder)
        let volumePath = "\(root)/vol-1/volume.raw"

        let snapshotPath = try await backend.createSnapshot(
            volumeId: "vol-1", snapshotId: "snap-1",
            attachment: .file(path: volumePath, format: DiskFormat(volumePath: volumePath)))
        let originalPointInTime = qcow2Image + Data("original-point-in-time".utf8)
        try originalPointInTime.write(to: URL(fileURLWithPath: snapshotPath))

        let retriedPath = try await makeBackend(root: root, recorder: recorder).createSnapshot(
            volumeId: "vol-1", snapshotId: "snap-1",
            attachment: .file(path: volumePath, format: DiskFormat(volumePath: volumePath)))

        #expect(retriedPath == snapshotPath)
        #expect(FileManager.default.contents(atPath: snapshotPath) == originalPointInTime)
        let invocations = await recorder.invocations
        #expect(invocations.filter { $0.arguments.first == "info" }.count == 1)
        #expect(invocations.filter { $0.arguments.first == "convert" }.count == 1)
    }

    @Test(
        "Restart never adopts, restores or exports a dependent or malformed snapshot",
        arguments: ["overlay", "external", "truncated", "raw"])
    func rejectInvalidSnapshot(kind: String) async throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let recorder = SubprocessRecorder()
        let directory = "\(root)/vol-1/snapshots"
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        let path = "\(directory)/snap-1.qcow2"
        var bytes = qcow2Image
        switch kind {
        case "overlay": bytes[15] = 104
        case "external": bytes[79] = 4
        case "truncated": bytes.removeLast()
        default: bytes = Data("raw".utf8)
        }
        try bytes.write(to: URL(fileURLWithPath: path))
        let backend = makeBackend(root: root, recorder: recorder)
        let volumePath = "\(root)/vol-1/volume.raw"
        let original = Data("current disk".utf8)
        try original.write(to: URL(fileURLWithPath: volumePath))
        let disk = DiskAttachment.file(path: volumePath, format: .raw)

        await #expect(throws: StorageBackendError.self) {
            _ = try await backend.createSnapshot(volumeId: "vol-1", snapshotId: "snap-1", attachment: disk)
        }
        await #expect(throws: StorageBackendError.self) {
            try await backend.restoreSnapshot(
                volumeId: "vol-1", snapshotId: "snap-1", attachment: disk, sizeBytes: 4096, generation: 1)
        }
        await #expect(throws: StorageBackendError.self) {
            _ = try await backend.exportSnapshot(volumeId: "vol-1", snapshotId: "snap-1", baseSnapshotId: nil) { _, _ in
                Issue.record("Unexpected snapshot delivery")
            }
        }
        #expect(await recorder.invocations.isEmpty)
        #expect(try await backend.restoredGeneration(volumeId: "vol-1") == 0)
        #expect(FileManager.default.contents(atPath: volumePath) == original)
        #expect(FileManager.default.contents(atPath: path) == bytes)
    }

    @Test("A successful subprocess cannot publish a truncated snapshot header")
    func rejectTruncatedConversion() async throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let recorder = SubprocessRecorder()
        await recorder.stub(subcommand: "info", result: imageInfoJSON(format: "raw"))
        await recorder.truncateSnapshot()
        let backend = makeBackend(root: root, recorder: recorder)
        await #expect(throws: StorageBackendError.self) {
            _ = try await backend.createSnapshot(
                volumeId: "vol-1", snapshotId: "snap-1",
                attachment: .file(path: "\(root)/vol-1/volume.raw", format: .raw))
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: "\(root)/vol-1/snapshots").isEmpty)
    }

    @Test("Cancellation after conversion leaves no snapshot for a restart to adopt")
    func cancelBeforeSnapshotPublication() async throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let recorder = SubprocessRecorder()
        await recorder.stub(subcommand: "info", result: imageInfoJSON(format: "raw"))
        await recorder.cancelConversion()
        let backend = makeBackend(root: root, recorder: recorder)
        let task = Task {
            try await backend.createSnapshot(
                volumeId: "vol-1", snapshotId: "snap-1",
                attachment: .file(path: "\(root)/vol-1/volume.raw", format: .raw))
        }
        await #expect(throws: CancellationError.self) { _ = try await task.value }
        #expect(try FileManager.default.contentsOfDirectory(atPath: "\(root)/vol-1/snapshots").isEmpty)
    }

    @Test("Only a completed backup of the expected size is published and replay preserves its bytes")
    func pushPublication() async throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let recorder = SubprocessRecorder()
        let backend = makeBackend(root: root, recorder: recorder)
        var job = VolumeBackup(snapshot: UUID(), volume: UUID(), vm: UUID(), domainID: 3, bytes: 4096)
        let staging = try await backend.pushDestination(job, preparing: true)
        try qcow2Image.write(to: URL(fileURLWithPath: staging))
        let path = "\(root)/\(job.volume.uuidString)/snapshots/\(job.snapshot.uuidString).qcow2"
        let submitting = job
        await #expect(throws: StorageBackendError.self) { _ = try await backend.publishPush(submitting) }
        job.phase = .completed
        await recorder.stub(subcommand: "info", result: imageInfoJSON(format: "qcow2", virtualSize: 2048))
        let completed = job
        await #expect(throws: StorageBackendError.self) { _ = try await backend.publishPush(completed) }
        #expect(!FileManager.default.fileExists(atPath: path))
        await recorder.stub(subcommand: "info", result: imageInfoJSON(format: "qcow2", virtualSize: 4096))
        #expect(try await backend.publishPush(completed) == path)
        let restarted = makeBackend(root: root, recorder: recorder)
        #expect(try await restarted.publishPush(completed) == path)
        #expect(!FileManager.default.fileExists(atPath: staging))
        #expect(FileManager.default.contents(atPath: path) == qcow2Image)
        #expect(await recorder.invocations.allSatisfy { $0.arguments.first == "info" })
    }

    @Test func deleteSnapshotIsIdempotent() async throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let backend = makeBackend(root: root, recorder: SubprocessRecorder())

        // No snapshot file exists — must not throw.
        try await backend.deleteSnapshot(volumeId: "vol-1", snapshotId: "snap-1")
    }

    @Test func deleteVolumeRemovesDirectory() async throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(atPath: root) }
        try FileManager.default.createDirectory(atPath: "\(root)/vol-1", withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: "\(root)/vol-1/volume.qcow2", contents: Data())
        let backend = makeBackend(root: root, recorder: SubprocessRecorder())

        try await backend.deleteVolume(volumeId: "vol-1")

        #expect(!FileManager.default.fileExists(atPath: "\(root)/vol-1"))
        // Idempotent: deleting again must not throw.
        try await backend.deleteVolume(volumeId: "vol-1")
    }

    @Test func rejectedVolumeSurvivesFailedDeletionWithoutReenteringInventory() async throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let volumeId = UUID().uuidString
        let volumeDirectory = "\(root)/\(volumeId)"
        try FileManager.default.createDirectory(atPath: volumeDirectory, withIntermediateDirectories: true)
        FileManager.default.createFile(
            atPath: "\(volumeDirectory)/volume.qcow2", contents: Data())
        let remover = TemporarilyFailingVolumeRemover(
            rejectedVolumeDirectory: volumeDirectory)
        let backend = makeBackend(
            root: root,
            recorder: SubprocessRecorder(),
            removeItem: { try remover.remove(atPath: $0) })

        // The first deletion failure leaves a durable rejection marker. A
        // subsequent inventory refuses the whole answer while cleanup still
        // fails, rather than returning the published qcow2 as healthy.
        try await backend.rejectVolume(volumeId: volumeId)
        #expect(
            FileManager.default.fileExists(
                atPath: "\(volumeDirectory)/.rejected-by-admission"))
        await #expect(throws: StorageBackendError.self) {
            try await backend.listVolumes()
        }

        // Cleanup is retried from durable state and only then can inventory
        // authoritatively report the volume absent.
        #expect(try await backend.listVolumes().isEmpty)
        #expect(!FileManager.default.fileExists(atPath: volumeDirectory))
    }

    @Test func resizeVolumePassesNewSize() async throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let recorder = SubprocessRecorder()
        let backend = makeBackend(root: root, recorder: recorder)

        try await backend.resizeVolume(
            attachment: .file(
                path: "\(root)/vol-1/volume.qcow2", format: DiskFormat(volumePath: "\(root)/vol-1/volume.qcow2")),
            newSizeBytes: 99)

        let invocations = await recorder.invocations
        // The format is the volume's own, never one read from its bytes (STR-482).
        #expect(invocations[0].arguments == ["resize", "-f", "qcow2", "\(root)/vol-1/volume.qcow2", "99"])
    }

    /// A running QEMU holds a write lock on every image it has open, so an
    /// unqualified `qemu-img info` against an attached volume fails outright.
    /// Inspection is read-only, so it force-shares (STR-193).
    @Test func volumeInfoReadsAnImageAnotherProcessHoldsOpen() async throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let recorder = SubprocessRecorder()
        await recorder.stub(subcommand: "info", result: imageInfoJSON(format: "qcow2", virtualSize: 555))
        await recorder.holdImageLock()
        let backend = makeBackend(root: root, recorder: recorder)

        let info = try await backend.volumeInfo(
            attachment: .file(
                path: "\(root)/vol-1/volume.qcow2", format: DiskFormat(volumePath: "\(root)/vol-1/volume.qcow2")))

        #expect(info.format == "qcow2")
        #expect(info.virtualSize == 555)
        #expect(!info.dirty)
        let query = try #require(await recorder.invocations.first { $0.arguments.first == "info" })
        #expect(query.arguments == ["info", "-U", "-f", "qcow2", "--output=json", "\(root)/vol-1/volume.qcow2"])
    }

    /// Force-share belongs on inspection alone. On a mutating invocation the
    /// lock is the only thing between the agent and rewriting qcow2 metadata
    /// underneath a live guest, so it must never be forced there (STR-193).
    @Test func mutatingInvocationsNeverForceShare() async throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let recorder = SubprocessRecorder()
        await recorder.stub(subcommand: "info", result: imageInfoJSON(format: "qcow2"))
        let source = "\(root)/source.qcow2"
        FileManager.default.createFile(atPath: source, contents: Data("image".utf8))
        let backend = makeBackend(
            root: root, recorder: recorder, imageSource: StaticImageSource(path: source))

        _ = try await backend.createVolume(volumeId: "vol-1", sizeBytes: 42, format: .qcow2)
        _ = try await backend.createVolumeFromImage(
            volumeId: "vol-2", imageInfo: makeImageInfo(), format: .raw,
            artifactKind: .diskImage)
        _ = try await backend.cloneVolume(
            sourceVolumeId: "vol-1",
            sourceAttachment: .file(
                path: "\(root)/vol-1/volume.qcow2", format: DiskFormat(volumePath: "\(root)/vol-1/volume.qcow2")),
            targetVolumeId: "vol-3")
        _ = try await backend.createSnapshot(
            volumeId: "vol-1", snapshotId: "snap-1",
            attachment: .file(
                path: "\(root)/vol-1/volume.qcow2", format: DiskFormat(volumePath: "\(root)/vol-1/volume.qcow2")))
        try await backend.resizeVolume(
            attachment: .file(
                path: "\(root)/vol-1/volume.qcow2", format: DiskFormat(volumePath: "\(root)/vol-1/volume.qcow2")),
            newSizeBytes: 99)

        let mutating = await recorder.invocations.filter { $0.arguments.first != "info" }
        #expect(!mutating.isEmpty)
        #expect(mutating.allSatisfy { !$0.arguments.contains("-U") })
    }
}

@Suite("DiskFormat")
struct DiskFormatTests {
    @Test func inferredFromPathExtension() {
        #expect(DiskFormat(volumePath: "/x/vol-1/volume.qcow2") == .qcow2)
        #expect(DiskFormat(volumePath: "/x/vm-1/rootfs.raw") == .raw)
        // Unknown extensions fall back to the historical qcow2 assumption.
        #expect(DiskFormat(volumePath: "/x/vm-1/rootfs.ext4") == .qcow2)
        #expect(DiskFormat(volumePath: "/x/vm-1/disk") == .qcow2)
    }
}
