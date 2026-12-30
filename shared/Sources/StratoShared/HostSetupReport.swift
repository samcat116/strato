import Foundation
import SwiftProtobuf

/// How a host's setup compares with what the agent's release would set up, for
/// operators to look at. Placement doesn't read it.
public typealias HostSetupReport = Strato_Agent_V1_HostSetupReport
extension Strato_Agent_V1_HostSetupReport: Codable {
    public init(mode: String, appliedVersion: String? = nil, changes: [HostSetupChange] = [], problem: String? = nil) {
        self.init()
        self.mode = mode
        optionalAppliedVersion = appliedVersion
        self.changes = changes
        optionalProblem = problem
    }

    private enum CodingKeys: String, CodingKey {
        case mode, appliedVersion, changes, problem
    }

    public init(from decoder: any Swift.Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            mode: try container.decode(String.self, forKey: .mode),
            appliedVersion: try container.decodeIfPresent(String.self, forKey: .appliedVersion),
            changes: try container.decode([HostSetupChange].self, forKey: .changes),
            problem: try container.decodeIfPresent(String.self, forKey: .problem))
    }

    public func encode(to encoder: any Swift.Encoder) throws {
        try validateProtocol()
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(mode, forKey: .mode)
        try container.encodeIfPresent(optionalAppliedVersion, forKey: .appliedVersion)
        try container.encode(changes, forKey: .changes)
        try container.encodeIfPresent(optionalProblem, forKey: .problem)
    }
}

/// One step of setting a host up.
public typealias HostSetupChange = Strato_Agent_V1_HostSetupChange
extension Strato_Agent_V1_HostSetupChange: Codable {
    public init(
        id: String, summary: String, interrupts: String? = nil, needsOperator: Bool = false, conflict: String? = nil
    ) {
        self.init()
        self.id = id
        self.summary = summary
        optionalInterrupts = interrupts
        self.needsOperator = needsOperator
        optionalConflict = conflict
    }

    private enum CodingKeys: String, CodingKey {
        case id, summary, interrupts, needsOperator, conflict
    }

    public init(from decoder: any Swift.Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            id: try container.decode(String.self, forKey: .id),
            summary: try container.decode(String.self, forKey: .summary),
            interrupts: try container.decodeIfPresent(String.self, forKey: .interrupts),
            needsOperator: try container.decode(Bool.self, forKey: .needsOperator),
            conflict: try container.decodeIfPresent(String.self, forKey: .conflict))
    }

    public func encode(to encoder: any Swift.Encoder) throws {
        try validateProtocol()
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(summary, forKey: .summary)
        try container.encodeIfPresent(optionalInterrupts, forKey: .interrupts)
        try container.encode(needsOperator, forKey: .needsOperator)
        try container.encodeIfPresent(optionalConflict, forKey: .conflict)
    }
}
