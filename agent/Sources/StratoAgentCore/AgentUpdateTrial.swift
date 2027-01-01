import Foundation

/// An agent update that still has to prove itself (#2132).
///
/// The agent that installs an update writes this, and the update guard, which is
/// the same old binary, writes how it ended. The new agent reads it, so the
/// format is a contract between versions: add optional fields, but don't rename
/// or remove any.
public struct AgentUpdateTrial: Codable, Sendable, Equatable {
    /// Where an agent keeps the records of its last update, under its VM storage.
    public static let directoryName = ".agent-update"

    /// A string on disk, so that a state from a later version can still be read.
    enum State: String {
        /// The new agent runs, or is about to.
        case pending
        /// The guard is putting the previous agent back.
        case goingBack
        case wentBack
        /// The new agent stays. Also when somebody else replaced it.
        case kept
    }

    var schemaVersion = 1
    let id: UUID
    let targetVersion: String
    let previousVersion: String
    /// What the control plane asked for: the checksum of the download, and when
    /// the update was assigned.
    let artifactSHA256: String
    let assignedAtMs: Int64?
    let binaryPath: String
    let previousBinaryPath: String
    /// Of the new agent's executable.
    let binarySHA256: String
    /// The systemd unit that runs the agent.
    let unit: String
    private var stateName = State.pending.rawValue
    /// Why the previous agent came back.
    var reason: String?

    private enum CodingKeys: String, CodingKey {
        case schemaVersion, id, targetVersion, previousVersion, artifactSHA256, assignedAtMs, binaryPath
        case previousBinaryPath, binarySHA256, unit, reason
        case stateName = "state"
    }

    init(
        id: UUID = UUID(), targetVersion: String, previousVersion: String, artifactSHA256: String,
        assignedAtMs: Int64?, binaryPath: String, previousBinaryPath: String, binarySHA256: String, unit: String
    ) {
        self.id = id
        self.targetVersion = targetVersion
        self.previousVersion = previousVersion
        self.artifactSHA256 = artifactSHA256
        self.assignedAtMs = assignedAtMs
        self.binaryPath = binaryPath
        self.previousBinaryPath = previousBinaryPath
        self.binarySHA256 = binarySHA256
        self.unit = unit
    }

    /// One that this version doesn't know belongs to a finished update.
    var state: State {
        get { State(rawValue: stateName) ?? .kept }
        set { stateName = newValue.rawValue }
    }

    /// What the previous agent reports to the control plane once it is back.
    var failure: String? {
        switch state {
        case .goingBack, .wentBack:
            "went back to \(previousVersion) because the new version \(reason ?? "didn't work")"
        case .pending, .kept: nil
        }
    }
}

/// How the previous agent reached its control plane, for the guard to ask the same
/// one. Not read from the config again: part of that can be in the environment of
/// the agent's service, which the guard doesn't have. Only the version that wrote
/// this reads it.
public struct AgentControlPlaneAccess: Codable, Sendable, Equatable {
    /// Without a path.
    public let httpBase: String
    public let agentName: String
    /// Nil if the agent has no identity.
    public let spiffe: SPIFFEConfig?

    public init(httpBase: String, agentName: String, spiffe: SPIFFEConfig?) {
        self.httpBase = httpBase
        self.agentName = agentName
        self.spiffe = spiffe
    }
}

/// How far the new agent got, written only by that agent. The guard, an older
/// version, reads it: the same contract as ``AgentUpdateTrial``.
struct AgentUpdateProgress: Codable, Sendable, Equatable {
    let trialID: UUID
    /// How often the new agent got through its config and its saved state.
    var starts = 0
    /// Grows each time that the control plane heard from the new agent.
    var contacts = 0
    /// The last of `starts` whose process the control plane heard from. Nil in
    /// the records of a version that doesn't know this.
    var connectedStart: Int?
    /// Whether the control plane said that the new agent may stay. Nil until then.
    var accepted: Bool?
    /// Why it may not.
    var reason: String?
}

/// What the guard concluded so far, for itself after a restart of it or of the
/// host. Only the version that wrote this reads it.
private struct AgentUpdateGuardNotes: Codable {
    let trialID: UUID
    let starts: AgentUpdateJudge.JudgedStarts
}

/// The records of an update, in a directory of their own beside the agent's
/// other state.
struct AgentUpdateRecords: Sendable {
    let directory: String

    init(directory: String) { self.directory = directory }

    init(vmStoragePath: String) {
        directory = (vmStoragePath as NSString).appendingPathComponent(AgentUpdateTrial.directoryName)
    }

    func trial() throws -> AgentUpdateTrial? { try read("trial.json") }

    func save(_ trial: AgentUpdateTrial) throws { try write(trial, to: "trial.json") }

    /// Nil until the new agent of this very trial has started.
    func progress(of trial: AgentUpdateTrial) throws -> AgentUpdateProgress? {
        let progress: AgentUpdateProgress? = try read("progress.json")
        return progress?.trialID == trial.id ? progress : nil
    }

    func save(_ progress: AgentUpdateProgress) throws { try write(progress, to: "progress.json") }

    /// Nil until the guard of this very trial has judged a start.
    func judgedStarts(of trial: AgentUpdateTrial) throws -> AgentUpdateJudge.JudgedStarts? {
        let notes: AgentUpdateGuardNotes? = try read("guard.json")
        return notes?.trialID == trial.id ? notes?.starts : nil
    }

    func save(_ starts: AgentUpdateJudge.JudgedStarts, of trial: AgentUpdateTrial) throws {
        try write(AgentUpdateGuardNotes(trialID: trial.id, starts: starts), to: "guard.json")
    }

    func controlPlane() throws -> AgentControlPlaneAccess? { try read("control-plane.json") }

    func save(_ controlPlane: AgentControlPlaneAccess) throws { try write(controlPlane, to: "control-plane.json") }

    private func path(_ name: String) -> String { (directory as NSString).appendingPathComponent(name) }

    private func read<Record: Decodable>(_ name: String) throws -> Record? {
        guard FileManager.default.fileExists(atPath: path(name)) else { return nil }
        return try JSONDecoder().decode(Record.self, from: Data(contentsOf: URL(fileURLWithPath: path(name))))
    }

    private func write(_ record: some Encodable, to name: String) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        try DurableFileWriter().write(try encoder.encode(record), to: path(name))
    }
}
