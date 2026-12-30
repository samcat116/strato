import Foundation
import Logging
import StratoShared

/// Keeps the release packages of Strato's VM daemons on this host, for the seed
/// disks of VMs that ask for them.
///
/// The host fetches them because a VM often can't: its network may have no
/// internet access or no public DNS, and the installer runs once, at first
/// boot. A package is only ever used if it matches the checksum in this agent,
/// so on a host without internet an operator can put the file in place instead.
public actor GuestDaemonPackageStore {
    public static let defaultDirectory = "/var/lib/strato/guest-daemons"

    public typealias Download = @Sendable (URL, String) async throws -> Void

    private let directory: String
    private let architecture: CPUArchitecture
    private let logger: Logger
    private let download: Download
    private let retry: TransferRetry
    /// How long a VM's creation or start may wait for a download. It goes on
    /// without the VM after that, for the next one.
    private let patience: Duration
    /// How long a failed download stands before a VM triggers another one, so
    /// that a host without internet doesn't slow every VM down.
    private let retryInterval: Duration

    private var downloads: [String: Task<Void, any Error>] = [:]
    private var failures: [String: ContinuousClock.Instant] = [:]

    public init(directory: String = GuestDaemonPackageStore.defaultDirectory, logger: Logger) {
        self.init(directory: directory, logger: logger, download: AgentUpdater.defaultDownload)
    }

    init(
        directory: String, architecture: CPUArchitecture = .current, logger: Logger,
        download: @escaping Download, retry: TransferRetry = TransferRetry(),
        patience: Duration = .seconds(30), retryInterval: Duration = .seconds(300)
    ) {
        self.directory = directory
        self.architecture = architecture
        self.logger = logger
        self.download = download
        self.retry = retry
        self.patience = patience
        self.retryInterval = retryInterval
    }

    /// The verified package on this host, fetched if it isn't here yet. Nil if
    /// it can't be had now. The VM's installer then tries to download it itself.
    public func path(for package: GuestDaemonPackage) async -> String? {
        guard let asset = package.asset(for: architecture) else { return nil }
        let folder = (directory as NSString).appendingPathComponent(package.release)
        let path = (folder as NSString).appendingPathComponent(asset.fileName)
        if Self.matches(path, asset) { return path }
        if let failed = failures[path], ContinuousClock.now - failed < retryInterval { return nil }

        let fetching = downloads[path] ?? startDownload(asset, to: path, in: folder)
        await Self.wait(for: fetching, atMost: patience)
        if Self.matches(path, asset) { return path }
        logger.warning(
            "This host doesn't have the package of a VM daemon, so the VM has to download it itself",
            metadata: ["path": .string(path), "url": .string(asset.url), "sha256": .string(asset.sha256)])
        return nil
    }

    private func startDownload(
        _ asset: GuestDaemonPackage.Asset, to path: String, in folder: String
    ) -> Task<Void, any Error> {
        let task = Task {
            defer { downloads[path] = nil }
            do {
                try await fetch(asset, to: path, in: folder)
                failures[path] = nil
            } catch {
                failures[path] = .now
                logger.warning(
                    "Could not fetch the package of a VM daemon",
                    metadata: ["url": .string(asset.url), "error": .string(String(describing: error))])
                throw error
            }
        }
        downloads[path] = task
        return task
    }

    private func fetch(_ asset: GuestDaemonPackage.Asset, to path: String, in folder: String) async throws {
        guard let url = URL(string: asset.url) else { throw URLError(.badURL) }
        let files = FileManager.default
        try files.createDirectory(atPath: folder, withIntermediateDirectories: true)
        let staged = (folder as NSString).appendingPathComponent(".\(asset.fileName).\(UUID().uuidString)")
        defer { try? files.removeItem(atPath: staged) }
        try await retry.run("Retrying the download of a VM daemon's package", url: url, logger: logger) {
            do {
                try? FileManager.default.removeItem(atPath: staged)
                try await download(url, staged)
                let actual = try FileHashing.sha256Hex(ofFileAt: staged)
                guard actual == asset.sha256 else {
                    throw AgentUpdateError.checksumMismatch(expected: asset.sha256, actual: actual)
                }
                return .success(())
            } catch {
                return .retry(error)
            }
        }
        guard rename(staged, path) == 0 else { throw CocoaError(.fileWriteUnknown) }
    }

    private static func matches(_ path: String, _ asset: GuestDaemonPackage.Asset) -> Bool {
        (try? FileHashing.sha256Hex(ofFileAt: path)) == asset.sha256
    }

    /// Returns when the task ends or the time is up. The task itself goes on.
    private static func wait(for task: Task<Void, any Error>, atMost limit: Duration) async {
        let (ended, end) = AsyncStream.makeStream(of: Void.self)
        let watching = Task {
            _ = await task.result
            end.finish()
        }
        let timing = Task {
            try? await Task.sleep(for: limit)
            end.finish()
        }
        for await _ in ended {}
        watching.cancel()
        timing.cancel()
    }
}
