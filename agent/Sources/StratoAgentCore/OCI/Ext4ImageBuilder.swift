import Foundation
import Logging

#if os(Linux)
import Glibc
#else
import Darwin
#endif

/// Builds the sandbox rootfs image from a flattened tree. Protocol-typed so
/// the materialization pipeline is testable on hosts without mkfs.ext4
/// (macOS, CI containers).
public protocol RootfsImageBuilder: Sendable {
    /// Writes a root filesystem image containing `treePath`'s contents to
    /// `imagePath` (creating or replacing it). The caller owns staging and
    /// atomic publication of `imagePath`.
    func buildImage(fromTree treePath: String, at imagePath: String) async throws
}

/// ext4 via `mkfs.ext4 -d`: e2fsprogs populates the filesystem directly from
/// the staged tree (ownership, modes, symlinks and hardlinks preserved), no
/// loop mounts and no root required beyond what the unpack already used. The
/// image is sized to the tree's content plus configurable headroom, so the
/// guest has scratch space without ballooning the cache.
public struct Ext4ImageBuilder: RootfsImageBuilder {
    /// Free-space headroom as a fraction of content size.
    public var headroomFraction: Double
    /// Headroom floor, so tiny images still get usable scratch space.
    public var minimumHeadroomBytes: Int64
    /// Smallest image ever produced (ext4 itself needs room for metadata).
    public var minimumImageBytes: Int64

    private let mkfsPath: String?
    private let logger: Logger
    private let runSubprocess: SubprocessRunner
    private let prepareImage: @Sendable (String, UInt64) throws -> Void

    private static let mkfsCandidates = ["/usr/sbin/mkfs.ext4", "/sbin/mkfs.ext4", "/usr/bin/mkfs.ext4"]
    private static let blockSize: Int64 = 4096
    /// ext4 keeps the inodes per block group when an image grows. Left alone,
    /// mke2fs gives a small image so many that a 10 GiB disk grown from it
    /// would lose 400 MiB to them. One per 16 KiB is what it gives a disk of
    /// that size.
    private static let blockGroupBytes: Int64 = 128 * 1024 * 1024
    private static let inodesPerBlockGroup: Int64 = 8192

    public init(
        mkfsPath: String? = nil,
        headroomFraction: Double = 0.25,
        minimumHeadroomBytes: Int64 = 32 * 1024 * 1024,
        minimumImageBytes: Int64 = 64 * 1024 * 1024,
        logger: Logger,
        runSubprocess: @escaping SubprocessRunner = SubprocessBudget.run
    ) {
        self.init(
            mkfsPath: mkfsPath,
            headroomFraction: headroomFraction,
            minimumHeadroomBytes: minimumHeadroomBytes,
            minimumImageBytes: minimumImageBytes,
            logger: logger,
            runSubprocess: runSubprocess,
            prepareImage: Self.prepareImage)
    }

    init(
        mkfsPath: String? = nil,
        headroomFraction: Double = 0.25,
        minimumHeadroomBytes: Int64 = 32 * 1024 * 1024,
        minimumImageBytes: Int64 = 64 * 1024 * 1024,
        logger: Logger,
        runSubprocess: @escaping SubprocessRunner = SubprocessBudget.run,
        prepareImage: @escaping @Sendable (String, UInt64) throws -> Void
    ) {
        self.mkfsPath = mkfsPath
        self.headroomFraction = headroomFraction
        self.minimumHeadroomBytes = minimumHeadroomBytes
        self.minimumImageBytes = minimumImageBytes
        self.logger = logger
        self.runSubprocess = runSubprocess
        self.prepareImage = prepareImage
    }

    public func buildImage(fromTree treePath: String, at imagePath: String) async throws {
        let mkfs = try resolveMkfs()
        let content = measure(treePath: treePath)
        let sizeBytes = imageSizeBytes(for: content)

        // Pre-size the image file; mkfs formats to the existing size.
        do {
            try prepareImage(imagePath, UInt64(sizeBytes))
        } catch {
            try? FileManager.default.removeItem(atPath: imagePath)
            guard FileSystemError.isInsufficientDiskSpace(error) else { throw error }
            throw OCIError.insufficientDiskSpace(
                detail: "pre-sizing the rootfs image at \(imagePath) ran out of space. "
                    + "Free disk space or inodes, then retry.")
        }

        logger.info(
            "Building ext4 rootfs image",
            metadata: [
                "tree": .string(treePath),
                "image": .string(imagePath),
                "sizeBytes": .stringConvertible(sizeBytes),
            ])

        let result = try await runSubprocess(
            URL(fileURLWithPath: mkfs),
            [
                "-F", "-q", "-b", "\(Self.blockSize)", "-N", "\(inodeCount(for: content))",
                "-d", treePath, imagePath,
            ], .imageWork(bytes: sizeBytes))
        guard result.terminationStatus == 0 else {
            try? FileManager.default.removeItem(atPath: imagePath)
            if result.combinedOutput.localizedCaseInsensitiveContains("No space left on device") {
                throw OCIError.insufficientDiskSpace(
                    detail: "mkfs.ext4 ran out of space while populating \(imagePath). "
                        + "Free disk space or inodes, then retry. Output: \(result.combinedOutput)")
            }
            throw OCIError.hostMisconfiguration(
                detail: "mkfs.ext4 exited \(result.terminationStatus): \(result.combinedOutput)")
        }
    }

    struct TreeContent {
        /// Regular files, each rounded up to filesystem blocks.
        var bytes: Int64
        var entries: Int64
    }

    func measure(treePath: String) -> TreeContent {
        var contentBytes: Int64 = 0
        var entryCount: Int64 = 1  // the root directory itself

        if let enumerator = FileManager.default.enumerator(atPath: treePath) {
            while let relative = enumerator.nextObject() as? String {
                entryCount += 1
                let attributes = try? FileManager.default.attributesOfItem(
                    atPath: treePath + "/" + relative)
                guard let attributes, attributes[.type] as? FileAttributeType == .typeRegular,
                    let size = attributes[.size] as? Int64
                else { continue }
                contentBytes += (size + Self.blockSize - 1) / Self.blockSize * Self.blockSize
            }
        }

        return TreeContent(bytes: contentBytes, entries: entryCount)
    }

    /// Content plus one block of slack per entry for inodes/directory entries,
    /// plus headroom — a heuristic, so headroom absorbs estimation error as
    /// well as guest scratch writes.
    func imageSizeBytes(for content: TreeContent) -> Int64 {
        let withMetadata = content.bytes + content.entries * Self.blockSize
        let headroom = max(Int64(Double(withMetadata) * headroomFraction), minimumHeadroomBytes)
        let total = max(withMetadata + headroom, minimumImageBytes)
        return (total + Self.blockSize - 1) / Self.blockSize * Self.blockSize
    }

    /// Enough for the image's own files and some new ones, however small they
    /// are.
    func inodeCount(for content: TreeContent) -> Int64 {
        let groups = (imageSizeBytes(for: content) + Self.blockGroupBytes - 1) / Self.blockGroupBytes
        return max(groups * Self.inodesPerBlockGroup, content.entries + content.entries / 4 + 1024)
    }

    private func resolveMkfs() throws -> String {
        if let mkfsPath {
            guard FileManager.default.isExecutableFile(atPath: mkfsPath) else {
                throw OCIError.hostMisconfiguration(detail: "mkfs.ext4 not executable at \(mkfsPath)")
            }
            return mkfsPath
        }
        if let found = Self.mkfsCandidates.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) {
            return found
        }
        throw OCIError.hostMisconfiguration(
            detail: "mkfs.ext4 not found (looked in \(Self.mkfsCandidates.joined(separator: ", "))); "
                + "install e2fsprogs to materialize sandbox root filesystems")
    }

    private static func prepareImage(at path: String, sizeBytes: UInt64) throws {
        guard FileManager.default.createFile(atPath: path, contents: nil) else {
            if errno == ENOSPC { throw POSIXError(.ENOSPC) }
            throw OCIError.hostMisconfiguration(detail: "cannot create rootfs image at \(path)")
        }
        guard let handle = FileHandle(forWritingAtPath: path) else {
            throw OCIError.hostMisconfiguration(detail: "cannot create rootfs image at \(path)")
        }
        do {
            try handle.truncate(atOffset: sizeBytes)
            try handle.close()
        } catch {
            try? handle.close()
            throw error
        }
    }

}
