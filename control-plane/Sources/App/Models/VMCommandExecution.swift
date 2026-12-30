import Fluent
import Foundation
import StratoShared

/// Durable, frequently-polled state for one captured VM command. The invoked
/// argv and output live in `vm_command_payloads` so normal operation queries
/// never load either potentially large payload.
final class VMCommandExecution: Model, @unchecked Sendable {
    static let schema = "vm_command_executions"

    @ID(key: .id) var id: UUID?
    @Field(key: "vm_id") var vmID: UUID
    @Enum(key: "actor_type") var actorType: MutationActorType
    @Field(key: "actor_id") var actorID: UUID
    /// Request-time identity snapshots retained for asynchronous completion
    /// audit events. These deliberately have no foreign keys: the audit fact
    /// must remain attributable after a user, API key, or organization changes.
    @OptionalField(key: "actor_username") var actorUsername: String?
    @OptionalField(key: "api_key_id") var apiKeyID: UUID?
    @OptionalField(key: "organization_id") var organizationID: UUID?
    /// The VM's project when the command started. An API key limited to one
    /// project is compared with this when its owner polls the command (STR-584).
    /// Nil for a row whose VM was gone before the column existed.
    @OptionalField(key: "project_id") var projectID: UUID?
    @OptionalField(key: "source_ip") var sourceIP: String?
    /// The outside trust used at request time. Keep these values when the
    /// trust is later removed so completion events retain their origin.
    @OptionalField(key: "actor_trust_id") var actorTrustID: UUID?
    @OptionalField(key: "actor_issuer") var actorIssuer: String?
    @OptionalField(key: "actor_subject") var actorSubject: String?
    @Field(key: "admin_bypass") var adminBypass: Bool
    @Field(key: "agent_key") var agentKey: String
    @Enum(key: "status") var status: VMOperationStatus
    @OptionalField(key: "error") var error: String?
    /// Durable timeout provenance. Error text is operator-facing and cannot
    /// safely distinguish a sweeper timeout from an agent-supplied reason.
    @Field(key: "timed_out_by_sweeper") var timedOutBySweeper: Bool
    @Field(key: "deadline") var deadline: Date
    @Timestamp(key: "created_at", on: .create) var createdAt: Date?
    @OptionalField(key: "completed_at") var completedAt: Date?

    init() {}

    init(
        id: UUID = UUID(), vmID: UUID, actor: IAMPrincipal, agentKey: String,
        deadline: Date,
        actorUsername: String? = nil,
        apiKeyID: UUID? = nil,
        organizationID: UUID? = nil,
        projectID: UUID? = nil,
        sourceIP: String? = nil,
        actorTrustID: UUID? = nil,
        actorIssuer: String? = nil,
        actorSubject: String? = nil,
        adminBypass: Bool = false
    ) {
        self.id = id
        self.vmID = vmID
        self.actorType = MutationActor(principal: actor).type
        self.actorID = actor.id
        self.actorUsername = actorUsername
        self.apiKeyID = apiKeyID
        self.organizationID = organizationID
        self.projectID = projectID
        self.sourceIP = sourceIP
        self.actorTrustID = actorTrustID
        self.actorIssuer = actorIssuer
        self.actorSubject = actorSubject
        self.adminBypass = adminBypass
        self.agentKey = agentKey
        self.status = .pending
        self.timedOutBySweeper = false
        self.deadline = deadline
    }

    /// Who started the command.
    var actor: MutationActor { MutationActor(type: actorType, id: actorID) }

    /// What an audit record of this command adds about the machine that started
    /// it. Empty for a person.
    func auditActorMetadata(on db: any Database) async -> [String: String] {
        guard let machine = actor.machine else { return [:] }
        var metadata = await MachinePrincipalNames.auditMetadata(for: machine, on: db)
        if let actorTrustID { metadata["actorTrustId"] = actorTrustID.uuidString }
        if let actorIssuer { metadata["actorIssuer"] = actorIssuer }
        if let actorSubject { metadata["actorSubject"] = actorSubject }
        return metadata
    }
}

/// Cold invocation and result payload. Created atomically with the execution so
/// the exact argv survives restarts; result fields remain nil until completion.
final class VMCommandPayload: Model, @unchecked Sendable {
    static let schema = "vm_command_payloads"

    @ID(custom: "execution_id", generatedBy: .user) var id: UUID?
    @Field(key: "command") var command: [String]
    @OptionalField(key: "stdout") var stdout: Data?
    @OptionalField(key: "stderr") var stderr: Data?
    @OptionalField(key: "exit_code") var exitCode: Int?
    @OptionalField(key: "truncated") var truncated: Bool?
    /// Agent-owned monotonic revision for authoritative recorded-command
    /// snapshots. Nil identifies the legacy incremental-frame fallback.
    @OptionalField(key: "result_revision") var resultRevision: Int64?

    init() {}

    init(executionID: UUID, command: [String]) {
        self.id = executionID
        self.command = command
    }

}
