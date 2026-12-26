import Foundation
import Logging

/// Gives a sandbox's own copy of an image the disk size the sandbox asked for.
///
/// The cached image is only as large as its content plus some headroom, so that
/// the cache stays small and is shared by every size. The file stays sparse, so
/// a grown disk takes no more room on the host until the guest writes to it.
public struct SandboxRootfsDisk: Sendable {
    private static let resizeCandidates = ["/usr/sbin/resize2fs", "/sbin/resize2fs", "/usr/bin/resize2fs"]
    private static let sizeUnit: Int64 = 1024 * 1024

    private let resizePath: String?
    private let logger: Logger
    private let runSubprocess: SubprocessRunner

    public init(
        resizePath: String? = nil, logger: Logger,
        runSubprocess: @escaping SubprocessRunner = SubprocessBudget.run
    ) {
        self.resizePath = resizePath
        self.logger = logger
        self.runSubprocess = runSubprocess
    }

    /// Grows the unmounted ext4 image at `path` to `diskBytes`. An image that
    /// is already as large, or nil, leaves it alone: a disk never shrinks below
    /// what the image needs.
    public func grow(imageAt path: String, to diskBytes: Int64?) async throws {
        guard let diskBytes, diskBytes > 0 else { return }
        let target = Self.roundedUp(diskBytes)
        let attributes = try FileManager.default.attributesOfItem(atPath: path)
        guard let current = (attributes[.size] as? NSNumber)?.int64Value else {
            throw OCIError.hostMisconfiguration(detail: "cannot read the size of \(path)")
        }
        guard current < target else { return }

        let resize = try resolveResize()
        let handle = try FileHandle(forWritingTo: URL(fileURLWithPath: path))
        do {
            try handle.truncate(atOffset: UInt64(target))
            try handle.close()
        } catch {
            try? handle.close()
            throw error
        }
        let result = try await runSubprocess(
            URL(fileURLWithPath: resize), [path], .imageWork(bytes: current))
        guard result.terminationStatus == 0 else {
            if result.combinedOutput.localizedCaseInsensitiveContains("No space left on device") {
                throw OCIError.insufficientDiskSpace(
                    detail: "resize2fs ran out of space while growing \(path). "
                        + "Free disk space, then retry. Output: \(result.combinedOutput)")
            }
            throw OCIError.hostMisconfiguration(
                detail: "resize2fs exited \(result.terminationStatus): \(result.combinedOutput)")
        }
        logger.debug(
            "Grew sandbox root disk",
            metadata: ["path": .string(path), "sizeBytes": .stringConvertible(target)])
    }

    /// Whole MiB, so the size is a multiple of both the disk's sectors and the
    /// filesystem's blocks.
    static func roundedUp(_ bytes: Int64) -> Int64 {
        let (sum, overflow) = bytes.addingReportingOverflow(sizeUnit - 1)
        return overflow ? bytes / sizeUnit * sizeUnit : sum / sizeUnit * sizeUnit
    }

    private func resolveResize() throws -> String {
        let candidates = resizePath.map { [$0] } ?? Self.resizeCandidates
        if let found = candidates.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) {
            return found
        }
        throw OCIError.hostMisconfiguration(
            detail: "resize2fs not found (looked in \(candidates.joined(separator: ", "))); "
                + "install e2fsprogs to give sandboxes the disk they ask for")
    }
}
