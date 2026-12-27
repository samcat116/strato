import Foundation
import Logging
import StratoShared

/// A rootfs ready for a sandbox to boot from.
public struct MaterializedRootfs: Sendable {
    /// Platform manifest digest the rootfs was built from (the cache key —
    /// and what observed state should report as the converged image).
    public let manifestDigest: String
    /// The ext4 image containing the flattened container filesystem.
    /// Cache-owned and shared between sandboxes pinning the same digest:
    /// the runtime must attach it read-only or copy/overlay it, never write.
    public let rootfsPath: String
    /// The staged `SandboxGuestConfig` JSON for the guest init (issue #419).
    public let configPath: String
    public let guestConfig: SandboxGuestConfig

    public init(
        manifestDigest: String, rootfsPath: String, configPath: String, guestConfig: SandboxGuestConfig
    ) {
        self.manifestDigest = manifestDigest
        self.rootfsPath = rootfsPath
        self.configPath = configPath
        self.guestConfig = guestConfig
    }
}

/// The agent's OCI image → sandbox rootfs pipeline (issue #418): registry
/// pull, layer flatten, ext4 build, digest-addressed cache — the piece the
/// sandbox runtime driver (#421) calls before booting a sandbox.
///
///     resolve manifest (index → this host's platform)
///     → cache hit? done
///     → free-space precheck → fetch config + layers (digest-verified)
///     → flatten layers (whiteouts applied) → look up the image's user
///     → stage config.json
///     → mkfs.ext4 -d → publish atomically into the cache
///
/// Concurrent requests for the same image coalesce onto one in-flight
/// materialization. Credentials come from `DesiredSandboxState` per call and
/// are never persisted — the only thing that outlives a call is cached
/// content addressed by digest, plus short-lived registry tokens inside the
/// client.
public actor SandboxImageService {
    /// Free-space heuristic: blob, decompressed tar, unpacked tree, and final
    /// image coexist at various points even with eager per-layer deletion of
    /// intermediates, and compressed layers typically expand ~3x.
    private static let spaceFactorOverCompressedSize: Int64 = 4

    /// Upper bound on how far one layer may decompress, derived from its
    /// *compressed* size (never an attacker-declared decompressed size). 200x is
    /// far above any real layer (~2–10x) yet stops a decompression bomb; the
    /// 1 GiB floor keeps small legitimate layers working.
    static func decompressionCeiling(compressedBytes: Int64) -> Int {
        let floor = 1 << 30  // 1 GiB
        let compressed = max(compressedBytes, 0)
        guard compressed <= Int64(Int.max / 200) else { return Int.max }
        return max(floor, Int(compressed) * 200)
    }

    private let logger: Logger
    private let client: OCIRegistryClient
    private let cache: OCIRootfsCache
    private let imageBuilder: any RootfsImageBuilder
    private let decompressor: LayerDecompressor
    private let workRoot: String

    private let materializations = SingleFlight<MaterializedRootfs>()
    private let contentMaterializations = SingleFlight<MaterializedRootfs>()

    /// Default cache root (platform-specific, same convention as
    /// `ImageCacheService.defaultCachePath`).
    public static var defaultCacheRootPath: String {
        #if os(macOS)
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return "\(home)/Library/Caches/strato/sandbox-images"
        #else
        return "/var/cache/strato/sandbox-images"
        #endif
    }

    public init(
        logger: Logger,
        cacheRootPath: String? = nil,
        transport: any OCIHTTPTransport = URLSessionOCITransport(),
        clientConfiguration: OCIRegistryClient.Configuration = OCIRegistryClient.Configuration(),
        imageBuilder: (any RootfsImageBuilder)? = nil,
        decompressor: LayerDecompressor = LayerDecompressor(),
        cacheTTL: TimeInterval = OCIRootfsCache.defaultTTL,
        cacheMaxSizeBytes: Int64? = nil
    ) {
        let root = cacheRootPath ?? Self.defaultCacheRootPath
        self.logger = logger
        self.client = OCIRegistryClient(
            transport: transport, logger: logger, configuration: clientConfiguration)
        self.cache = OCIRootfsCache(
            rootPath: root, ttl: cacheTTL, maxSizeBytes: cacheMaxSizeBytes, logger: logger)
        self.imageBuilder = imageBuilder ?? Ext4ImageBuilder(logger: logger)
        self.decompressor = decompressor
        self.workRoot = root + "/work"
    }

    /// Materializes the rootfs for a sandbox image, returning immediately on
    /// a cache hit.
    ///
    /// - Parameters:
    ///   - image: The OCI reference as it appears in `SandboxSpec.image`.
    ///   - imageDigest: The control plane's pinned digest
    ///     (`SandboxSpec.imageDigest`); may name either a platform manifest
    ///     or an index. Nil means the agent resolves the tag itself,
    ///     accepting the mutability (pre-#414 control planes).
    ///   - credential: Short-lived pull credential from
    ///     `DesiredSandboxState.registryCredential`. Used for this pull only.
    public func materializeRootfs(
        image: String,
        imageDigest: String? = nil,
        credential: RegistryCredential? = nil,
        architecture: CPUArchitecture = .current
    ) async throws -> MaterializedRootfs {
        guard let parsed = OCIImageReference.parse(image) else {
            throw OCIError.invalidReference(image)
        }
        let ref: OCIImageReference
        if let imageDigest {
            guard OCIImageReference.isValidDigest(imageDigest) else {
                throw OCIError.invalidReference("\(image)@\(imageDigest)")
            }
            ref = OCIImageReference(
                registry: parsed.registry,
                repository: parsed.repository,
                tag: parsed.tag,
                digest: imageDigest)
        } else {
            ref = parsed
        }

        let key = "\(ref.registry)/\(ref.repository)@\(ref.digest ?? "tag=" + ref.tag)|\(architecture.protocolValue)"
        return try await materializations.run(key: key) { [self] in
            try await self.performMaterialization(
                ref: ref, credential: credential, architecture: architecture)
        }
    }

    // MARK: - Pipeline

    private func performMaterialization(
        ref: OCIImageReference, credential: RegistryCredential?, architecture: CPUArchitecture
    ) async throws -> MaterializedRootfs {
        // Warm path: a pinned digest can hit the cache with no network at
        // all — directly, or through a remembered index→platform alias.
        if let pinned = ref.digest {
            if let hit = await cachedRootfs(manifestDigest: pinned) {
                return hit
            }
            if let aliased = await cache.aliasTarget(indexDigest: pinned, architecture: architecture),
                let hit = await cachedRootfs(manifestDigest: aliased)
            {
                return hit
            }
        }

        let started = ContinuousClock.now
        do {
            let (rootfs, downloadedBytes) = try await fetchRootfs(
                ref: ref, credential: credential, architecture: architecture)
            // A tag that turned out to name an image already held was only
            // looked up, and would make fetches look faster than they are.
            if let downloadedBytes {
                AgentTelemetry.recordImageFetch(
                    .registry, outcome: .ok, elapsed: .now - started, downloadedBytes: downloadedBytes)
            }
            return rootfs
        } catch {
            AgentTelemetry.recordImageFetch(.registry, outcome: .init(error), elapsed: .now - started)
            throw error
        }
    }

    /// Asks the registry what the reference names, then downloads and builds
    /// it. `downloadedBytes` is nil when the answer was already in the cache.
    private func fetchRootfs(
        ref: OCIImageReference, credential: RegistryCredential?, architecture: CPUArchitecture
    ) async throws -> (rootfs: MaterializedRootfs, downloadedBytes: Int64?) {
        let resolved = try await client.resolveManifest(
            for: ref, architecture: architecture, credential: credential)
        if let pinned = ref.digest, pinned != resolved.manifestDigest {
            // The pin named an index; remember its narrowing so the next
            // lookup is offline.
            await cache.storeAlias(
                indexDigest: pinned, architecture: architecture, manifestDigest: resolved.manifestDigest)
        }
        if let hit = await cachedRootfs(manifestDigest: resolved.manifestDigest) {
            return (hit, nil)
        }

        // Validate every layer before spending bandwidth on any of them.
        let layerCompressions: [OCILayerCompression] = try resolved.manifest.layers.map { layer in
            guard let compression = OCILayerCompression.forLayerMediaType(layer.mediaType) else {
                throw OCIError.unsupportedMediaType(layer.mediaType)
            }
            return compression
        }

        var compressedBytes: Int64 = 0
        for layer in resolved.manifest.layers {
            guard layer.size >= 0 else {
                throw OCIError.malformedResponse(detail: "layer \(layer.digest) declares a negative size")
            }
            let (sum, overflow) = compressedBytes.addingReportingOverflow(layer.size)
            guard !overflow else {
                throw OCIError.insufficientDiskSpace(detail: "declared layer sizes exceed the supported image size")
            }
            compressedBytes = sum
        }
        let (requiredBytes, overflow) = compressedBytes.multipliedReportingOverflow(
            by: Self.spaceFactorOverCompressedSize)
        guard !overflow else {
            throw OCIError.insufficientDiskSpace(detail: "projected image work exceeds the supported disk size")
        }
        try await cache.precheckFreeSpace(
            requiredBytes: requiredBytes)

        logger.info(
            "Materializing sandbox rootfs",
            metadata: [
                "image": .string("\(ref.registry)/\(ref.repository):\(ref.tag)"),
                "digest": .string(resolved.manifestDigest),
                "layers": .stringConvertible(resolved.manifest.layers.count),
                "compressedBytes": .stringConvertible(compressedBytes),
            ])

        let workDir = workRoot + "/" + UUID().uuidString
        try FileManager.default.createDirectory(atPath: workDir, withIntermediateDirectories: true)
        var retainWork = false
        defer { if !retainWork { try? FileManager.default.removeItem(atPath: workDir) } }

        // Image config → the guest-facing runtime config.
        let configBlobPath = workDir + "/config.blob"
        try await client.fetchBlob(
            resolved.manifest.config, from: ref, credential: credential, to: configBlobPath)
        guard let configData = FileManager.default.contents(atPath: configBlobPath),
            let imageConfig = try? JSONDecoder().decode(OCIImageConfig.self, from: configData)
        else {
            throw OCIError.malformedResponse(detail: "undecodable image config for \(ref.repository)")
        }

        // Fetch → decompress → apply, layer by layer, deleting intermediates
        // eagerly so peak disk usage stays near the largest layer, not the
        // whole image.
        let treePath = workDir + "/rootfs"
        let flattener = try OCIImageFlattener(rootPath: treePath, logger: logger)
        for (index, layer) in resolved.manifest.layers.enumerated() {
            let blobPath = workDir + "/layer-\(index).blob"
            try await client.fetchBlob(layer, from: ref, credential: credential, to: blobPath)
            // Cap the decompressed size so a digest-valid but hostile layer
            // (a decompression bomb) can't expand to fill the host disk. The
            // ceiling is generous relative to the compressed size — real layers
            // rarely exceed ~10x, bombs are 1000x+ — with a floor so small
            // legit layers still decompress. Derived from the compressed size,
            // never from an attacker-declared decompressed size.
            let tarPath = try await decompressor.decompressedTarPath(
                blobPath: blobPath, compression: layerCompressions[index],
                outputPath: workDir + "/layer-\(index).tar",
                maxDecompressedBytes: Self.decompressionCeiling(compressedBytes: layer.size))
            do {
                try flattener.apply(layerTarPath: tarPath)
            } catch let error as TarArchiveReader.TarError {
                throw OCIError.layerUnpackFailed(detail: "layer \(layer.digest): \(error.localizedDescription)")
            }
            try? FileManager.default.removeItem(atPath: blobPath)
            if tarPath != blobPath {
                try? FileManager.default.removeItem(atPath: tarPath)
            }
        }
        let guestConfig = try SandboxGuestConfig(imageConfig: imageConfig).resolvingUser(
            passwd: flattener.accountFile("etc/passwd"),
            group: flattener.accountFile("etc/group"))
        try flattener.finalize()

        // Pulls retain their source-specific credentials and failures. Only
        // the digest-owned build/publication is shared across references.
        do {
            let rootfs = try await contentMaterializations.run(key: resolved.manifestDigest) { [self] in
                if let hit = await self.cachedRootfs(manifestDigest: resolved.manifestDigest) { return hit }
                return try await self.publishRootfs(
                    treePath: treePath, guestConfig: guestConfig,
                    manifestDigest: resolved.manifestDigest)
            }
            return (rootfs, compressedBytes)
        } catch {
            retainWork = SubprocessBudget.preserveStaging(after: error)
            throw error
        }
    }

    private func publishRootfs(
        treePath: String, guestConfig: SandboxGuestConfig, manifestDigest: String
    ) async throws -> MaterializedRootfs {
        let stagingDir = try await cache.stagingDirectory(for: manifestDigest)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try (try encoder.encode(guestConfig)).write(
            to: URL(fileURLWithPath: stagingDir + "/" + OCIRootfsCache.configFileName))
        let building = stagingDir + "/.building"
        try DurableFileWriter().write(Data(), to: building, permissions: 0o600)
        do {
            try await imageBuilder.buildImage(
                fromTree: treePath, at: stagingDir + "/" + OCIRootfsCache.rootfsFileName)
            try FileManager.default.removeItem(atPath: building)
        } catch {
            if !SubprocessBudget.preserveStaging(after: error) { try? FileManager.default.removeItem(atPath: building) }
            throw error
        }

        let published = try await cache.publish(manifestDigest: manifestDigest)
        logger.info(
            "Sandbox rootfs materialized",
            metadata: [
                "digest": .string(published.manifestDigest),
                "rootfs": .string(published.rootfsPath),
            ])

        // The cache only grows when a materialization publishes, so this is
        // the natural point to enforce the idle TTL and size budget.
        await cache.cleanup()
        return MaterializedRootfs(
            manifestDigest: published.manifestDigest,
            rootfsPath: published.rootfsPath,
            configPath: published.configPath,
            guestConfig: guestConfig
        )
    }

    /// Cache lookup that also revalidates the staged config; an entry whose
    /// config no longer decodes, or whose user an older agent didn't look up,
    /// is invalidated so the caller re-pulls.
    private func cachedRootfs(manifestDigest: String) async -> MaterializedRootfs? {
        guard let cached = await cache.lookup(manifestDigest: manifestDigest) else { return nil }
        guard let data = FileManager.default.contents(atPath: cached.configPath),
            let guestConfig = try? JSONDecoder().decode(SandboxGuestConfig.self, from: data),
            guestConfig.hasResolvedUser
        else {
            logger.warning(
                "Invalidating cached rootfs with unusable guest config",
                metadata: ["digest": .string(manifestDigest)])
            await cache.invalidate(manifestDigest: manifestDigest)
            return nil
        }
        return MaterializedRootfs(
            manifestDigest: cached.manifestDigest,
            rootfsPath: cached.rootfsPath,
            configPath: cached.configPath,
            guestConfig: guestConfig
        )
    }
}
