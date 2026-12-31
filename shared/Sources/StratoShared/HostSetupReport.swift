import Foundation
import SwiftProtobuf

/// How a host's setup compares with what the agent's release would set up, for
/// operators to look at. Placement doesn't read it.
public typealias HostSetupReport = Strato_Agent_V1_HostSetupReport
extension Strato_Agent_V1_HostSetupReport: Codable {
    public init(
        mode: String, appliedVersion: String? = nil, changes: [HostSetupChange] = [], problem: String? = nil,
        recentChanges: [HostSetupPastChange] = [], makesChanges: Bool? = nil,
        packagesCheckedAt: Date? = nil
    ) {
        self.init()
        self.mode = mode
        optionalAppliedVersion = appliedVersion
        self.changes = changes
        optionalProblem = problem
        self.recentChanges = recentChanges
        optionalMakesChanges = makesChanges
        if let packagesCheckedAt { self.packagesCheckedAt = Google_Protobuf_Timestamp(date: packagesCheckedAt) }
    }

    /// What the agent does by itself once it may: the steps that nobody notices
    /// and that nothing is in the way of.
    public var automaticChanges: [HostSetupChange] {
        guard makesChanges, mode == "managed" else { return [] }
        return changes.filter { !$0.needsOperator && $0.optionalConflict == nil }
    }

    private enum CodingKeys: String, CodingKey {
        case mode, appliedVersion, changes, problem, recentChanges, makesChanges, packagesCheckedAt
    }

    public init(from decoder: any Swift.Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            mode: try container.decode(String.self, forKey: .mode),
            appliedVersion: try container.decodeIfPresent(String.self, forKey: .appliedVersion),
            changes: try container.decode([HostSetupChange].self, forKey: .changes),
            problem: try container.decodeIfPresent(String.self, forKey: .problem),
            recentChanges: try container.decodeIfPresent([HostSetupPastChange].self, forKey: .recentChanges) ?? [],
            makesChanges: try container.decodeIfPresent(Bool.self, forKey: .makesChanges),
            packagesCheckedAt: try container.decodeIfPresent(Date.self, forKey: .packagesCheckedAt))
    }

    public func encode(to encoder: any Swift.Encoder) throws {
        try validateProtocol()
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(mode, forKey: .mode)
        try container.encodeIfPresent(optionalAppliedVersion, forKey: .appliedVersion)
        try container.encode(changes, forKey: .changes)
        try container.encodeIfPresent(optionalProblem, forKey: .problem)
        try container.encode(recentChanges, forKey: .recentChanges)
        try container.encodeIfPresent(optionalMakesChanges, forKey: .makesChanges)
        if hasPackagesCheckedAt { try container.encode(packagesCheckedAt.date, forKey: .packagesCheckedAt) }
    }
}

/// One step of setting a host up.
public typealias HostSetupChange = Strato_Agent_V1_HostSetupChange
extension Strato_Agent_V1_HostSetupChange: Codable {
    public init(
        id: String, summary: String, interrupts: String? = nil, needsOperator: Bool = false, conflict: String? = nil,
        clears: [String] = [], updatesPackages: Bool = false, fixesSecurity: Bool = false
    ) {
        self.init()
        self.id = id
        self.summary = summary
        optionalInterrupts = interrupts
        self.needsOperator = needsOperator
        optionalConflict = conflict
        self.clears = clears
        if updatesPackages { self.updatesPackages = true }
        if fixesSecurity { self.fixesSecurity = true }
    }

    private enum CodingKeys: String, CodingKey {
        case id, summary, interrupts, needsOperator, conflict, clears, updatesPackages, fixesSecurity
    }

    public init(from decoder: any Swift.Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            id: try container.decode(String.self, forKey: .id),
            summary: try container.decode(String.self, forKey: .summary),
            interrupts: try container.decodeIfPresent(String.self, forKey: .interrupts),
            needsOperator: try container.decode(Bool.self, forKey: .needsOperator),
            conflict: try container.decodeIfPresent(String.self, forKey: .conflict),
            clears: try container.decodeIfPresent([String].self, forKey: .clears) ?? [],
            updatesPackages: try container.decodeIfPresent(Bool.self, forKey: .updatesPackages) ?? false,
            fixesSecurity: try container.decodeIfPresent(Bool.self, forKey: .fixesSecurity) ?? false)
    }

    public func encode(to encoder: any Swift.Encoder) throws {
        try validateProtocol()
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(summary, forKey: .summary)
        try container.encodeIfPresent(optionalInterrupts, forKey: .interrupts)
        try container.encode(needsOperator, forKey: .needsOperator)
        try container.encodeIfPresent(optionalConflict, forKey: .conflict)
        if !clears.isEmpty { try container.encode(clears, forKey: .clears) }
        if updatesPackages { try container.encode(true, forKey: .updatesPackages) }
        if fixesSecurity { try container.encode(true, forKey: .fixesSecurity) }
    }
}

/// One step that was done.
public typealias HostSetupPastChange = Strato_Agent_V1_HostSetupPastChange
extension Strato_Agent_V1_HostSetupPastChange: Codable {
    public init(id: String, summary: String, at: Date, version: String, automatic: Bool) {
        self.init()
        self.id = id
        self.summary = summary
        self.at = Google_Protobuf_Timestamp(date: at)
        self.version = version
        self.automatic = automatic
    }

    private enum CodingKeys: String, CodingKey {
        case id, summary, at, version, automatic
    }

    public init(from decoder: any Swift.Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            id: try container.decode(String.self, forKey: .id),
            summary: try container.decode(String.self, forKey: .summary),
            at: try container.decode(Date.self, forKey: .at),
            version: try container.decode(String.self, forKey: .version),
            automatic: try container.decode(Bool.self, forKey: .automatic))
    }

    public func encode(to encoder: any Swift.Encoder) throws {
        try validateProtocol()
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(summary, forKey: .summary)
        try container.encode(at.date, forKey: .at)
        try container.encode(version, forKey: .version)
        try container.encode(automatic, forKey: .automatic)
    }
}

/// Lets an agent make the changes to its host that nobody notices.
public typealias HostSetupPermission = Strato_Agent_V1_HostSetupPermission
extension Strato_Agent_V1_HostSetupPermission {
    public init(assignedAtMs: Int64) {
        self.init()
        self.assignedAtMs = assignedAtMs
    }
}

/// What an update would do to a host, found out without updating anything.
public typealias AgentUpdatePreview = Strato_Agent_V1_AgentUpdatePreview
extension Strato_Agent_V1_AgentUpdatePreview {
    public init(
        targetVersion: String, requestedAtMs: Int64, hostSetup: HostSetupReport? = nil,
        obstacles: [AgentUpdateObstacle] = [],
        failure: String? = nil
    ) {
        self.init()
        self.targetVersion = targetVersion
        self.requestedAtMs = requestedAtMs
        if let hostSetup { self.hostSetup = hostSetup }
        self.obstacles = obstacles
        optionalFailure = failure
    }
}

public typealias AgentUpdateObstacle = Strato_Agent_V1_AgentUpdateObstacle
extension Strato_Agent_V1_AgentUpdateObstacle {
    public init(summary: String, changeId: String? = nil, stopsHostSetup: Bool = false) {
        self.init()
        self.summary = summary
        optionalChangeID = changeId
        if stopsHostSetup { self.stopsHostSetup = true }
    }
}
