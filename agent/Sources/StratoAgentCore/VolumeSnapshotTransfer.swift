import Foundation
import StratoShared

/// Moves the files of exported volume snapshots to and from the control plane
/// (STR-12), over the same mTLS transport as sandbox snapshots.
public struct VolumeSnapshotTransfer: Sendable {
    /// Waits between attempts, so that a restart of the control plane doesn't
    /// throw away hours of an export.
    public static let retryDelays: [Duration] = [.seconds(2), .seconds(10), .seconds(30), .seconds(60)]

    public enum TransferError: Error, LocalizedError, ClassifiableError {
        case invalidURL(String)
        case refused(String)
        case corrupted(Int)

        public var errorDescription: String? {
            switch self {
            case .invalidURL(let url): return "invalid transfer URL: \(url)"
            case .refused(let reason): return "snapshot transfer failed: \(reason)"
            case .corrupted(let number):
                return "file \(number) of the exported snapshot does not match its recorded size and checksum"
            }
        }

        public var failureClassification: FailureClassification { .transient }
    }

    let controlPlaneBaseURL: String
    let downloadFile: SnapshotArtifactTransfer.FileDownloader
    let uploadFile: SnapshotArtifactTransfer.FileUploader
    let retryDelays: [Duration]

    public init(
        controlPlaneBaseURL: String,
        downloadFile: @escaping SnapshotArtifactTransfer.FileDownloader,
        uploadFile: @escaping SnapshotArtifactTransfer.FileUploader,
        retryDelays: [Duration] = Self.retryDelays
    ) {
        self.controlPlaneBaseURL = controlPlaneBaseURL
        self.downloadFile = downloadFile
        self.uploadFile = uploadFile
        self.retryDelays = retryDelays
    }

    /// Exports a snapshot under a fresh attempt ID. A cut-short attempt leaves
    /// files that the control plane throws away.
    public func export(
        volumeId: String, snapshotId: String, baseSnapshotId: String?, from backend: any StorageBackend
    ) async throws -> SnapshotExportResult {
        let attemptID = UUID()
        let result = try await backend.exportSnapshot(
            volumeId: volumeId, snapshotId: snapshotId, baseSnapshotId: baseSnapshotId
        ) { path, number in
            try await upload(
                path,
                to: VolumeSnapshotExportRoutes.part(snapshotID: snapshotId, attemptID: attemptID, number: number))
        }
        let summary = try WireProtocol.makeEncoder().encode(
            ExportedSnapshotAttempt(partCount: result.partCount, incremental: result.incremental))
        try await withTemporaryFile { path in
            try summary.write(to: URL(fileURLWithPath: path))
            try await upload(
                path, to: VolumeSnapshotExportRoutes.attempt(snapshotID: snapshotId, attemptID: attemptID))
        }
        return result
    }

    /// What the control plane wants this volume created from.
    public func source(volumeId: String) async throws -> ExportedSnapshotSource {
        let manifest = try await withTemporaryFile { path in
            try await download(VolumeSnapshotExportRoutes.source(volumeID: volumeId), to: path)
            return try WireProtocol.makeDecoder().decode(
                ExportedSnapshotManifest.self, from: Data(contentsOf: URL(fileURLWithPath: path)))
        }
        return ExportedSnapshotSource(
            volumeSizeBytes: manifest.volumeSizeBytes,
            storedBytes: manifest.parts.reduce(0) { $0 + $1.sizeBytes },
            partCount: manifest.parts.count
        ) { number, path in
            let part = manifest.parts[number]
            try await download(VolumeSnapshotExportRoutes.sourcePart(volumeID: volumeId, number: number), to: path)
            guard ProcessRunner.fileSize(atPath: path) == part.sizeBytes,
                try FileHashing.sha256Hex(ofFileAt: path).lowercased() == part.sha256.lowercased()
            else {
                try? FileManager.default.removeItem(atPath: path)
                throw TransferError.corrupted(number)
            }
        }
    }

    private func upload(_ path: String, to route: String) async throws {
        let url = try resolve(route)
        try await retrying { try await uploadFile(url, path) }
    }

    private func download(_ route: String, to path: String) async throws {
        let url = try resolve(route)
        try await retrying {
            try? FileManager.default.removeItem(atPath: path)
            try await downloadFile(url, path)
        }
    }

    private func retrying(_ operation: () async throws -> Void) async throws {
        for delay in retryDelays {
            do {
                return try await operation()
            } catch let failure as MTLSArtifactDownloader.DownloadFailure where failure.isTransient {
                try await Task.sleep(for: delay)
            } catch let failure as MTLSArtifactDownloader.DownloadFailure {
                throw TransferError.refused(failure.reason)
            }
        }
        do {
            try await operation()
        } catch let failure as MTLSArtifactDownloader.DownloadFailure {
            throw TransferError.refused(failure.reason)
        }
    }

    private func resolve(_ route: String) throws -> URL {
        guard let url = URL(string: controlPlaneBaseURL + route) else {
            throw TransferError.invalidURL(controlPlaneBaseURL + route)
        }
        return url
    }

    private func withTemporaryFile<Result>(_ body: (String) async throws -> Result) async throws -> Result {
        let path = FileManager.default.temporaryDirectory
            .appendingPathComponent("strato-snapshot-transfer-\(UUID().uuidString)").path
        defer { try? FileManager.default.removeItem(atPath: path) }
        return try await body(path)
    }
}
