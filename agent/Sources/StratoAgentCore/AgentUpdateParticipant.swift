import Foundation
import Logging
import StratoShared

/// An agent's own part in the update that installed it, or that it came back
/// from (#2132).
public struct AgentUpdateParticipant: Sendable {
    private let records: AgentUpdateRecords
    private let service: AgentUpdateGuardService
    private let logger: Logger
    /// Of the running executable.
    private let binarySHA256: String?
    /// Set while this process is the new agent and its update is undecided.
    private var progress: AgentUpdateProgress?
    /// Why this process is the previous agent again.
    public let failure: Failure?

    public struct Failure: Sendable, Equatable {
        public let targetVersion: String
        public let artifactSHA256: String
        public let assignedAtMs: Int64?
        public let reason: String
    }

    static var runningExecutable: String {
        #if os(Linux)
        return "/proc/self/exe"
        #else
        return Bundle.main.executablePath ?? CommandLine.arguments[0]
        #endif
    }

    public init(vmStoragePath: String, logger: Logger) {
        self.init(
            records: AgentUpdateRecords(vmStoragePath: vmStoragePath), service: AgentUpdateGuardService(),
            executable: Self.runningExecutable, logger: logger)
    }

    init(records: AgentUpdateRecords, service: AgentUpdateGuardService, executable: String, logger: Logger) {
        self.records = records
        self.service = service
        self.logger = logger
        let trial: AgentUpdateTrial?
        do {
            trial = try records.trial()
        } catch {
            logger.warning("Could not read the record of the last agent update: \(error)")
            trial = nil
        }
        // Hashing the executable takes a moment, so only when it matters.
        guard let trial, trial.state != .kept else {
            (binarySHA256, failure) = (nil, nil)
            return
        }
        let binary = try? FileHashing.sha256Hex(ofFileAt: executable)
        binarySHA256 = binary
        if binary == trial.binarySHA256 {
            failure = nil
            if trial.state == .pending {
                progress = (try? records.progress(of: trial)) ?? AgentUpdateProgress(trialID: trial.id)
            }
        } else {
            failure = trial.failure.map {
                Failure(
                    targetVersion: trial.targetVersion, artifactSHA256: trial.artifactSHA256,
                    assignedAtMs: trial.assignedAtMs, reason: $0)
            }
        }
    }

    /// The guard is waiting for what this process does.
    public var isOnTrial: Bool { progress != nil && progress?.accepted == nil }

    /// This process read its config and its saved state.
    public mutating func recordStart() { update { $0.starts += 1 } }

    /// The control plane heard from this process.
    public mutating func recordContact() {
        update {
            $0.contacts += 1
            $0.connectedStart = $0.starts
        }
    }

    /// This version may stay: the control plane said so, or wants another one.
    public mutating func accept() {
        guard isOnTrial else { return }
        logger.notice("The control plane has no objection to this version; the update is complete")
        update { $0.accepted = true }
    }

    /// The control plane doesn't want this version.
    public mutating func refuse(reason: String) {
        guard isOnTrial else { return }
        logger.error(
            "The control plane refused this version; the update guard goes back to the previous one: \(reason)")
        update {
            $0.accepted = false
            $0.reason = reason
        }
    }

    private mutating func update(_ change: (inout AgentUpdateProgress) -> Void) {
        guard isOnTrial, var changed = progress else { return }
        change(&changed)
        do {
            try records.save(changed)
        } catch {
            logger.error("Could not record how the agent update is going: \(error)")
            // The guard doesn't know the verdict, so this isn't over. The control
            // plane repeats it, and the other numbers go with the next record.
            (changed.accepted, changed.reason) = (nil, nil)
        }
        progress = changed
    }

    /// Why another update has to wait: the guard still watches the last one, and
    /// needs the binary that the next one would replace.
    public func reasonToWait() -> String? {
        guard let trial = try? records.trial(), trial.state == .pending || trial.state == .goingBack,
            service.exists(for: trial.unit)
        else { return nil }
        return "the update to \(trial.targetVersion) is still being checked"
    }
}
