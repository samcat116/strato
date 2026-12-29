import Foundation
import Logging
import StratoShared
import Testing

@testable import StratoAgentCore

// Hold one virsh reader while a different pool completes and removes its input.
private actor CephSecretReadBarrier {
    private var blocked = false
    private var reader: CheckedContinuation<Void, Never>?
    private var observer: CheckedContinuation<Void, Never>?
    private(set) var paths: [String] = []

    func read(_ path: String) async throws {
        paths.append(path)
        let attributes = try FileManager.default.attributesOfItem(atPath: path)
        #expect((attributes[.posixPermissions] as? NSNumber)?.intValue == 0o600)
        if paths.count == 1 {
            await withCheckedContinuation { continuation in
                reader = continuation
                blocked = true
                observer?.resume()
                observer = nil
            }
        }
        #expect(try String(contentsOfFile: path, encoding: .utf8) == "AQB-top-secret-cephx-value==")
    }

    func waitUntilBlocked() async {
        if blocked { return }
        await withCheckedContinuation { observer = $0 }
    }

    func release() {
        reader?.resume()
        reader = nil
    }
}

private actor CephRevocationBarrier {
    private var blocked = false
    private var command: CheckedContinuation<Void, Never>?
    private var observer: CheckedContinuation<Void, Never>?

    func blockFirst() async {
        guard !blocked else { return }
        await withCheckedContinuation {
            command = $0
            blocked = true
            observer?.resume()
            observer = nil
        }
    }

    func waitUntilBlocked() async {
        if blocked { return }
        await withCheckedContinuation { observer = $0 }
    }

    func release() { command?.resume(); command = nil }
}

private actor CephCommandRecorder {
    struct Invocation: Sendable {
        let executable: String
        let arguments: [String]
    }

    private(set) var invocations: [Invocation] = []
    private var images: Set<String> = []
    private var snapshots: Set<String> = []
    private var protectedSnapshots: Set<String> = []
    /// Each clone's parent snapshot.
    private var parents: [String: String] = [:]
    private var imageMetadata: [String: [String: String]] = [:]
    private var replacement: (String, Data)?
    private(set) var probedBytes: Data?
    func addImage(_ coordinate: String) { images.insert(coordinate) }
    func removeImage(_ coordinate: String) { images.remove(coordinate) }
    func replaceBeforeProbe(path: String, bytes: Data) { replacement = (path, bytes) }
    private let sourceFormat: String
    private let allImagesExist: Bool
    private let features: [String]
    var createFailureEcho: String?
    var failNextSnapshotCreateAfterMutation = false
    var failNextImportAfterMutation = false
    var failNextMove = false
    var failNextMetadataSet = false
    private var failNextUnprotect: String?
    func failUnprotectOnce(_ snapshot: String) { failNextUnprotect = snapshot }
    private var interruptNextSnapshotRemoval = false
    func interruptSnapshotRemoval() { interruptNextSnapshotRemoval = true }
    /// Snapshots whose removal stopped halfway, by ID.
    private(set) var trashedSnapshots: [Int: String] = [:]
    var failNextSecretUndefine = false
    var failNextSecretSet = false

    init(
        sourceFormat: String = "raw", allImagesExist: Bool = false,
        features: [String] = ["layering", "exclusive-lock"]
    ) {
        self.sourceFormat = sourceFormat
        self.allImagesExist = allImagesExist
        self.features = features
    }

    func run(_ executable: URL, _ arguments: [String]) -> ProcessResult {
        invocations.append(Invocation(executable: executable.path, arguments: arguments))
        if executable.lastPathComponent == "qemu-img", arguments.first == "info" {
            if let (path, bytes) = replacement {
                try? bytes.write(to: URL(fileURLWithPath: path), options: .atomic)
                replacement = nil
            }
            if let path = arguments.last { probedBytes = try? Data(contentsOf: URL(fileURLWithPath: path)) }
            return success("{\"format\":\"\(sourceFormat)\",\"virtual-size\":512}")
        }
        if executable.lastPathComponent == "virsh" {
            if arguments.first == "secret-set-value", failNextSecretSet {
                failNextSecretSet = false
                return failure("libvirt refused secret input")
            }
            if arguments.first == "secret-undefine", failNextSecretUndefine {
                failNextSecretUndefine = false
                return failure("libvirt refused secret cleanup")
            }
            return success()
        }

        if let metadataIndex = arguments.firstIndex(of: "image-meta"),
            arguments.index(after: metadataIndex) < arguments.endIndex
        {
            let operation = arguments[arguments.index(after: metadataIndex)]
            guard metadataIndex.advanced(by: 3) < arguments.endIndex else {
                return failure("missing image metadata arguments")
            }
            let image = arguments[metadataIndex.advanced(by: 2)]
            let key = arguments[metadataIndex.advanced(by: 3)]
            switch operation {
            case "get":
                guard let value = imageMetadata[image]?[key] else {
                    return failure("metadata not found")
                }
                return success(value + "\n")
            case "set":
                guard metadataIndex.advanced(by: 4) < arguments.endIndex else {
                    return failure("missing image metadata value")
                }
                if failNextMetadataSet {
                    failNextMetadataSet = false
                    return failure("metadata refused")
                }
                imageMetadata[image, default: [:]][key] =
                    arguments[metadataIndex.advanced(by: 4)]
                return success()
            default:
                return failure("unsupported image metadata operation")
            }
        }

        if let snapIndex = arguments.firstIndex(of: "snap"),
            arguments.index(after: snapIndex) < arguments.endIndex
        {
            let operation = arguments[arguments.index(after: snapIndex)]
            switch operation {
            case "ls":
                guard snapIndex.advanced(by: 2) < arguments.endIndex else {
                    return failure("missing image")
                }
                let image = arguments[snapIndex.advanced(by: 2)]
                let names = snapshots.compactMap { coordinate -> String? in
                    let prefix = image + "@"
                    guard coordinate.hasPrefix(prefix) else { return nil }
                    return String(coordinate.dropFirst(prefix.count))
                }.sorted()
                guard allImagesExist || images.contains(image) || !names.isEmpty else {
                    return failure("rbd: error opening image: No such file or directory", status: 2)
                }
                var payload: [[String: Any]] = names.enumerated().map { index, name in
                    [
                        "id": index + 1, "name": name, "size": 2_097_152,
                        "protected": protectedSnapshots.contains("\(image)@\(name)") ? "true" : "false",
                    ]
                }
                if arguments.contains("--all") {
                    payload = payload.map { $0.merging(["namespace": ["type": "user"]]) { $1 } }
                    for (id, coordinate) in trashedSnapshots where coordinate.hasPrefix(image + "@") {
                        payload.append([
                            "id": id, "name": UUID().uuidString, "size": 2_097_152, "protected": "false",
                            "namespace": [
                                "type": "trash", "original_namespace_type": "user",
                                "original_name": String(coordinate.dropFirst(image.count + 1)),
                            ],
                        ])
                    }
                }
                let data = (try? JSONSerialization.data(withJSONObject: payload)) ?? Data("[]".utf8)
                return ProcessResult(
                    terminationStatus: 0, standardOutput: data, standardError: Data())
            case "create":
                guard let coordinate = value(after: "create", in: arguments) else {
                    return failure("missing snapshot")
                }
                snapshots.insert(coordinate)
                if failNextSnapshotCreateAfterMutation {
                    failNextSnapshotCreateAfterMutation = false
                    return failure("snapshot already exists")
                }
                return success()
            case "rm":
                if let id = value(after: "--snap-id", in: arguments).flatMap({ Int($0) }) {
                    trashedSnapshots[id] = nil
                    return success()
                }
                if let coordinate = value(after: "rm", in: arguments) {
                    guard snapshots.remove(coordinate) != nil else {
                        return failure("failed to remove snapshot: No such file or directory", status: 2)
                    }
                    if interruptNextSnapshotRemoval {
                        interruptNextSnapshotRemoval = false
                        trashedSnapshots[227] = coordinate
                        return failure("killed", status: 9)
                    }
                }
                return success()
            case "protect":
                if let coordinate = value(after: "protect", in: arguments) { protectedSnapshots.insert(coordinate) }
                return success()
            case "unprotect":
                guard let coordinate = value(after: "unprotect", in: arguments) else {
                    return failure("missing snapshot")
                }
                if coordinate == failNextUnprotect {
                    failNextUnprotect = nil
                    return failure("connection lost")
                }
                guard !parents.values.contains(coordinate) else {
                    return failure("cannot unprotect: Device or resource busy", status: 16)
                }
                protectedSnapshots.remove(coordinate)
                return success()
            case "purge":
                guard let image = value(after: "purge", in: arguments) else {
                    return failure("missing image")
                }
                snapshots = snapshots.filter { !$0.hasPrefix(image + "@") }
                return success()
            default:
                return success()
            }
        }
        if arguments.contains("info"), let coordinate = arguments.last {
            if allImagesExist || images.contains(coordinate) {
                var payload: [String: Any] = [
                    "size": 2_097_152,
                    "format": 2,
                    "features": features,
                ]
                if trashedSnapshots.values.contains(where: { $0.hasPrefix(coordinate + "@") }) {
                    payload["features"] = features + ["operations"]
                    payload["op_features"] = ["snap-trash"]
                }
                if let parent = parents[coordinate]?.split(separator: "/").last?.split(separator: "@") {
                    payload["parent"] = ["image": String(parent[0]), "snapshot": String(parent[1])]
                }
                let data = (try? JSONSerialization.data(withJSONObject: payload)) ?? Data()
                return ProcessResult(
                    terminationStatus: 0, standardOutput: data, standardError: Data())
            }
            return failure("rbd: error opening image: No such file or directory")
        }
        if arguments.contains("create"), let coordinate = value(after: "create", in: arguments) {
            if let createFailureEcho { return failure(createFailureEcho) }
            images.insert(coordinate)
            return success()
        }
        if let cloneIndex = arguments.firstIndex(of: "clone"),
            cloneIndex.advanced(by: 2) < arguments.endIndex
        {
            images.insert(arguments[cloneIndex.advanced(by: 2)])
            parents[arguments[cloneIndex.advanced(by: 2)]] = arguments[cloneIndex.advanced(by: 1)]
            return success()
        }
        if let importIndex = arguments.firstIndex(of: "import"),
            importIndex.advanced(by: 2) < arguments.endIndex
        {
            images.insert(arguments[importIndex.advanced(by: 2)])
            if failNextImportAfterMutation {
                failNextImportAfterMutation = false
                return failure("import reply lost")
            }
            return success()
        }
        if let moveIndex = arguments.firstIndex(of: "mv"),
            moveIndex.advanced(by: 2) < arguments.endIndex
        {
            if failNextMove {
                failNextMove = false
                return failure("move interrupted")
            }
            let source = arguments[arguments.index(after: moveIndex)]
            let target = arguments[moveIndex.advanced(by: 2)]
            guard images.remove(source) != nil else {
                return failure("rbd: rename error: (2) No such file or directory", status: 2)
            }
            images.insert(target)
            imageMetadata[target] = imageMetadata.removeValue(forKey: source)
            parents[target] = parents.removeValue(forKey: source)
            func renamed(_ snapshot: String) -> String {
                snapshot.hasPrefix(source + "@") ? target + snapshot.dropFirst(source.count) : snapshot
            }
            snapshots = Set(snapshots.map(renamed))
            protectedSnapshots = Set(protectedSnapshots.map(renamed))
            parents = parents.mapValues(renamed)
            return success()
        }
        if arguments.contains("flatten") {
            if let image = value(after: "flatten", in: arguments) { parents[image] = nil }
            return success()
        }
        if let removeIndex = arguments.firstIndex(of: "rm"),
            arguments.index(after: removeIndex) < arguments.endIndex
        {
            let image = arguments[arguments.index(after: removeIndex)]
            images.remove(image)
            parents[image] = nil
            imageMetadata.removeValue(forKey: image)
            return success()
        }
        if arguments.contains("ls") {
            let names = images.sorted().map { String($0.split(separator: "/").last ?? "") }
            let data = (try? JSONEncoder().encode(names)) ?? Data("[]".utf8)
            return ProcessResult(terminationStatus: 0, standardOutput: data, standardError: Data())
        }
        return success()
    }

    func snapshotNames() -> Set<String> { snapshots }

    /// The names in the namespace, without the pool.
    func imageNames() -> [String] { images.sorted().map { String($0.split(separator: "/").last ?? "") } }

    func failCreate(echoing value: String) { createFailureEcho = value }
    func failSnapshotCreateAfterMutation() { failNextSnapshotCreateAfterMutation = true }
    func failImportAfterMutation() { failNextImportAfterMutation = true }
    func failMoveOnce() { failNextMove = true }
    func refuseNextMetadata() { failNextMetadataSet = true }
    func failSecretSetOnce() { failNextSecretSet = true }
    func failSecretUndefineOnce() { failNextSecretUndefine = true }

    private func value(after marker: String, in values: [String]) -> String? {
        guard let index = values.firstIndex(of: marker), values.index(after: index) < values.endIndex else {
            return nil
        }
        return values[values.index(after: index)]
    }

    private func success(_ output: String = "") -> ProcessResult {
        ProcessResult(
            terminationStatus: 0, standardOutput: Data(output.utf8), standardError: Data())
    }

    private func failure(_ output: String, status: Int32 = 1) -> ProcessResult {
        ProcessResult(
            terminationStatus: status, standardOutput: Data(), standardError: Data(output.utf8))
    }
}

private actor BlockingCephCreateRunner {
    struct Invocation: Sendable {
        let executable: String
        let arguments: [String]
    }

    private(set) var invocations: [Invocation] = []
    private var didBlockCreate = false
    private var createStarted = false
    private var createContinuation: CheckedContinuation<Void, Never>?
    private var startWaiters: [CheckedContinuation<Void, Never>] = []

    func run(_ executable: URL, _ arguments: [String]) async -> ProcessResult {
        invocations.append(Invocation(executable: executable.path, arguments: arguments))
        if executable.lastPathComponent == "virsh" { return success() }
        if arguments.contains("info") {
            return failure("rbd: error opening image: No such file or directory")
        }
        if arguments.contains("create"), !didBlockCreate {
            didBlockCreate = true
            createStarted = true
            let waiters = startWaiters
            startWaiters.removeAll()
            for waiter in waiters { waiter.resume() }
            await withCheckedContinuation { createContinuation = $0 }
        }
        return success()
    }

    func waitUntilCreateStarts() async {
        if createStarted { return }
        await withCheckedContinuation { startWaiters.append($0) }
    }

    func releaseCreate() {
        createContinuation?.resume()
        createContinuation = nil
    }

    private func success() -> ProcessResult {
        ProcessResult(terminationStatus: 0, standardOutput: Data(), standardError: Data())
    }

    private func failure(_ output: String) -> ProcessResult {
        ProcessResult(
            terminationStatus: 1, standardOutput: Data(), standardError: Data(output.utf8))
    }
}

private struct CephStaticImageSource: ImageSource {
    let path: String
    func localImagePath(for _: ImageInfo, kind _: ArtifactKind) async throws -> String { path }
}

@Suite("Ceph RBD storage backend")
struct CephRBDStorageBackendTests {

    @Test(
        "Only an absent image or snapshot reads as not found",
        arguments: [
            ("rbd: error opening image vol-1: (2) No such file or directory", true),
            ("rbd: error opening image: No such file or directory", true),
            ("failed to remove snapshot: No such file or directory", true),
            ("rbd: rename error: (2) No such file or directory", true),
            // A refused credential, or a blocklisted client.
            ("rbd: error opening image vol-1: (1) Operation not permitted", false),
            ("rbd: error opening image vol-1: (13) Permission denied", false),
            ("rbd: error opening image vol-1: (108) Cannot send after transport endpoint shutdown", false),
            // ENOENT about the client, not about the image.
            (
                "unable to find a keyring on /etc/ceph/ceph.client.strato.keyring: (2) No such file or directory\n"
                    + "rbd: couldn't connect to the cluster!", false
            ),
            ("rbd: error opening pool 'volumes': (2) No such file or directory", false),
            // Two errnos: the second one is the failure.
            ("rbd: (2) No such file or directory\nrbd: (1) Operation not permitted", false),
        ] as [(String, Bool)])
    func notFoundMeansTheImageIsAbsent(output: String, isAbsent: Bool) {
        let result = ProcessResult(
            terminationStatus: 2, standardOutput: Data(), standardError: Data(output.utf8))
        #expect(CephRBDStorageBackend.isNotFound(result) == isAbsent)
    }
    private static let clusterId = UUID(uuidString: "11111111-2222-4333-8444-555555555555")!
    private static let credentialId = UUID(uuidString: "aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee")!
    private static let fsid = "12345678-1234-4234-8234-123456789abc"
    private static let volumeId = "99999999-8888-4777-8666-555555555555"
    private static let secret = "AQB-top-secret-cephx-value=="
    private static let keyring = """
        [client.strato-project]
            key = \(secret)
            caps mon = "profile rbd"
            caps osd = "profile rbd pool=volumes namespace=project-a"
        """

    private func configuration(keyring: String = Self.keyring, pool: String = "volumes") -> CephVolumeStorage {
        CephVolumeStorage(
            clusterId: Self.clusterId,
            fsid: Self.fsid,
            pool: pool,
            namespace: "project-a",
            clientName: "client.strato-project",
            monEndpoints: ["v2:mon-a.example:3300", "v2:[2001:db8::10]:3300"],
            credentialId: Self.credentialId,
            keyring: keyring,
            messengerMode: .secure)
    }

    private func makeBackend(
        root: String, recorder: CephCommandRecorder,
        imageSource: (any ImageSource)? = nil,
        pool: String = "volumes", secretReadBarrier: CephSecretReadBarrier? = nil
    ) -> CephRBDStorageBackend {
        CephRBDStorageBackend(
            logger: Logger(label: "ceph-test"),
            configuration: configuration(pool: pool),
            imageSource: imageSource,
            rbdPath: "/fake/rbd",
            virshPath: "/fake/virsh",
            qemuImgPath: "/fake/qemu-img",
            clientRoot: root,
            scratchDirectory: URL(fileURLWithPath: "\(root)/scratch"),
            runSubprocess: { executable, arguments, _ in
                if arguments.first == "secret-set-value",
                    let index = arguments.firstIndex(of: "--file")
                {
                    try await secretReadBarrier?.read(arguments[index + 1])
                }
                return await recorder.run(executable, arguments)
            })
    }

    private func imageInfo() -> ImageInfo {
        ImageInfo(
            imageId: UUID(), projectId: UUID(), architecture: .x86_64,
            artifacts: [
                ArtifactInfo(
                    kind: .diskImage, filename: "source.qcow2",
                    checksum: String(repeating: "a", count: 64), size: 1024,
                    downloadURL: "https://control.invalid/source")
            ])
    }

    @Test("Creation pins exact features and reports canonical non-secret RBD coordinates")
    func createUsesPinnedFeaturesAndCanonicalAttachment() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("ceph-backend-\(UUID().uuidString)").path
        defer { try? FileManager.default.removeItem(atPath: root) }
        let recorder = CephCommandRecorder()
        let backend = makeBackend(root: root, recorder: recorder)

        let attachment = try await backend.createVolume(
            volumeId: Self.volumeId, sizeBytes: 1_048_577, format: .raw)

        guard case .rbd(let rbd) = attachment.value else {
            Issue.record("expected an RBD attachment")
            return
        }
        #expect(rbd.pool == "volumes")
        #expect(rbd.image == "strato-volume-\(Self.volumeId)")
        #expect(rbd.namespace == "project-a")
        #expect(rbd.user == "strato-project")
        #expect(rbd.monEndpoints.values == ["v2:mon-a.example:3300", "v2:[2001:db8::10]:3300"])
        #expect(rbd.clusterID == Self.clusterId.uuidString)
        #expect(rbd.credentialID == Self.credentialId.uuidString)
        #expect(rbd.configPath.hasSuffix("/ceph.conf"))
        #expect(!String(describing: attachment).contains(Self.secret))

        let calls = await recorder.invocations
        let create = try #require(calls.first { $0.arguments.contains("create") })
        #expect(create.arguments.contains("2M"))
        let featureIndexes = create.arguments.indices.filter {
            create.arguments[$0] == "--image-feature"
        }
        #expect(featureIndexes.count == 2)
        #expect(create.arguments.contains("layering"))
        #expect(create.arguments.contains("exclusive-lock"))
        #expect(!create.arguments.contains(where: { $0.contains(Self.secret) }))
        #expect(!calls.contains { $0.executable.hasSuffix("virsh") })

        let config = try String(contentsOfFile: rbd.configPath, encoding: .utf8)
        #expect(config.contains("ms_client_mode = secure"))
        #expect(config.contains("ms_mon_client_mode = secure"))
        #expect(
            config.contains(
                "mon_host = [v2:mon-a.example:3300],[v2:[2001:db8::10]:3300]"))
        let keyringPath = CephRBDStorageBackend.keyringPath(
            root: root, clusterId: Self.clusterId, credentialId: Self.credentialId)
        let permissions =
            try FileManager.default.attributesOfItem(atPath: keyringPath)[.posixPermissions]
            as? NSNumber
        #expect(permissions?.intValue == 0o600)

        // Ceph 20 refuses either file without a newline at its end.
        #expect(config.hasSuffix("\n"))
        let keyring = try String(contentsOfFile: keyringPath, encoding: .utf8)
        #expect(keyring.hasSuffix("\n"))
        #expect(!keyring.hasSuffix("\n\n"))
    }

    @Test("Client preparation reclaims interrupted secret staging but retains active reader inputs")
    func preparationReclaimsSecretStagingOnly() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ceph-crash-\(UUID())").path
        defer { try? FileManager.default.removeItem(atPath: root) }
        let directory = CephRBDStorageBackend.clientDirectory(
            root: root, clusterId: Self.clusterId, credentialId: Self.credentialId)
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        let readerInput = directory + "/libvirt-secret.value." + UUID().uuidString
        let interrupted = readerInput + ".tmp." + UUID().uuidString
        let operatorFile = directory + "/libvirt-secret.value.operator.tmp." + UUID().uuidString
        for path in [readerInput, interrupted, operatorFile] {
            try Self.secret.write(toFile: path, atomically: false, encoding: .utf8)
        }
        let backend = makeBackend(root: root, recorder: CephCommandRecorder())
        _ = try await backend.createVolume(volumeId: Self.volumeId, sizeBytes: 1024, format: .raw)
        #expect(!FileManager.default.fileExists(atPath: interrupted))
        for path in [readerInput, operatorFile] {
            #expect(try String(contentsOfFile: path, encoding: .utf8) == Self.secret)
        }
    }

    @Test("An out-of-band deterministic image with incompatible features is never adopted")
    func existingImageFeaturesAreValidated() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("ceph-feature-validation-\(UUID().uuidString)").path
        defer { try? FileManager.default.removeItem(atPath: root) }
        let recorder = CephCommandRecorder(
            allImagesExist: true,
            features: ["layering", "exclusive-lock", "object-map"])
        let backend = makeBackend(root: root, recorder: recorder)

        do {
            _ = try await backend.createVolume(
                volumeId: Self.volumeId, sizeBytes: 2 * 1024 * 1024, format: .raw)
            Issue.record("an incompatible existing image must fail closed")
        } catch let error as StorageBackendError {
            #expect(error.localizedDescription.contains("feature set is incompatible"))
        }
        let calls = await recorder.invocations
        #expect(!calls.contains { $0.arguments.contains("create") })
    }

    @Test("An interrupted snapshot removal neither hides the volume nor leaks its space")
    func interruptedSnapshotRemovalIsFinished() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("ceph-snapshot-trash-\(UUID().uuidString)").path
        defer { try? FileManager.default.removeItem(atPath: root) }
        let recorder = CephCommandRecorder()
        let backend = makeBackend(root: root, recorder: recorder)
        let volume = try await backend.createVolume(
            volumeId: Self.volumeId, sizeBytes: 2 * 1024 * 1024, format: .raw)
        let (interrupted, kept) = (UUID().uuidString, UUID().uuidString)
        for snapshot in [interrupted, kept] {
            _ = try await backend.createSnapshot(
                volumeId: Self.volumeId, snapshotId: snapshot, attachment: volume)
        }

        await recorder.interruptSnapshotRemoval()
        await #expect(throws: StorageBackendError.self) {
            try await backend.deleteSnapshot(volumeId: Self.volumeId, snapshotId: interrupted)
        }
        #expect(await recorder.trashedSnapshots.count == 1)
        #expect(try await backend.inspectVolume(volumeId: Self.volumeId) != nil)

        try await backend.deleteSnapshot(volumeId: Self.volumeId, snapshotId: interrupted)
        #expect(await recorder.trashedSnapshots.isEmpty)
        try await backend.deleteSnapshot(volumeId: Self.volumeId, snapshotId: interrupted)
        try await backend.deleteSnapshot(volumeId: Self.volumeId, snapshotId: kept)
    }

    @Test("QEMU preparation installs a libvirt secret through a file, never argv")
    func qemuSecretUsesProtectedFile() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("ceph-secret-\(UUID().uuidString)").path
        defer { try? FileManager.default.removeItem(atPath: root) }
        let recorder = CephCommandRecorder()
        let backend = makeBackend(root: root, recorder: recorder)
        let attachment = try await backend.createVolume(
            volumeId: Self.volumeId, sizeBytes: 2 * 1024 * 1024, format: .raw)

        try await backend.prepareAttachmentForQEMU(attachment)

        let calls = await recorder.invocations
        let secretSet = try #require(calls.first { $0.arguments.contains("secret-set-value") })
        #expect(secretSet.arguments.contains("--file"))
        // The key is base64 already. As plain text it would be encoded twice,
        // and Ceph would refuse the guest.
        #expect(!secretSet.arguments.contains("--plain"))
        #expect(!calls.flatMap(\.arguments).contains(where: { $0.contains(Self.secret) }))
        #expect(!calls.flatMap(\.arguments).contains(where: { $0.contains(Self.keyring) }))
    }

    @Test("A failed libvirt secret installation removes its transient input and can retry")
    func failedSecretInstallationCleansInput() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("ceph-secret-failure-\(UUID().uuidString)").path
        defer { try? FileManager.default.removeItem(atPath: root) }
        let recorder = CephCommandRecorder()
        let backend = makeBackend(root: root, recorder: recorder)
        let attachment = try await backend.createVolume(
            volumeId: Self.volumeId, sizeBytes: 2 * 1024 * 1024, format: .raw)
        await recorder.failSecretSetOnce()

        await #expect(throws: StorageBackendError.self) {
            try await backend.prepareAttachmentForQEMU(attachment)
        }
        try await backend.prepareAttachmentForQEMU(attachment)

        let calls = await recorder.invocations.filter { $0.arguments.first == "secret-set-value" }
        #expect(calls.count == 2)
        let paths = calls.compactMap { call -> String? in
            guard let index = call.arguments.firstIndex(of: "--file") else { return nil }
            return call.arguments[index + 1]
        }
        #expect(Set(paths).count == 2)
        #expect(paths.allSatisfy { !FileManager.default.fileExists(atPath: $0) })
    }

    @Test("Two pools sharing a credential retain independent virsh inputs until each reader finishes")
    func sharedCredentialSecretInputsAreIndependent() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("ceph-concurrent-secret-\(UUID().uuidString)").path
        defer { try? FileManager.default.removeItem(atPath: root) }
        let recorder = CephCommandRecorder()
        let barrier = CephSecretReadBarrier()
        let first = makeBackend(root: root, recorder: recorder, secretReadBarrier: barrier)
        let second = makeBackend(root: root, recorder: recorder, pool: "other-pool", secretReadBarrier: barrier)
        let firstAttachment = try await first.createVolume(
            volumeId: Self.volumeId, sizeBytes: 2 * 1024 * 1024, format: .raw)
        let secondAttachment = try await second.createVolume(
            volumeId: Self.volumeId, sizeBytes: 2 * 1024 * 1024, format: .raw)

        let firstPreparation = Task { try await first.prepareAttachmentForQEMU(firstAttachment) }
        await barrier.waitUntilBlocked()
        do {
            try await second.prepareAttachmentForQEMU(secondAttachment)
        } catch {
            await barrier.release()
            _ = try? await firstPreparation.value
            throw error
        }
        await barrier.release()
        try await firstPreparation.value

        let paths = await barrier.paths
        #expect(paths.count == 2)
        #expect(Set(paths).count == 2)
        #expect(paths.allSatisfy { !FileManager.default.fileExists(atPath: $0) })
    }

    @Test("Subprocess output cannot echo a key into the observed error")
    func commandErrorsAreSecretSafe() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("ceph-error-\(UUID().uuidString)").path
        defer { try? FileManager.default.removeItem(atPath: root) }
        let recorder = CephCommandRecorder()
        await recorder.failCreate(echoing: "failed with \(Self.secret)")
        let backend = makeBackend(root: root, recorder: recorder)

        do {
            _ = try await backend.createVolume(
                volumeId: Self.volumeId, sizeBytes: 1024 * 1024, format: .raw)
            Issue.record("expected create to fail")
        } catch {
            #expect(!error.localizedDescription.contains(Self.secret))
            #expect(!String(describing: error).contains(Self.secret))
        }
    }

    @Test("Monitor endpoint validation accepts v2 DNS and bracketed IPv6 only")
    func validatesMonitorEndpoints() {
        #expect(CephRBDStorageBackend.validate(monEndpoint: "v2:mon.example:3300"))
        #expect(CephRBDStorageBackend.validate(monEndpoint: "v2:[2001:db8::1]:3300"))
        #expect(!CephRBDStorageBackend.validate(monEndpoint: "mon.example:6789"))
        #expect(!CephRBDStorageBackend.validate(monEndpoint: "v2:2001:db8::1:3300"))
        #expect(!CephRBDStorageBackend.validate(monEndpoint: "v2:[2001:db8::1]"))
    }

    @Test("Keyring parsing binds the key to the configured cephx client")
    func keyringIdentityIsChecked() throws {
        #expect(
            try CephRBDStorageBackend.parseKey(
                from: Self.keyring, expectedClientName: "client.strato-project") == Self.secret)
        #expect(throws: StorageBackendError.self) {
            try CephRBDStorageBackend.parseKey(
                from: Self.keyring, expectedClientName: "client.someone-else")
        }
    }

    @Test("Ceph size arguments round up to whole MiB")
    func sizeArgumentsUseDocumentedUnits() {
        #expect(CephRBDStorageBackend.sizeArgument(bytes: 1) == "1M")
        #expect(CephRBDStorageBackend.sizeArgument(bytes: 1_048_576) == "1M")
        #expect(CephRBDStorageBackend.sizeArgument(bytes: 1_048_577) == "2M")
    }

    @Test(arguments: [8, 72, 104])
    func imageImportRejectsExternalReferencesBeforeQemu(offset: Int) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("unsafe-import-\(UUID())").path
        defer { try? FileManager.default.removeItem(atPath: root) }
        try FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)
        var bytes = [UInt8](repeating: 0, count: 512)
        bytes.replaceSubrange(0..<4, with: [0x51, 0x46, 0x49, 0xFB])
        bytes[7] = 3; bytes[23] = 9; bytes[103] = 104
        if offset == 104 {
            bytes.replaceSubrange(104..<108, with: [0x44, 0x41, 0x54, 0x41])
        } else {
            bytes[offset + 7] = 4
        }
        let source = "\(root)/unsafe.qcow2"
        try Data(bytes).write(to: URL(fileURLWithPath: source))
        let recorder = CephCommandRecorder()
        let backend = makeBackend(root: root, recorder: recorder, imageSource: CephStaticImageSource(path: source))
        await #expect(throws: StorageBackendError.self) {
            try await backend.createVolumeFromImage(
                volumeId: Self.volumeId, imageInfo: imageInfo(),
                format: .raw, artifactKind: .diskImage)
        }
        let calls = await recorder.invocations
        #expect(!calls.contains { $0.executable.hasSuffix("qemu-img") || $0.arguments.contains("import") })
    }

    @Test("A qcow2 image is converted to protected raw staging before import")
    func imageImportConvertsNonRawSource() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("ceph-import-\(UUID().uuidString)").path
        defer { try? FileManager.default.removeItem(atPath: root) }
        try FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)
        let source = "\(root)/source.qcow2"
        var bytes = [UInt8](repeating: 0, count: 512)
        bytes.replaceSubrange(0..<4, with: [0x51, 0x46, 0x49, 0xFB])
        bytes[7] = 3; bytes[23] = 9; bytes[103] = 104
        try Data(bytes).write(to: URL(fileURLWithPath: source))
        let recorder = CephCommandRecorder(sourceFormat: "qcow2")
        await recorder.replaceBeforeProbe(path: source, bytes: Data([0x51, 0x46, 0x49, 0xFB]))
        let backend = makeBackend(
            root: root, recorder: recorder,
            imageSource: CephStaticImageSource(path: source))

        _ = try await backend.createVolumeFromImage(
            volumeId: Self.volumeId, imageInfo: imageInfo(), format: .raw,
            artifactKind: .diskImage)

        let calls = await recorder.invocations
        #expect(await recorder.probedBytes == Data(bytes))
        let inspected = try #require(calls.first { $0.executable.hasSuffix("qemu-img") }?.arguments.last)
        // The system's temporary directory may be in memory, too small for an image.
        #expect(inspected.hasPrefix("\(root)/scratch/"))
        #expect(!FileManager.default.fileExists(atPath: inspected))
        let conversion = try #require(
            calls.first {
                $0.executable.hasSuffix("qemu-img") && $0.arguments.first == "convert"
            })
        #expect(conversion.arguments.prefix(5) == ["convert", "-f", "qcow2", "-O", "raw"])
        let stagedRaw = try #require(conversion.arguments.last)
        #expect(stagedRaw.hasPrefix("\(root)/scratch/"))
        #expect(stagedRaw.hasSuffix("/image.raw"))
        let imported = try #require(calls.first { $0.arguments.contains("import") })
        #expect(imported.arguments.contains(stagedRaw))
        #expect(!imported.arguments.contains(source))
        let stagingCoordinate = "volumes/project-a/strato-import-\(Self.volumeId)"
        let finalCoordinate = "volumes/project-a/strato-volume-\(Self.volumeId)"
        #expect(imported.arguments.contains(stagingCoordinate))
        #expect(!imported.arguments.contains(finalCoordinate))
        let publish = try #require(calls.first { $0.arguments.contains("mv") })
        #expect(publish.arguments.suffix(3) == ["mv", stagingCoordinate, finalCoordinate])
        #expect(!FileManager.default.fileExists(atPath: (stagedRaw as NSString).deletingLastPathComponent))
    }

    @Test("A failed import never publishes or adopts partial image bytes")
    func failedImportCleansDeterministicStaging() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("ceph-import-failure-\(UUID().uuidString)").path
        defer { try? FileManager.default.removeItem(atPath: root) }
        try FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)
        let source = "\(root)/source.raw"
        try Data("raw-image".utf8).write(to: URL(fileURLWithPath: source))
        let recorder = CephCommandRecorder()
        await recorder.failImportAfterMutation()
        let backend = makeBackend(
            root: root, recorder: recorder,
            imageSource: CephStaticImageSource(path: source))

        do {
            _ = try await backend.createVolumeFromImage(
                volumeId: Self.volumeId, imageInfo: imageInfo(), format: .raw,
                artifactKind: .diskImage)
            Issue.record("expected import failure")
        } catch is StorageBackendError {}

        #expect(try await backend.inspectVolume(volumeId: Self.volumeId) == nil)
        let stagingCoordinate = "volumes/project-a/strato-import-\(Self.volumeId)"
        let finalCoordinate = "volumes/project-a/strato-volume-\(Self.volumeId)"
        var calls = await recorder.invocations
        let failedImport = try #require(calls.first { $0.arguments.contains("import") })
        #expect(failedImport.arguments.contains(stagingCoordinate))
        #expect(!failedImport.arguments.contains(finalCoordinate))
        #expect(calls.contains { $0.arguments.suffix(2) == ["rm", stagingCoordinate] })
        #expect(!calls.contains { $0.arguments.contains("mv") })

        _ = try await backend.createVolumeFromImage(
            volumeId: Self.volumeId, imageInfo: imageInfo(), format: .raw,
            artifactKind: .diskImage)
        #expect(try await backend.inspectVolume(volumeId: Self.volumeId) != nil)
        calls = await recorder.invocations
        #expect(
            calls.contains {
                $0.arguments.suffix(3) == ["mv", stagingCoordinate, finalCoordinate]
            })
    }

    @Test("Typed lifecycle operations stay scoped to one namespace and credential")
    func lifecycleCommandsAreScoped() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("ceph-lifecycle-\(UUID().uuidString)").path
        defer { try? FileManager.default.removeItem(atPath: root) }
        let recorder = CephCommandRecorder()
        let backend = makeBackend(root: root, recorder: recorder)
        let snapshotId = "22222222-3333-4444-8555-666666666666"
        let purgedSnapshotId = "33333333-4444-4555-8666-777777777777"
        let targetId = "77777777-6666-4555-8444-333333333333"
        let coordinate = "volumes/project-a/strato-volume-\(Self.volumeId)"
        let targetCoordinate = "volumes/project-a/strato-volume-\(targetId)"
        let cloneStagingCoordinate = "volumes/project-a/strato-clone-\(targetId)"

        let attachment = try await backend.createVolume(
            volumeId: Self.volumeId, sizeBytes: 2 * 1024 * 1024, format: .raw)
        let info = try await backend.volumeInfo(attachment: attachment)
        #expect(info.virtualSize == 2 * 1024 * 1024)
        #expect(info.format == DiskFormat.raw.protocolValue)

        try await backend.resizeVolume(
            attachment: attachment, newSizeBytes: 3 * 1024 * 1024 + 1)
        let snapshot = try await backend.createSnapshot(
            volumeId: Self.volumeId, snapshotId: snapshotId, attachment: attachment)
        #expect(
            snapshot
                == "rbd://volumes/project-a/strato-volume-\(Self.volumeId)@strato-snapshot-\(snapshotId)")
        #expect(
            try await backend.createSnapshot(
                volumeId: Self.volumeId, snapshotId: snapshotId, attachment: attachment)
                == snapshot)

        let clone = try await backend.cloneVolume(
            sourceVolumeId: Self.volumeId, sourceAttachment: attachment,
            targetVolumeId: targetId)
        #expect(try await backend.volumeInfo(attachment: clone).virtualSize == 2 * 1024 * 1024)
        try await backend.deleteSnapshot(volumeId: Self.volumeId, snapshotId: snapshotId)
        _ = try await backend.createSnapshot(
            volumeId: Self.volumeId, snapshotId: purgedSnapshotId,
            attachment: attachment)
        try await backend.deleteVolume(volumeId: targetId)
        try await backend.deleteVolume(volumeId: Self.volumeId)

        let calls = await recorder.invocations.filter { $0.executable == "/fake/rbd" }
        let configPath = CephRBDStorageBackend.configPath(
            root: root, clusterId: Self.clusterId, credentialId: Self.credentialId)
        let keyringPath = CephRBDStorageBackend.keyringPath(
            root: root, clusterId: Self.clusterId, credentialId: Self.credentialId)
        let scope = [
            "--conf", configPath,
            "--name", "client.strato-project",
            "--keyring", keyringPath,
        ]
        #expect(calls.allSatisfy { Array($0.arguments.prefix(scope.count)) == scope })

        let resize = try #require(calls.first { $0.arguments.contains("resize") })
        #expect(Array(resize.arguments.dropFirst(scope.count)) == ["resize", coordinate, "--size", "4M"])
        let infoCall = try #require(
            calls.first {
                Array($0.arguments.dropFirst(scope.count))
                    == ["info", "--format", "json", coordinate]
            })
        #expect(infoCall.executable == "/fake/rbd")
        let deterministicSnapshot = "\(coordinate)@strato-snapshot-\(snapshotId)"
        #expect(
            calls.filter {
                Array($0.arguments.dropFirst(scope.count))
                    == ["snap", "create", deterministicSnapshot]
            }.count == 1)
        let cloneCall = try #require(calls.first { $0.arguments.contains("clone") })
        let cloneArguments = Array(cloneCall.arguments.dropFirst(scope.count))
        #expect(cloneArguments.first == "clone")
        #expect(cloneArguments.contains(cloneStagingCoordinate))
        #expect(!cloneArguments.contains(targetCoordinate))
        #expect(cloneArguments.filter { $0 == "--image-feature" }.count == 2)
        #expect(cloneArguments.contains("layering"))
        #expect(cloneArguments.contains("exclusive-lock"))
        #expect(
            calls.contains {
                Array($0.arguments.dropFirst(scope.count))
                    == ["mv", cloneStagingCoordinate, targetCoordinate]
            })
        #expect(
            calls.contains {
                Array($0.arguments.dropFirst(scope.count))
                    == ["snap", "rm", deterministicSnapshot]
            })
        #expect(
            calls.contains {
                Array($0.arguments.dropFirst(scope.count)) == ["rm", targetCoordinate]
            })
        #expect(calls.contains { Array($0.arguments.dropFirst(scope.count)) == ["rm", coordinate] })
        let sourcePurge = try #require(
            calls.firstIndex {
                Array($0.arguments.dropFirst(scope.count)) == ["snap", "purge", coordinate]
            })
        let sourceRemove = try #require(
            calls.firstIndex {
                Array($0.arguments.dropFirst(scope.count)) == ["rm", coordinate]
            })
        #expect(sourcePurge < sourceRemove)
    }

    @Test("A restore whose record was not written is done again")
    func restoreIsRepeatedUntilRecorded() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("ceph-restore-\(UUID().uuidString)").path
        defer { try? FileManager.default.removeItem(atPath: root) }
        let recorder = CephCommandRecorder()
        let backend = makeBackend(root: root, recorder: recorder)
        let snapshotId = "22222222-3333-4444-8555-666666666666"
        let attachment = try await backend.createVolume(
            volumeId: Self.volumeId, sizeBytes: 2 * 1024 * 1024, format: .raw)
        _ = try await backend.createSnapshot(
            volumeId: Self.volumeId, snapshotId: snapshotId, attachment: attachment)
        func restore() async throws {
            try await backend.restoreSnapshot(
                volumeId: Self.volumeId, snapshotId: snapshotId, attachment: attachment,
                sizeBytes: 2 * 1024 * 1024, generation: 4)
        }

        await recorder.refuseNextMetadata()
        await #expect(throws: StorageBackendError.self) { try await restore() }
        #expect(try await backend.restoredGeneration(volumeId: Self.volumeId) == 0)
        try await restore()
        try await restore()

        #expect(try await backend.restoredGeneration(volumeId: Self.volumeId) == 4)
        let calls = await recorder.invocations.map(\.arguments)
        #expect(calls.count { $0.contains("rollback") } == 2)
        #expect(!calls.contains { $0.contains("resize") }, "the snapshot is as large as the volume")
    }

    @Test("Clone replay resumes deterministic staging before publishing the target")
    func cloneReplayPublishesStaging() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("ceph-clone-replay-\(UUID().uuidString)").path
        defer { try? FileManager.default.removeItem(atPath: root) }
        let recorder = CephCommandRecorder()
        let backend = makeBackend(root: root, recorder: recorder)
        let targetId = "77777777-6666-4555-8444-333333333333"
        let source = try await backend.createVolume(
            volumeId: Self.volumeId, sizeBytes: 2 * 1024 * 1024, format: .raw)
        await recorder.failMoveOnce()

        do {
            _ = try await backend.cloneVolume(
                sourceVolumeId: Self.volumeId, sourceAttachment: source,
                targetVolumeId: targetId)
            Issue.record("expected an interrupted clone")
        } catch is StorageBackendError {}

        #expect(try await backend.inspectVolume(volumeId: targetId) == nil)
        let replayed = try await backend.cloneVolume(
            sourceVolumeId: Self.volumeId, sourceAttachment: source,
            targetVolumeId: targetId)
        #expect(try await backend.volumeInfo(attachment: replayed).virtualSize == 2 * 1024 * 1024)

        // Model a caller replay after the final name became visible.
        _ = try await backend.cloneVolume(
            sourceVolumeId: Self.volumeId, sourceAttachment: source,
            targetVolumeId: targetId)

        let calls = await recorder.invocations
        #expect(calls.filter { $0.arguments.contains("clone") }.count == 1)
        #expect(!calls.contains { $0.arguments.contains("flatten") })
        let staging = "volumes/project-a/strato-clone-\(targetId)"
        let target = "volumes/project-a/strato-volume-\(targetId)"
        #expect(calls.contains { $0.arguments.suffix(3) == ["mv", staging, target] })
        let transientSnapshot = "strato-clone-\(targetId)"
        #expect(
            calls.filter {
                $0.arguments.contains("create")
                    && $0.arguments.contains(where: { $0.hasSuffix("@\(transientSnapshot)") })
            }.count == 1)
        // The clone reads through this snapshot for as long as it exists.
        try await backend.deleteVolume(volumeId: targetId)
        #expect(
            await recorder.invocations.contains {
                $0.arguments.contains("rm")
                    && $0.arguments.contains(where: { $0.hasSuffix("@\(transientSnapshot)") })
            })
        #expect(await recorder.imageNames() == ["strato-volume-\(Self.volumeId)"])
    }

    @Test("A volume cloned from a clone keeps working when both are deleted, and frees them last")
    func chainedClonesOutliveTheirSources() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("ceph-clone-chain-\(UUID().uuidString)").path
        defer { try? FileManager.default.removeItem(atPath: root) }
        let recorder = CephCommandRecorder()
        let backend = makeBackend(root: root, recorder: recorder)
        let volumes = (0...CephRBDStorageBackend.maximumAncestors + 1).map { _ in UUID().uuidString }
        var attachment = try await backend.createVolume(volumeId: volumes[0], sizeBytes: 1024, format: .raw)
        for (source, target) in zip(volumes, volumes.dropFirst().dropLast()) {
            attachment = try await backend.cloneVolume(
                sourceVolumeId: source, sourceAttachment: attachment, targetVolumeId: target)
        }
        let (deepest, copy) = (volumes[volumes.count - 2], volumes.last!)
        // The first try is cut short after the copy, and before its source is free.
        let unused = "volumes/project-a/strato-volume-\(deepest.lowercased())@strato-clone-\(copy.lowercased())"
        await recorder.failUnprotectOnce(unused)
        await #expect(throws: StorageBackendError.self) {
            _ = try await backend.cloneVolume(
                sourceVolumeId: deepest, sourceAttachment: attachment, targetVolumeId: copy)
        }
        #expect(try await backend.inspectVolume(volumeId: copy) == nil)
        #expect(await recorder.snapshotNames().contains(unused))
        _ = try await backend.cloneVolume(
            sourceVolumeId: deepest, sourceAttachment: attachment, targetVolumeId: copy)
        #expect(try await backend.inspectVolume(volumeId: copy) != nil)
        // A full copy leaves nothing behind on a source that stays in use.
        #expect(await !recorder.snapshotNames().contains(unused))
        #expect(await !recorder.imageNames().contains("strato-clone-marker-\(copy.lowercased())"))
        // Only the last one would have had too many ancestors.
        let flattened = await recorder.invocations.map(\.arguments).filter { $0.contains("flatten") }
        #expect(flattened.map(\.last) == ["volumes/project-a/strato-clone-\(volumes.last!.lowercased())"])

        for volume in volumes.dropLast(2) { try await backend.deleteVolume(volumeId: volume) }
        #expect(
            await recorder.imageNames().count { $0.hasPrefix("strato-retired-") }
                == CephRBDStorageBackend.maximumAncestors)
        try await backend.deleteVolume(volumeId: volumes[volumes.count - 2])
        #expect(await !recorder.imageNames().contains { $0.hasPrefix("strato-retired-") })
        try await backend.deleteVolume(volumeId: volumes.last!)
        #expect(await recorder.imageNames().isEmpty)
    }

    @Test("A deleted clone's snapshot goes with a later deletion when its own removal is cut short")
    func cutShortCloneCleanupIsFinished() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("ceph-clone-released-\(UUID().uuidString)").path
        defer { try? FileManager.default.removeItem(atPath: root) }
        let recorder = CephCommandRecorder()
        let backend = makeBackend(root: root, recorder: recorder)
        let (source, clone, second, other) = (
            UUID().uuidString, UUID().uuidString, UUID().uuidString, UUID().uuidString
        )
        let sourceDisk = try await backend.createVolume(volumeId: source, sizeBytes: 1024, format: .raw)
        let cloneDisk = try await backend.cloneVolume(
            sourceVolumeId: source, sourceAttachment: sourceDisk, targetVolumeId: clone)
        _ = try await backend.cloneVolume(
            sourceVolumeId: clone, sourceAttachment: cloneDisk, targetVolumeId: second)
        _ = try await backend.createVolume(volumeId: other, sizeBytes: 1024, format: .raw)
        try await backend.deleteVolume(volumeId: clone)

        // The retired clone goes with its own clone, but the source keeps the snapshot.
        let sourceImage = "strato-volume-\(source.lowercased())"
        let snapshot = "volumes/project-a/\(sourceImage)@strato-clone-\(clone.lowercased())"
        await recorder.failUnprotectOnce(snapshot)
        try await backend.deleteVolume(volumeId: second)
        #expect(await recorder.snapshotNames() == [snapshot])

        try await backend.deleteVolume(volumeId: other)
        #expect(await recorder.snapshotNames().isEmpty)
        #expect(await recorder.imageNames() == [sourceImage])

        // The same for a clone that never had clones of its own. Nobody deletes
        // it again, because it is gone.
        let last = UUID().uuidString
        _ = try await backend.cloneVolume(
            sourceVolumeId: source, sourceAttachment: sourceDisk, targetVolumeId: last)
        await recorder.failUnprotectOnce("volumes/project-a/\(sourceImage)@strato-clone-\(last.lowercased())")
        await #expect(throws: StorageBackendError.self) { try await backend.deleteVolume(volumeId: last) }
        #expect(try await backend.inspectVolume(volumeId: last) == nil)
        try await backend.deleteVolume(volumeId: UUID().uuidString)
        #expect(await recorder.snapshotNames().isEmpty)
        #expect(await recorder.imageNames() == [sourceImage])
    }

    @Test("Volumes are cloned from an image base, which goes with its last clone")
    func imageBaseClones() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("ceph-image-base-\(UUID().uuidString)").path
        defer { try? FileManager.default.removeItem(atPath: root) }
        let recorder = CephCommandRecorder()
        let backend = makeBackend(root: root, recorder: recorder)
        let (base, first, second) = (UUID().uuidString, UUID().uuidString, UUID().uuidString)
        #expect(try await backend.cloneImageBase(baseVolumeId: base, targetVolumeId: first) == nil)
        _ = try await backend.createVolume(volumeId: base, sizeBytes: 1024, format: .raw)

        async let firstClone = backend.cloneImageBase(baseVolumeId: base, targetVolumeId: first)
        async let secondClone = backend.cloneImageBase(baseVolumeId: base, targetVolumeId: second)
        #expect(try await firstClone != nil)
        #expect(try await secondClone != nil)

        let calls = await recorder.invocations.map(\.arguments)
        let clones = calls.filter { $0.contains("clone") }
        #expect(clones.count == 2)
        // Format 2 clones have a feature that krbd and this backend refuse.
        #expect(clones.allSatisfy { $0.suffix(2) == ["--rbd-default-clone-format", "1"] })
        #expect(calls.filter { $0.contains("create") && $0.contains("snap") }.count == 1)

        try await backend.deleteVolume(volumeId: base)
        #expect(try await backend.inspectVolume(volumeId: base) == nil)
        let retired = "strato-retired-\(base.lowercased())"
        #expect(await recorder.imageNames().contains(retired))
        try await backend.deleteVolume(volumeId: first)
        #expect(await recorder.imageNames().contains(retired))
        try await backend.deleteVolume(volumeId: second)
        #expect(await recorder.imageNames().isEmpty)
    }

    @Test("Deleting an interrupted clone removes staging and its protected source snapshot")
    func deleteCleansInterruptedClone() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("ceph-clone-delete-\(UUID().uuidString)").path
        defer { try? FileManager.default.removeItem(atPath: root) }
        let recorder = CephCommandRecorder()
        let backend = makeBackend(root: root, recorder: recorder)
        let targetId = "77777777-6666-4555-8444-333333333333"
        let source = try await backend.createVolume(
            volumeId: Self.volumeId, sizeBytes: 2 * 1024 * 1024, format: .raw)
        await recorder.failMoveOnce()

        do {
            _ = try await backend.cloneVolume(
                sourceVolumeId: Self.volumeId, sourceAttachment: source,
                targetVolumeId: targetId)
            Issue.record("expected an interrupted clone")
        } catch is StorageBackendError {}

        try await backend.deleteVolume(volumeId: targetId)

        let calls = await recorder.invocations.map(\.arguments)
        let staging = "volumes/project-a/strato-clone-\(targetId)"
        let importStaging = "volumes/project-a/strato-import-\(targetId)"
        let marker = "volumes/project-a/strato-released-marker-\(targetId)"
        let sourceSnapshot =
            "volumes/project-a/strato-volume-\(Self.volumeId)@strato-clone-\(targetId)"
        #expect(calls.contains { $0.suffix(2) == ["rm", staging] })
        #expect(calls.contains { $0.suffix(2) == ["rm", importStaging] })
        #expect(calls.contains { $0.suffix(3) == ["snap", "unprotect", sourceSnapshot] })
        #expect(calls.contains { $0.suffix(2) == ["rm", marker] })
    }

    @Test("Snapshot replay succeeds when Ceph committed before its reply was lost")
    func snapshotCreateRechecksClusterState() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("ceph-snapshot-replay-\(UUID().uuidString)").path
        defer { try? FileManager.default.removeItem(atPath: root) }
        let recorder = CephCommandRecorder()
        let backend = makeBackend(root: root, recorder: recorder)
        let attachment = try await backend.createVolume(
            volumeId: Self.volumeId, sizeBytes: 2 * 1024 * 1024, format: .raw)
        let snapshotId = "22222222-3333-4444-8555-666666666666"
        await recorder.failSnapshotCreateAfterMutation()

        let snapshot = try await backend.createSnapshot(
            volumeId: Self.volumeId, snapshotId: snapshotId, attachment: attachment)

        #expect(snapshot.contains("strato-snapshot-\(snapshotId)"))
        let calls = await recorder.invocations
        #expect(calls.filter { $0.arguments.contains("ls") }.count == 2)
        #expect(calls.filter { $0.arguments.contains("create") }.count == 2)
    }

    @Test("Registry inventory targets desired Ceph ids and never claims a namespace-wide list")
    func registryUsesTargetedInspection() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("ceph-registry-\(UUID().uuidString)").path
        defer { try? FileManager.default.removeItem(atPath: root) }
        let recorder = CephCommandRecorder(allImagesExist: true)
        let local = MockStorageBackend(logger: Logger(label: "local-test"))
        let configuration = configuration()
        let registry = StorageBackendRegistry(
            local: local,
            makeCeph: { configuration in
                CephRBDStorageBackend(
                    logger: Logger(label: "ceph-registry-test"),
                    configuration: configuration,
                    rbdPath: "/fake/rbd", virshPath: "/fake/virsh",
                    qemuImgPath: "/fake/qemu-img", clientRoot: root,
                    runSubprocess: { executable, arguments, _ in
                        await recorder.run(executable, arguments)
                    })
            })
        let first = UUID(uuidString: Self.volumeId)!
        let second = UUID(uuidString: "77777777-6666-4555-8444-333333333333")!
        let desired = [first, second].map {
            DesiredVolumeState(
                volumeId: $0, desiredStatus: .present, generation: 1,
                sizeBytes: 1024 * 1024, format: DiskFormat.raw.protocolValue,
                storage: .ceph(configuration))
        }

        let inventory = try await registry.inventory(desiredVolumes: desired)
        #expect(Set(inventory.keys) == Set([first.uuidString, second.uuidString]))
        let calls = await recorder.invocations
        #expect(calls.filter { $0.arguments.contains("info") }.count == 2)
        #expect(!calls.contains { $0.arguments.contains("ls") })
    }

    @Test("Credential cleanup removes sensitive files and retries libvirt undefine safely")
    func credentialCleanupIsIdempotentAndSecretSafe() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("ceph-revoke-\(UUID().uuidString)").path
        defer { try? FileManager.default.removeItem(atPath: root) }
        let directory = CephRBDStorageBackend.clientDirectory(
            root: root, clusterId: Self.clusterId, credentialId: Self.credentialId)
        try FileManager.default.createDirectory(
            atPath: directory, withIntermediateDirectories: true)
        let configPath = CephRBDStorageBackend.configPath(
            root: root, clusterId: Self.clusterId, credentialId: Self.credentialId)
        let keyringPath = CephRBDStorageBackend.keyringPath(
            root: root, clusterId: Self.clusterId, credentialId: Self.credentialId)
        let valuePath = (directory as NSString).appendingPathComponent("libvirt-secret.value")
        let markerPath = (directory as NSString).appendingPathComponent("libvirt-secret.xml")
        try "config \(Self.secret)".write(toFile: configPath, atomically: true, encoding: .utf8)
        try Self.keyring.write(toFile: keyringPath, atomically: true, encoding: .utf8)
        try Self.secret.write(toFile: valuePath, atomically: true, encoding: .utf8)
        try "<secret/>".write(toFile: markerPath, atomically: true, encoding: .utf8)
        let perCallPath = valuePath + "." + UUID().uuidString
        let interruptedPaths = [
            perCallPath, perCallPath + ".tmp." + UUID().uuidString,
            valuePath + ".tmp." + UUID().uuidString,
            keyringPath + ".tmp." + UUID().uuidString,
            configPath + ".tmp." + UUID().uuidString,
            configPath + ".tmp", keyringPath + ".tmp", valuePath + ".tmp",
        ]
        for path in interruptedPaths {
            try Self.secret.write(toFile: path, atomically: false, encoding: .utf8)
        }
        let recorder = CephCommandRecorder()
        await recorder.failSecretUndefineOnce()
        let revoker = CephCredentialRevoker(
            clientRoot: root, virshPath: "/fake/virsh",
            runSubprocess: { executable, arguments, _ in
                if arguments.first == "secret-undefine" {
                    for path in interruptedPaths {
                        #expect(!FileManager.default.fileExists(atPath: path))
                    }
                }
                return await recorder.run(executable, arguments)
            })

        do {
            try await revoker.revoke(
                clusterId: Self.clusterId, credentialId: Self.credentialId)
            Issue.record("expected the first libvirt cleanup to fail")
        } catch {
            #expect(!error.localizedDescription.contains(Self.secret))
        }
        #expect(!FileManager.default.fileExists(atPath: configPath))
        #expect(!FileManager.default.fileExists(atPath: keyringPath))
        #expect(!FileManager.default.fileExists(atPath: valuePath))
        #expect(FileManager.default.fileExists(atPath: markerPath))
        for path in interruptedPaths { #expect(!FileManager.default.fileExists(atPath: path)) }

        try await revoker.revoke(clusterId: Self.clusterId, credentialId: Self.credentialId)
        #expect(!FileManager.default.fileExists(atPath: directory))
        let calls = await recorder.invocations.filter {
            $0.executable.hasSuffix("virsh") && $0.arguments.first == "secret-undefine"
        }
        #expect(calls.count == 2)
        #expect(!calls.flatMap(\.arguments).contains { $0.contains(Self.secret) })
    }

    @Test("Revocation preserves operator files and refuses unsafe secret entries")
    func revocationPreservesUnownedEntries() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ceph-owned-\(UUID())").path
        defer { try? FileManager.default.removeItem(atPath: root) }
        let directory = CephRBDStorageBackend.clientDirectory(
            root: root, clusterId: Self.clusterId, credentialId: Self.credentialId)
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        let operatorFile = directory + "/operator.txt"
        try "operator".write(toFile: operatorFile, atomically: false, encoding: .utf8)
        let malformed = directory + "/libvirt-secret.value.operator"
        try "operator".write(toFile: malformed, atomically: false, encoding: .utf8)
        let unsafe = directory + "/libvirt-secret.value." + UUID().uuidString
        try FileManager.default.createSymbolicLink(atPath: unsafe, withDestinationPath: operatorFile)
        let owned = directory + "/libvirt-secret.value." + UUID().uuidString
        try Self.secret.write(toFile: owned, atomically: false, encoding: .utf8)
        let revoker = CephCredentialRevoker(clientRoot: root)
        await #expect(throws: CephCredentialRevocationError.self) {
            try await revoker.revoke(clusterId: Self.clusterId, credentialId: Self.credentialId)
        }
        #expect(!FileManager.default.fileExists(atPath: owned))
        #expect(try String(contentsOfFile: unsafe, encoding: .utf8) == "operator")
        try FileManager.default.removeItem(atPath: unsafe)
        try await revoker.revoke(clusterId: Self.clusterId, credentialId: Self.credentialId)
        for path in [operatorFile, malformed] {
            #expect(try String(contentsOfFile: path, encoding: .utf8) == "operator")
        }
        #expect(FileManager.default.fileExists(atPath: directory))
    }

    @Test("An unsafe secret marker cannot recursively remove operator files")
    func revocationRefusesDirectoryMarker() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ceph-marker-\(UUID())").path
        defer { try? FileManager.default.removeItem(atPath: root) }
        let directory = CephRBDStorageBackend.clientDirectory(
            root: root, clusterId: Self.clusterId, credentialId: Self.credentialId)
        let marker = directory + "/libvirt-secret.xml"
        try FileManager.default.createDirectory(atPath: marker, withIntermediateDirectories: true)
        let operatorFile = marker + "/operator.txt"
        try "operator".write(toFile: operatorFile, atomically: false, encoding: .utf8)
        let secret = directory + "/libvirt-secret.value." + UUID().uuidString
        try Self.secret.write(toFile: secret, atomically: false, encoding: .utf8)
        let revoker = CephCredentialRevoker(
            clientRoot: root,
            runSubprocess: { _, _, _ in
                Issue.record("unsafe marker must fail before libvirt")
                return ProcessResult(terminationStatus: 0, standardOutput: Data(), standardError: Data())
            })
        await #expect(throws: CephCredentialRevocationError.self) {
            try await revoker.revoke(clusterId: Self.clusterId, credentialId: Self.credentialId)
        }
        #expect(!FileManager.default.fileExists(atPath: secret))
        #expect(try String(contentsOfFile: operatorFile, encoding: .utf8) == "operator")
    }

    @Test("Overlapping revocations remain idempotent when another call removes the directory")
    func concurrentRevocationIsIdempotent() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ceph-double-revoke-\(UUID())").path
        defer { try? FileManager.default.removeItem(atPath: root) }
        let directory = CephRBDStorageBackend.clientDirectory(
            root: root, clusterId: Self.clusterId, credentialId: Self.credentialId)
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        try "<secret/>".write(toFile: directory + "/libvirt-secret.xml", atomically: false, encoding: .utf8)
        let barrier = CephRevocationBarrier()
        let revoker = CephCredentialRevoker(
            clientRoot: root,
            runSubprocess: { _, _, _ in
                await barrier.blockFirst()
                return ProcessResult(terminationStatus: 0, standardOutput: Data(), standardError: Data())
            })
        let first = Task { try await revoker.revoke(clusterId: Self.clusterId, credentialId: Self.credentialId) }
        await barrier.waitUntilBlocked()
        try await revoker.revoke(clusterId: Self.clusterId, credentialId: Self.credentialId)
        #expect(!FileManager.default.fileExists(atPath: directory))
        await barrier.release()
        try await first.value
    }

    @Test("Revocation deny-lists a credential before waiting for in-flight work")
    func revocationStopsInflightBackendFromRewritingCredential() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("ceph-revoke-race-\(UUID().uuidString)").path
        defer { try? FileManager.default.removeItem(atPath: root) }
        let runner = BlockingCephCreateRunner()
        let configuration = configuration()
        let registry = StorageBackendRegistry(
            local: MockStorageBackend(logger: Logger(label: "local-revoke-test")),
            makeCeph: { configuration in
                CephRBDStorageBackend(
                    logger: Logger(label: "ceph-revoke-race"),
                    configuration: configuration,
                    rbdPath: "/fake/rbd", virshPath: "/fake/virsh",
                    qemuImgPath: "/fake/qemu-img", clientRoot: root,
                    runSubprocess: { executable, arguments, _ in
                        await runner.run(executable, arguments)
                    })
            },
            credentialRevoker: CephCredentialRevoker(
                clientRoot: root, virshPath: "/fake/virsh",
                runSubprocess: { executable, arguments, _ in
                    await runner.run(executable, arguments)
                }))
        let selected = try await registry.backend(for: .ceph(configuration))
        let create = Task {
            try await selected.createVolume(
                volumeId: Self.volumeId, sizeBytes: 1024 * 1024, format: .raw)
        }
        await runner.waitUntilCreateStarts()
        let revoke = Task {
            try await registry.revokeCephCredential(
                clusterId: Self.clusterId, credentialId: Self.credentialId,
                activeStorages: [], activeAttachments: [])
        }

        var registryDeniedReuse = false
        for _ in 0..<100 {
            await Task.yield()
            do {
                _ = try await registry.backend(for: .ceph(configuration))
            } catch {
                registryDeniedReuse = true
                break
            }
        }
        #expect(registryDeniedReuse)
        await runner.releaseCreate()
        do {
            _ = try await create.value
            Issue.record("in-flight create must fail after credential invalidation")
        } catch is StorageBackendError {}
        try await revoke.value

        let directory = CephRBDStorageBackend.clientDirectory(
            root: root, clusterId: Self.clusterId, credentialId: Self.credentialId)
        #expect(!FileManager.default.fileExists(atPath: directory))
        let countBeforeReuse = await runner.invocations.count
        do {
            _ = try await selected.createVolume(
                volumeId: Self.volumeId, sizeBytes: 1024 * 1024, format: .raw)
            Issue.record("a stale backend reference must stay revoked")
        } catch is StorageBackendError {}
        #expect(await runner.invocations.count == countBeforeReuse)
    }

    @Test("A same-sync storage or VM attachment reference refuses credential cleanup")
    func activeReferencesBlockRevocation() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("ceph-revoke-reference-\(UUID().uuidString)").path
        defer { try? FileManager.default.removeItem(atPath: root) }
        let configuration = configuration()
        let registry = StorageBackendRegistry(
            local: MockStorageBackend(logger: Logger(label: "local-reference-test")),
            makeCeph: { _ in
                CephRBDStorageBackend(
                    logger: Logger(label: "ceph-reference-test"),
                    configuration: configuration,
                    rbdPath: "/fake/rbd", virshPath: "/fake/virsh",
                    clientRoot: root,
                    runSubprocess: { _, _, _ in
                        ProcessResult(
                            terminationStatus: 0, standardOutput: Data(), standardError: Data())
                    })
            }, credentialRevoker: CephCredentialRevoker(clientRoot: root))
        let attachment = DiskAttachment.rbd(
            pool: configuration.pool, image: "strato-volume-\(Self.volumeId)",
            namespace: configuration.namespace, user: "strato-project",
            monEndpoints: configuration.monEndpoints.values, clusterId: Self.clusterId,
            credentialId: Self.credentialId,
            configPath: CephRBDStorageBackend.configPath(
                root: root, clusterId: Self.clusterId, credentialId: Self.credentialId))

        for (storages, attachments) in [
            ([DesiredVolumeStorage.ceph(configuration)], [DiskAttachment]()),
            ([DesiredVolumeStorage](), [attachment]),
        ] {
            do {
                try await registry.revokeCephCredential(
                    clusterId: Self.clusterId, credentialId: Self.credentialId,
                    activeStorages: storages, activeAttachments: attachments)
                Issue.record("an active credential reference must refuse cleanup")
            } catch is CephCredentialRevocationError {}
        }
        _ = try await registry.backend(for: .ceph(configuration))
    }
    @Test func abortedRBDCommandBlocksStagingReuseUntilRecovery() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ceph-budget-\(UUID())").path
        defer { try? FileManager.default.removeItem(atPath: root) }
        let recorder = CephCommandRecorder()
        let recovery = root + "/recovered"
        let backend = CephRBDStorageBackend(
            logger: Logger(label: "rbd-budget"), configuration: configuration(),
            rbdPath: "/fake/rbd", clientRoot: root,
            runSubprocess: { executable, arguments, budget in
                if arguments.contains("create"), arguments.contains("volumes/project-a/strato-volume-" + Self.volumeId),
                    !FileManager.default.fileExists(atPath: recovery)
                {
                    #expect(budget == .mutation)
                    return try await SubprocessBudget.run(
                        URL(fileURLWithPath: "/bin/sh"), ["-c", "trap '' TERM; exec sleep 120"],
                        SubprocessBudget(timeout: .milliseconds(100), maxOutputBytes: budget.maxOutputBytes))
                }
                return await recorder.run(executable, arguments)
            })
        await #expect(throws: ProcessTimedOutError.self) {
            try await backend.createVolume(volumeId: Self.volumeId, sizeBytes: 1024, format: .raw)
        }
        let directory = CephRBDStorageBackend.clientDirectory(
            root: root, clusterId: Self.clusterId, credentialId: Self.credentialId)
        let markerName = try #require(
            FileManager.default.contentsOfDirectory(atPath: directory).first {
                $0.hasPrefix(".rbd-building-")
            })
        let marker = directory + "/" + markerName
        #expect(FileManager.default.fileExists(atPath: marker))
        await #expect(throws: SubprocessStagingBlockedError.self) {
            try await backend.createVolume(volumeId: Self.volumeId, sizeBytes: 1024, format: .raw)
        }
        let otherVolume = "44444444-4444-4444-8444-444444444444"
        let otherAttachment = try await backend.createVolume(volumeId: otherVolume, sizeBytes: 1024, format: .raw)
        guard case .rbd = otherAttachment.value else { Issue.record("unrelated volume was blocked"); return }
        // The blocked image can still be read, or the host could report no
        // volumes at all (#1875).
        #expect(try await backend.inspectVolume(volumeId: Self.volumeId) == nil)
        await recorder.addImage("volumes/project-a/strato-volume-" + Self.volumeId)
        let blocked = try #require(try await backend.inspectVolume(volumeId: Self.volumeId))
        #expect(try await backend.volumeInfo(attachment: blocked).virtualSize > 0)
        #expect(try await backend.restoredGeneration(volumeId: Self.volumeId) == 0)
        await #expect(throws: SubprocessStagingBlockedError.self) {
            try await backend.resizeVolume(attachment: blocked, newSizeBytes: 1 << 30)
        }
        await #expect(throws: SubprocessStagingBlockedError.self) {
            try await backend.deleteVolume(volumeId: Self.volumeId)
        }
        await recorder.removeImage("volumes/project-a/strato-volume-" + Self.volumeId)
        // The controlled direct child is now killed; simulate established
        // operator recovery rather than treating age as permission to reuse.
        try FileManager.default.removeItem(atPath: marker)
        try Data().write(to: URL(fileURLWithPath: recovery))
        let attachment = try await backend.createVolume(volumeId: Self.volumeId, sizeBytes: 1024, format: .raw)
        guard case .rbd = attachment.value else { Issue.record("RBD recovery failed"); return }
        #expect(!FileManager.default.fileExists(atPath: marker))
    }

}
