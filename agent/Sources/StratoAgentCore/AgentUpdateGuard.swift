import Foundation
import Logging

/// What the update guard needs from the host.
protocol AgentUpdateGuardHost: Sendable {
    func service(_ unit: String) async -> AgentUpdateJudge.Service
    func ask(_ controlPlane: AgentControlPlaneAccess) async -> AgentUpdateGuard.ControlPlane
    /// Starts the agent again, whatever state it is in.
    func restart(_ unit: String) async throws
    /// Makes sure that the guard doesn't start again.
    func removeGuard(of unit: String) async throws
}

/// Watches a new agent from outside and puts the previous one back if the new
/// one doesn't work (#2132).
///
/// It runs from the previous binary, as a service of its own: a new agent that
/// can't start can't do this, and neither can a control plane that the new agent
/// doesn't reach. Every step can be repeated, so a guard that was interrupted
/// carries on where it was.
public struct AgentUpdateGuard {
    public enum ControlPlane: Sendable {
        /// Answered the guard, which has the same identity as the agent.
        case answers
        case silent
        /// The guard has no identity to ask with, so the agent hasn't either.
        case noIdentity
    }

    let records: AgentUpdateRecords
    let host: any AgentUpdateGuardHost
    let logger: Logger
    var limits = AgentUpdateJudge.Limits()
    var interval: Duration = .seconds(10)
    /// Does not count the time that the host sleeps.
    var now: @Sendable () -> Duration = {
        let origin = SuspendingClock.now
        return { origin.duration(to: .now) }
    }()
    var sleep: @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }

    init(records: AgentUpdateRecords, host: any AgentUpdateGuardHost, logger: Logger) {
        self.records = records
        self.host = host
        self.logger = logger
    }

    public init(
        directory: String, logger: Logger,
        askControlPlane: @escaping @Sendable (AgentControlPlaneAccess) async -> ControlPlane
    ) {
        self.init(
            records: AgentUpdateRecords(directory: directory),
            host: SystemdUpdateGuardHost(service: AgentUpdateGuardService(), askControlPlane: askControlPlane),
            logger: logger)
    }

    /// Returns once the update is decided and the guard is gone.
    public func run() async throws {
        guard var trial = try records.trial() else {
            logger.notice("No agent update to watch")
            return
        }
        if trial.state == .pending {
            switch try await watch(trial) {
            case .goBack(let reason):
                trial.state = .goingBack
                trial.reason = reason
                logger.error(
                    "The new agent doesn't work; going back to the previous one",
                    metadata: [
                        "targetVersion": .string(trial.targetVersion),
                        "previousVersion": .string(trial.previousVersion), "reason": .string(reason),
                    ])
            case .superseded:
                logger.notice("The agent on trial is gone; nothing to go back from")
                trial.state = .kept
            case .keep, .wait:
                logger.notice(
                    "The new agent works and stays", metadata: ["targetVersion": .string(trial.targetVersion)])
                trial.state = .kept
            }
            try records.save(trial)
        }
        if trial.state == .goingBack {
            // Once the old binary is in place, only the restart can be missing.
            if try FileHashing.sha256Hex(ofFileAt: trial.binaryPath) == trial.binarySHA256 {
                try restorePreviousBinary(of: trial)
            }
            try await host.restart(trial.unit)
            trial.state = .wentBack
            try records.save(trial)
        }
        try await host.removeGuard(of: trial.unit)
    }

    private func watch(_ trial: AgentUpdateTrial) async throws -> AgentUpdateJudge.Verdict {
        var saved = (try? records.judgedStarts(of: trial)) ?? AgentUpdateJudge.JudgedStarts()
        var judge = AgentUpdateJudge(limits: limits, starts: saved, at: now())
        var binary = InstalledBinary()
        let access = try? records.controlPlane()
        while true {
            let isInstalled = binary.sha256(at: trial.binaryPath) == trial.binarySHA256
            // A record that is being replaced or can't be read says nothing yet.
            let progress = try? records.progress(of: trial)
            let controlPlane: ControlPlane =
                if isInstalled, let progress, judge.needsProbe(for: progress, at: now()) {
                    if let access { await host.ask(access) } else { .noIdentity }
                } else { .silent }
            let verdict = judge.judge(
                isInstalled: isInstalled, progress: progress, service: await host.service(trial.unit),
                controlPlane: controlPlane, at: now())
            guard verdict == .wait else { return verdict }
            if judge.starts != saved {
                // The guard of a host that loses power in an outage would
                // otherwise blame the new agent for all starts before it (#2351).
                do {
                    try records.save(judge.starts, of: trial)
                    saved = judge.starts
                } catch {
                    logger.warning("Could not save which starts were judged", metadata: ["error": "\(error)"])
                }
            }
            try await sleep(interval)
        }
    }

    /// Copies the previous agent over the new one. The guard's own executable is
    /// the same file, in case somebody removed the copy that the update kept.
    private func restorePreviousBinary(of trial: AgentUpdateTrial) throws {
        let kept = trial.previousBinaryPath
        let source = FileManager.default.fileExists(atPath: kept) ? kept : "/proc/self/exe"
        let staging = trial.binaryPath + ".going-back"
        try? FileManager.default.removeItem(atPath: staging)
        guard FileManager.default.createFile(atPath: staging, contents: nil, attributes: [.posixPermissions: 0o755]),
            let input = FileHandle(forReadingAtPath: source), let output = FileHandle(forWritingAtPath: staging)
        else { throw AgentUpdateError.swapFailed("could not copy \(source)") }
        defer { try? input.close() }
        while let chunk = try input.read(upToCount: 1 << 20), !chunk.isEmpty { try output.write(contentsOf: chunk) }
        try output.close()
        try DurableFileWriter().publish(stagingPath: staging, to: trial.binaryPath)
    }
}

private struct SystemdUpdateGuardHost: AgentUpdateGuardHost {
    let service: AgentUpdateGuardService
    let askControlPlane: @Sendable (AgentControlPlaneAccess) async -> AgentUpdateGuard.ControlPlane

    func service(_ unit: String) async -> AgentUpdateJudge.Service { await service.state(of: unit) }

    func ask(_ controlPlane: AgentControlPlaneAccess) async -> AgentUpdateGuard.ControlPlane {
        await askControlPlane(controlPlane)
    }

    func restart(_ unit: String) async throws { try await service.restart(unit) }

    func removeGuard(of unit: String) async throws { try await service.removeWithoutStopping(for: unit) }
}

/// The checksum of the installed binary, read again only when the file changed.
private struct InstalledBinary {
    private struct Identity: Equatable {
        let inode: UInt64?
        let size: UInt64?
        let modified: Date?
    }

    private var identity: Identity?
    private var checksum: String?

    mutating func sha256(at path: String) -> String? {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: path) else { return nil }
        let current = Identity(
            inode: (attributes[.systemFileNumber] as? NSNumber)?.uint64Value,
            size: (attributes[.size] as? NSNumber)?.uint64Value, modified: attributes[.modificationDate] as? Date)
        if checksum == nil || current != identity {
            identity = current
            checksum = try? FileHashing.sha256Hex(ofFileAt: path)
        }
        return checksum
    }
}
