import Foundation
import Logging
import SPIFFEKit
import X509

// MARK: - SPIFFE Client Protocol

/// Protocol for fetching SVIDs from SPIRE
public protocol SPIFFEClientProtocol: Sendable {
    /// Fetch the current X.509 SVID for this workload
    func fetchX509SVID() async throws -> X509SVID

    /// Watch for SVID updates (rotation)
    /// Note: Returns a nonisolated stream that can be consumed by any actor
    nonisolated func watchX509SVID() -> AsyncStream<X509SVID>

    /// Close the client connection
    func close() async
}

// MARK: - File-Based SPIFFE Client

/// SPIFFE client that reads certificates from files
/// Works with spiffe-helper or manual certificate deployment
public actor FileSPIFFEClient: SPIFFEClientProtocol {
    private let certificatePath: String
    private let privateKeyPath: String
    private let trustBundlePath: String
    private let spiffeID: SPIFFEIdentity
    private let logger: Logger
    private let pollInterval: Duration
    private let retryInterval: Duration

    private var watchTask: Task<Void, Never>?
    private var continuations: [UUID: AsyncStream<X509SVID>.Continuation] = [:]

    /// Initialize with file paths
    /// - Parameters:
    ///   - certificatePath: Path to the X.509 certificate (PEM)
    ///   - privateKeyPath: Path to the private key (PEM)
    ///   - trustBundlePath: Path to the trust bundle (PEM)
    ///   - spiffeID: The SPIFFE ID for this workload
    ///   - logger: Logger instance
    public init(
        certificatePath: String,
        privateKeyPath: String,
        trustBundlePath: String,
        spiffeID: SPIFFEIdentity,
        logger: Logger
    ) {
        self.init(
            certificatePath: certificatePath, privateKeyPath: privateKeyPath, trustBundlePath: trustBundlePath,
            spiffeID: spiffeID, logger: logger, pollInterval: .seconds(30), retryInterval: .seconds(5))
    }

    init(
        certificatePath: String,
        privateKeyPath: String,
        trustBundlePath: String,
        spiffeID: SPIFFEIdentity,
        logger: Logger,
        pollInterval: Duration,
        retryInterval: Duration
    ) {
        self.pollInterval = pollInterval
        self.retryInterval = retryInterval
        self.certificatePath = certificatePath
        self.privateKeyPath = privateKeyPath
        self.trustBundlePath = trustBundlePath
        self.spiffeID = spiffeID
        self.logger = logger
    }

    public func fetchX509SVID() async throws -> X509SVID {
        logger.debug(
            "Fetching X.509 SVID from files",
            metadata: [
                "certificatePath": .string(certificatePath),
                "privateKeyPath": .string(privateKeyPath),
            ])

        // Read certificate chain
        let certPEM = try readFile(certificatePath)
        let certificates = SPIFFEPEM.blocks(in: certPEM, labels: .all)

        guard !certificates.isEmpty else {
            throw SPIFFEError.parseError("No certificates found in \(certificatePath)")
        }

        // Read private key
        let keyPEM = try readFile(privateKeyPath)

        // Read trust bundle
        let bundlePEM = try readFile(trustBundlePath)
        let trustCerts = SPIFFEPEM.blocks(in: bundlePEM, labels: .all)

        // Rotation timing keys off the leaf certificate's real expiry
        let leaf: Certificate
        do {
            leaf = try Certificate(pemEncoded: certificates[0])
        } catch {
            throw SPIFFEError.parseError("Failed to parse certificate in \(certificatePath): \(error)")
        }
        // A rotation replaces the files one after another. A key this library
        // cannot parse is left for the TLS stack to judge.
        if let key = try? Certificate.PrivateKey(pemEncoded: keyPEM), key.publicKey != leaf.publicKey {
            throw SPIFFEError.parseError(
                "The private key in \(privateKeyPath) does not belong to the certificate in \(certificatePath)")
        }

        let svid = X509SVID(
            spiffeID: spiffeID,
            certificateChain: certificates,
            privateKey: keyPEM,
            trustBundle: trustCerts,
            expiresAt: leaf.notValidAfter
        )

        logger.info(
            "Loaded X.509 SVID",
            metadata: [
                "strato.agent.identity": .string(svid.spiffeID.uri),
                "expiresAt": .string(svid.expiresAt.description),
            ])

        return svid
    }

    nonisolated public func watchX509SVID() -> AsyncStream<X509SVID> {
        let id = UUID()

        return AsyncStream { continuation in
            Task {
                await self.addContinuation(id: id, continuation: continuation)

                continuation.onTermination = { _ in
                    Task {
                        await self.removeContinuation(id: id)
                    }
                }
            }

            // Start file watcher if not already running
            Task {
                await self.startWatching()
            }
        }
    }

    public func close() async {
        watchTask?.cancel()
        watchTask = nil

        for (_, continuation) in continuations {
            continuation.finish()
        }
        continuations.removeAll()

        logger.info("File-based SPIFFE client closed")
    }

    // MARK: - Private Methods

    private func addContinuation(id: UUID, continuation: AsyncStream<X509SVID>.Continuation) {
        continuations[id] = continuation
    }

    private func removeContinuation(id: UUID) {
        continuations.removeValue(forKey: id)
    }

    private func startWatching() {
        guard watchTask == nil else { return }

        watchTask = Task {
            var delivered: [FileVersion]?

            while !Task.isCancelled {
                do {
                    let current = try fileVersions()
                    if delivered != current {
                        let svid = try await fetchX509SVID()
                        // Files that changed during the read may not belong
                        // together. Only a set that held still is delivered,
                        // and only then does it count as seen: a rotation caught
                        // halfway must be read again, not skipped until the
                        // next one.
                        guard try fileVersions() == current else {
                            try await Task.sleep(for: retryInterval)
                            continue
                        }
                        delivered = current

                        // Notify all watchers
                        for (_, continuation) in continuations {
                            continuation.yield(svid)
                        }

                        logger.info(
                            "SVID rotated, notified watchers",
                            metadata: [
                                "strato.agent.identity": .string(svid.spiffeID.uri)
                            ])
                    }

                    try await Task.sleep(for: pollInterval)
                } catch {
                    if !Task.isCancelled {
                        logger.error("Error watching SVID files: \(error)")
                        try? await Task.sleep(for: retryInterval)
                    }
                }
            }
        }
    }

    /// What tells one version of a file from the next. Two writes can share a
    /// timestamp, so the size and the inode count as well.
    private struct FileVersion: Equatable {
        let modified: Date?
        let size: Int64?
        let inode: UInt64?
    }

    private func fileVersions() throws -> [FileVersion] {
        try [certificatePath, privateKeyPath, trustBundlePath].map { path in
            // `spiffe-helper` deployments may publish through symlinks, and
            // attributes describe the link itself.
            let resolved = URL(fileURLWithPath: path).resolvingSymlinksInPath().path
            let attributes = try FileManager.default.attributesOfItem(atPath: resolved)
            return FileVersion(
                modified: attributes[.modificationDate] as? Date,
                size: (attributes[.size] as? NSNumber)?.int64Value,
                inode: (attributes[.systemFileNumber] as? NSNumber)?.uint64Value)
        }
    }

    private func readFile(_ path: String) throws -> String {
        guard FileManager.default.fileExists(atPath: path) else {
            throw SPIFFEError.workloadAPIUnavailable("File not found: \(path)")
        }

        do {
            return try String(contentsOfFile: path, encoding: .utf8)
        } catch {
            throw SPIFFEError.parseError("Failed to read file \(path): \(error.localizedDescription)")
        }
    }
}
