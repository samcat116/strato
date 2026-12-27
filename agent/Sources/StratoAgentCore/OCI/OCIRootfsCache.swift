import Foundation
import Logging
import StratoShared

/// A materialized sandbox rootfs in the cache.
public struct CachedSandboxRootfs: Sendable {
    /// The platform manifest digest the entry is keyed by.
    public let manifestDigest: String
    public let rootfsPath: String
    /// The staged guest config (`SandboxGuestConfig` JSON) next to the rootfs.
    public let configPath: String

    public init(manifestDigest: String, rootfsPath: String, configPath: String) {
        self.manifestDigest = manifestDigest
        self.rootfsPath = rootfsPath
        self.configPath = configPath
    }
}

/// Content-addressed cache of materialized sandbox root filesystems, keyed by
/// **platform manifest digest** — unlike the identity-addressed
/// `{projectId}/{imageId}` layout of `ImageCacheService`, because sandboxes
/// that pin the same source content can share one host-local materialization.
/// The ext4 bytes themselves are not reproducible from the manifest digest;
/// filesystem UUIDs and timestamps vary. v1 granularity is the flattened
/// image (no layer dedup).
///
/// Layout under the cache root:
///
///     images/<hex>/rootfs.ext4        one directory per manifest digest
///     images/<hex>/config.json        the staged guest config
///     images/<hex>/completion.json    durable rootfs size + SHA-256 proof
///     images/<hex>.partial/           staging; renamed into place on publish
///     aliases/<hex>.<arch>            index digest → platform manifest digest
///
/// Aliases let a sandbox pinned to an *index* digest (what `docker push`
/// usually reports) hit the cache without a network round-trip to re-narrow
/// the index. A cache entry's directory mtime is its last-use time; `cleanup`
/// evicts entries idle past the TTL, plus stale aliases and crashed staging
/// directories.
public actor OCIRootfsCache {
    public static let rootfsFileName = "rootfs.ext4"
    public static let configFileName = "config.json"
    public static let completionFileName = "completion.json"

    private struct Completion: Codable {
        let version: Int
        let rootfsSizeBytes: Int64
        let rootfsSHA256: String
    }

    /// Default retention for unused sandbox rootfs entries.
    public static let defaultTTL: TimeInterval = 7 * 24 * 60 * 60
    /// Staging directories older than this belong to crashed materializations.
    private static let stalePartialAge: TimeInterval = 24 * 60 * 60

    private let rootPath: String
    private let ttl: TimeInterval
    /// Byte budget for the materialized images; nil means bounded only by
    /// the idle TTL. Enforced by LRU eviction during `cleanup`.
    private let maxSizeBytes: Int64?
    private let logger: Logger
    private let hashFile: @Sendable (String) throws -> String
    private let verifiedFiles = VerifiedFiles()
    private let lookups = SingleFlight<CachedSandboxRootfs?>()
    // File reads and SHA-256 must not occupy the cache actor or a cooperative
    // executor thread. A serial IO queue also bounds verification resource use.
    private let verificationQueue = DispatchQueue(label: "strato.rootfs-cache-verification")
    private var lookupTokens: [String: UUID] = [:]

    private var imagesPath: String { rootPath + "/images" }
    private var aliasesPath: String { rootPath + "/aliases" }

    public init(
        rootPath: String,
        ttl: TimeInterval = OCIRootfsCache.defaultTTL,
        maxSizeBytes: Int64? = nil,
        logger: Logger
    ) {
        self.init(
            rootPath: rootPath, ttl: ttl, maxSizeBytes: maxSizeBytes, logger: logger,
            hashFile: FileHashing.sha256Hex)
    }

    init(
        rootPath: String,
        ttl: TimeInterval = OCIRootfsCache.defaultTTL,
        maxSizeBytes: Int64? = nil,
        logger: Logger,
        hashFile: @escaping @Sendable (String) throws -> String
    ) {
        self.rootPath = rootPath
        self.ttl = ttl
        self.maxSizeBytes = maxSizeBytes
        self.logger = logger
        self.hashFile = hashFile
    }

    // MARK: - Lookup

    /// Returns the cached rootfs for a manifest digest, refreshing its
    /// last-use time. Nil on miss (including structurally incomplete entries,
    /// which are removed).
    public func lookup(manifestDigest: String) async -> CachedSandboxRootfs? {
        // Overlapping readers share one check. Later ones reuse its proof while
        // the file is unchanged, so only the first lookup after an agent start
        // reads the whole image.
        try? await lookups.run(key: manifestDigest) { [self] in
            await self.verify(manifestDigest: manifestDigest)
        }
    }

    private func verify(manifestDigest: String) async -> CachedSandboxRootfs? {
        guard let directory = imageDirectory(for: manifestDigest) else { return nil }
        let rootfsPath = directory + "/" + Self.rootfsFileName
        let configPath = directory + "/" + Self.configFileName
        let completionPath = directory + "/" + Self.completionFileName
        guard FileManager.default.fileExists(atPath: directory) else { return nil }
        let token = UUID()
        lookupTokens[manifestDigest] = token
        defer {
            if lookupTokens[manifestDigest] == token { lookupTokens.removeValue(forKey: manifestDigest) }
        }
        let hashFile = self.hashFile
        let verifiedFiles = self.verifiedFiles
        let valid = await withCheckedContinuation { continuation in
            verificationQueue.async {
                let completionData = FileManager.default.contents(atPath: completionPath)
                let completion = completionData.flatMap { try? JSONDecoder().decode(Completion.self, from: $0) }
                let size = (try? FileManager.default.attributesOfItem(atPath: rootfsPath)[.size]) as? NSNumber
                var valid = false
                if let completion {
                    valid =
                        FileManager.default.fileExists(atPath: configPath)
                        && completion.version == 1
                        && completion.rootfsSizeBytes >= 0
                        && completion.rootfsSHA256.count == 64
                        && completion.rootfsSHA256.allSatisfy({ $0.isHexDigit })
                        && size?.int64Value == completion.rootfsSizeBytes
                        && verifiedFiles.verify(rootfsPath, sha256: completion.rootfsSHA256, hash: hashFile)
                }
                continuation.resume(returning: valid)
            }
        }
        // Invalidation, eviction, or publication may have replaced the entry
        // while the IO queue was reading it. Never serve or delete its successor.
        guard lookupTokens[manifestDigest] == token else { return nil }
        guard valid else {
            // Missing sidecars are pre-durability entries. A size mismatch is
            // a torn rootfs; a hash mismatch catches same-size damage. Neither
            // is safe to boot.
            logger.warning(
                "Removing incomplete rootfs cache entry",
                metadata: ["digest": .string(manifestDigest)])
            try? FileManager.default.removeItem(atPath: directory)
            return nil
        }
        try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: directory)
        return CachedSandboxRootfs(
            manifestDigest: manifestDigest, rootfsPath: rootfsPath, configPath: configPath)
    }

    /// Removes a cache entry (e.g. one whose config no longer decodes).
    public func invalidate(manifestDigest: String) {
        lookupTokens.removeValue(forKey: manifestDigest)
        guard let directory = imageDirectory(for: manifestDigest) else { return }
        try? FileManager.default.removeItem(atPath: directory)
    }

    // MARK: - Index aliases

    /// The platform manifest digest a (index digest, architecture) pair
    /// resolved to earlier, if remembered and still cached.
    public func aliasTarget(indexDigest: String, architecture: CPUArchitecture) -> String? {
        guard let path = aliasPath(indexDigest: indexDigest, architecture: architecture),
            let raw = try? String(contentsOfFile: path, encoding: .utf8)
        else { return nil }
        let target = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard OCIImageReference.isValidDigest(target) else {
            try? FileManager.default.removeItem(atPath: path)
            return nil
        }
        return target
    }

    public func storeAlias(indexDigest: String, architecture: CPUArchitecture, manifestDigest: String) {
        guard let path = aliasPath(indexDigest: indexDigest, architecture: architecture),
            OCIImageReference.isValidDigest(manifestDigest)
        else { return }
        do {
            try FileManager.default.createDirectory(atPath: aliasesPath, withIntermediateDirectories: true)
            try manifestDigest.write(toFile: path, atomically: true, encoding: .utf8)
        } catch {
            // Aliases are an optimization; losing one costs a manifest fetch.
            logger.debug(
                "Failed to store rootfs cache alias", metadata: ["error": .string(String(describing: error))]
            )
        }
    }

    // MARK: - Publication

    /// Returns a fresh (emptied) staging directory for a digest, a `.partial`
    /// sibling of the final location so `publish` is a single rename on one
    /// filesystem.
    public func stagingDirectory(for manifestDigest: String) throws -> String {
        guard let directory = imageDirectory(for: manifestDigest) else {
            throw OCIError.malformedResponse(detail: "malformed manifest digest \(manifestDigest)")
        }
        let staging = directory + ".partial"
        guard !FileManager.default.fileExists(atPath: staging + "/.building") else {
            throw SubprocessStagingBlockedError(path: staging)
        }
        try? FileManager.default.removeItem(atPath: staging)
        try FileManager.default.createDirectory(atPath: staging, withIntermediateDirectories: true)
        return staging
    }

    /// Atomically publishes the staged entry. If the digest was published
    /// concurrently by another path, the existing entry wins and the staging
    /// directory is discarded — content-addressing makes both identical.
    public func publish(manifestDigest: String) async throws -> CachedSandboxRootfs {
        guard let directory = imageDirectory(for: manifestDigest) else {
            throw OCIError.malformedResponse(detail: "malformed manifest digest \(manifestDigest)")
        }
        let staging = directory + ".partial"
        if let existing = await lookup(manifestDigest: manifestDigest) {
            try? FileManager.default.removeItem(atPath: staging)
            return existing
        }

        let rootfsPath = staging + "/" + Self.rootfsFileName
        let configPath = staging + "/" + Self.configFileName
        guard FileManager.default.fileExists(atPath: configPath),
            let rootfsSizeBytes = fileSize(at: rootfsPath)
        else {
            throw OCIError.layerUnpackFailed(
                detail: "staged cache entry for \(manifestDigest) is incomplete")
        }
        lookupTokens.removeValue(forKey: manifestDigest)
        // Hashing and synchronizing a whole image must not occupy this actor
        // either. The caller builds and publishes a digest one at a time, so
        // nothing else stages or publishes this one meanwhile.
        let hashFile = self.hashFile
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            verificationQueue.async {
                continuation.resume(
                    with: Result {
                        let completion = Completion(
                            version: 1,
                            rootfsSizeBytes: rootfsSizeBytes,
                            rootfsSHA256: try hashFile(rootfsPath))
                        let encoder = JSONEncoder()
                        encoder.outputFormatting = [.sortedKeys]
                        try encoder.encode(completion).write(
                            to: URL(fileURLWithPath: staging + "/" + Self.completionFileName))
                        try DurableFileWriter().publishDirectory(
                            stagingPath: staging, to: directory,
                            completionFileName: Self.completionFileName)
                    })
            }
        }
        return CachedSandboxRootfs(
            manifestDigest: manifestDigest,
            rootfsPath: directory + "/" + Self.rootfsFileName,
            configPath: directory + "/" + Self.configFileName)
    }

    // MARK: - Space and cleanup

    /// Fails fast (as a permanent, operator-actionable error) when the cache
    /// filesystem can't hold a projected materialization.
    public func precheckFreeSpace(requiredBytes: Int64) throws {
        try? FileManager.default.createDirectory(atPath: imagesPath, withIntermediateDirectories: true)
        guard requiredBytes > 0 else { return }
        if let free = HostPreflight.freeDiskSpace(atPath: imagesPath), free < requiredBytes {
            throw OCIError.insufficientDiskSpace(
                detail: "materializing this image needs about \(HostPreflight.byteString(requiredBytes)) "
                    + "but only \(HostPreflight.byteString(free)) is free on the filesystem backing "
                    + "\(imagesPath). Free up space or point the sandbox image cache at a larger filesystem."
            )
        }
    }

    /// Evicts idle images (directory mtime older than the TTL), then — when a
    /// size budget is configured — least-recently-used images until the cache
    /// fits it, then aliases whose target is gone and staging directories old
    /// enough to be crash debris.
    public func cleanup(now: Date = Date()) {
        let cutoff = now.addingTimeInterval(-ttl)

        let names = (try? FileManager.default.contentsOfDirectory(atPath: imagesPath)) ?? []
        let stagingDirectories = names.filter { $0.hasSuffix(".partial") }
            .map { imagesPath + "/" + $0 }
            // Age cannot prove that an aborted builder stopped using staging.
            .filter { !FileManager.default.fileExists(atPath: $0 + "/.building") }
        DiskCacheLRU.removeStaleStaging(
            candidates: stagingDirectories,
            olderThan: Self.stalePartialAge,
            now: now,
            logger: logger)

        var imageDirectories: [String] = []
        for name in names {
            let path = imagesPath + "/" + name
            if name.hasSuffix(".partial") {
                continue
            }
            if isOlder(path: path, than: cutoff) {
                logger.info("Evicting idle sandbox rootfs", metadata: ["entry": .string(name)])
                try? FileManager.default.removeItem(atPath: path)
                continue
            }
            imageDirectories.append(path)
        }

        // Size budget on whatever the TTL pass left behind. Entries used
        // within the grace window survive even over budget: their rootfs may
        // be mid-copy into a jail. The alias pass below runs afterwards so
        // aliases pointing at evicted images are dropped in the same cycle.
        if let maxSizeBytes {
            DiskCacheLRU.sweep(
                entryDirectories: imageDirectories,
                budgetBytes: maxSizeBytes,
                now: now,
                logger: logger
            )
        }

        for name in (try? FileManager.default.contentsOfDirectory(atPath: aliasesPath)) ?? [] {
            let path = aliasesPath + "/" + name
            guard let raw = try? String(contentsOfFile: path, encoding: .utf8) else { continue }
            let target = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            let targetHex = target.hasPrefix("sha256:") ? String(target.dropFirst("sha256:".count)) : ""
            if targetHex.isEmpty || !FileManager.default.fileExists(atPath: imagesPath + "/" + targetHex) {
                try? FileManager.default.removeItem(atPath: path)
            }
        }
        lookupTokens = lookupTokens.filter { digest, _ in
            imageDirectory(for: digest).map { FileManager.default.fileExists(atPath: $0) } ?? false
        }
    }

    // MARK: - Paths

    /// `images/<hex>` for a valid digest, nil otherwise. Validation matters:
    /// digest strings arrive from registry responses and must never become
    /// path components unchecked.
    private func imageDirectory(for digest: String) -> String? {
        guard OCIImageReference.isValidDigest(digest) else { return nil }
        return imagesPath + "/" + String(digest.dropFirst("sha256:".count))
    }

    private func aliasPath(indexDigest: String, architecture: CPUArchitecture) -> String? {
        guard OCIImageReference.isValidDigest(indexDigest) else { return nil }
        let hex = String(indexDigest.dropFirst("sha256:".count))
        return aliasesPath + "/" + hex + "." + architecture.protocolValue
    }

    private func isOlder(path: String, than cutoff: Date) -> Bool {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: path),
            let modified = attributes[.modificationDate] as? Date
        else { return false }
        return modified < cutoff
    }

    private func fileSize(at path: String) -> Int64? {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: path),
            let size = attributes[.size] as? NSNumber
        else { return nil }
        return size.int64Value
    }
}
