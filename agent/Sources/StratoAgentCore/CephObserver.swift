import Foundation
import Logging
import StratoShared

/// Looks at an existing Ceph cluster that an operator connected to the site, so
/// that the control plane knows its health and how full it is (STR-158).
///
/// It only runs `ceph status`, with the observer identity that the operator gave
/// the control plane.
public actor CephObserver {
    static let interval: Duration = .seconds(60)
    static let ceph = "/usr/bin/ceph"

    private let executor: any NodeDependencyCommandExecuting
    private let directory: String
    private let now: @Sendable () -> ContinuousClock.Instant
    private let logger: Logger

    private var desired: DesiredCephObserver?
    private var lastLook: ContinuousClock.Instant?
    private var work: Task<Void, Never>?
    private var followUp: Task<Void, Never>?
    public private(set) var observed: ObservedCephObserver?

    public init(
        executor: any NodeDependencyCommandExecuting = NodeDependencyCommandExecutor(),
        directory: String = "/var/lib/strato/ceph-observer",
        now: @escaping @Sendable () -> ContinuousClock.Instant = { ContinuousClock.now }, logger: Logger
    ) {
        self.executor = executor
        self.directory = directory
        self.now = now
        self.logger = logger
    }

    /// Called on every sync, and after every interval, because syncs come only when
    /// something changed. A cluster that doesn't answer takes a while to give up
    /// on, so the look goes on in the background.
    public func apply(_ desired: DesiredCephObserver?) {
        if self.desired != desired {
            self.desired = desired
            lastLook = nil
            if observed?.clusterID != desired?.clusterID { observed = nil }
        }
        guard let desired else {
            // The keyring has no business here anymore.
            if work == nil { try? FileManager.default.removeItem(atPath: directory) }
            return
        }
        guard work == nil, lastLook.map({ now() >= $0 + Self.interval }) ?? true else { return }
        lastLook = now()
        work = Task { await self.look(with: desired) }
    }

    func settle() async { await work?.value }

    private func look(with settings: DesiredCephObserver) async {
        let result: ObservedCephObserver
        do {
            result = ObservedCephObserver(clusterId: settings.clusterID, status: try await status(with: settings))
        } catch {
            let reason = (error as? CephClusterError)?.description ?? error.localizedDescription
            result = ObservedCephObserver(clusterId: settings.clusterID, lastError: reason)
            if observed?.optionalLastError != reason {
                logger.warning("The site's Ceph cluster can't be observed: \(reason)")
            }
        }
        work = nil
        // Another cluster, or none, may be wanted by now.
        if desired == settings {
            observed = result
        } else {
            apply(desired)
        }
        guard followUp == nil, desired != nil else { return }
        followUp = Task { [weak self] in
            try? await Task.sleep(for: Self.interval)
            await self?.followUpNow()
        }
    }

    private func followUpNow() {
        followUp = nil
        apply(desired)
    }

    private func status(with settings: DesiredCephObserver) async throws -> ObservedCephStatus {
        let (config, keyring) = (directory + "/ceph.conf", directory + "/keyring")
        try DurableFileWriter().write(Data(Self.config(for: settings).utf8), to: config, permissions: 0o600)
        try DurableFileWriter().write(Data(settings.keyring.utf8), to: keyring, permissions: 0o600)
        let result: ProcessResult
        do {
            result = try await executor.execute(
                BoundedHostCommand(
                    executable: Self.ceph,
                    arguments: [
                        "--conf", config, "--name", settings.clientName, "--keyring", keyring, "--connect-timeout",
                        "20",
                        "status", "--format", "json",
                    ], timeout: .seconds(40), outputLimitBytes: 4 << 20))
        } catch {
            throw CephClusterError.commandFailed("ceph status failed: \(error)")
        }
        guard result.terminationStatus == 0 else {
            throw CephClusterError.commandFailed("ceph status failed: \(CephClusterHost.summary(result))")
        }
        return try CephOutput.status(result.standardOutput)
    }

    static func config(for settings: DesiredCephObserver) -> String {
        """
        [global]
        fsid = \(settings.fsid.lowercased())
        mon_host = \(settings.monEndpoints.values.map { "[\($0)]" }.joined(separator: ","))
        ms_client_mode = secure
        ms_mon_client_mode = secure
        auth_client_required = cephx

        """
    }
}
