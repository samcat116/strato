import Fluent
import Vapor

/// A stateful, NIC-level firewall: a named set of ingress/egress rules that
/// VM NICs attach to, realized agent-side as OVN ACLs on an OVN port group.
/// The model is AWS-shaped: groups are project-scoped, every NIC must belong
/// to at least one group, and each project has an auto-created, undeletable
/// `default` group that NICs fall back to when the caller picks none.
///
/// `generation` is bumped on every rule mutation and travels with the group
/// on the desired-state sync, so a replayed or reordered sync can never
/// resurrect a deleted rule (the `LogicalNetwork.generation` pattern).
/// Safety: this mutable Fluent model stays inside one logical operation; child tasks
/// receive IDs or immutable snapshots and reload their own instance.
final class SecurityGroup: Model, @unchecked Sendable {
    static let schema = "security_groups"

    /// Name of the auto-created per-project group.
    static let defaultGroupName = "default"

    /// Hard cap on rules per group — a guard against unbounded ACL growth on
    /// the agents, not a quota (quotas cap the group count).
    static let maxRulesPerGroup = 100

    /// Hard cap on groups per NIC. OVN evaluates every attached group's ACLs
    /// for every packet, so this bounds per-port match complexity.
    static let maxGroupsPerNIC = 5

    /// Hard cap on groups per project. Deliberately a constant, not a
    /// `ResourceQuota` column: the quota model's network columns are
    /// bookkeeping-only today, and dead quota plumbing would be worse than an
    /// honest cap. Promote to a real quota when networks get one.
    static let maxGroupsPerProject = 100

    @ID(key: .id)
    var id: UUID?

    @Parent(key: "project_id")
    var project: Project

    /// Unique per project (schema-enforced).
    @Field(key: "name")
    var name: String

    @OptionalField(key: "description")
    var groupDescription: String?

    /// The project's auto-created fallback group: undeletable and
    /// un-renamable, though its rules are editable (AWS semantics). At most
    /// one per project (schema-enforced via partial unique index).
    @Field(key: "is_default")
    var isDefault: Bool

    /// Monotonic counter bumped on every rule mutation; see the type doc.
    @Field(key: "generation")
    var generation: Int64

    @Field(key: "observed_generation")
    var observedGeneration: Int64

    @OptionalField(key: "convergence_phase")
    var convergencePhase: String?

    @OptionalField(key: "last_error")
    var lastError: String?

    @OptionalField(key: "failed_generation")
    var failedGeneration: Int64?

    @OptionalField(key: "last_error_at")
    var lastErrorAt: Date?

    @OptionalField(key: "convergence_deadline")
    var convergenceDeadline: Date?

    @OptionalParent(key: "created_by_id")
    var createdBy: User?

    @Children(for: \.$securityGroup)
    var rules: [SecurityGroupRule]

    /// See `LabeledResource`.
    @Field(key: "labels")
    var labels: [String: String]

    /// See `LabeledResource`.
    @Field(key: "annotations")
    var annotations: [String: String]

    @Timestamp(key: "created_at", on: .create)
    var createdAt: Date?

    @Timestamp(key: "updated_at", on: .update)
    var updatedAt: Date?

    init() {}

    init(
        id: UUID? = nil,
        projectID: UUID,
        name: String,
        description: String? = nil,
        isDefault: Bool = false,
        createdByID: UUID? = nil
    ) {
        self.id = id
        self.$project.id = projectID
        self.name = name
        self.groupDescription = description
        self.isDefault = isDefault
        // Generation zero is the unobserved sentinel. Start desired state at
        // one so a new group cannot appear converged before an authority has
        // reported its ACL realization.
        self.generation = 1
        self.observedGeneration = 0
        self.convergencePhase = nil
        self.lastError = nil
        self.failedGeneration = nil
        self.lastErrorAt = nil
        // An unattached group is absent from every authority's desired-state
        // closure. Assembly starts the deadline when a group first enters that
        // closure, so legitimate agent silence cannot age into degradation.
        self.convergenceDeadline = nil
        self.$createdBy.id = createdByID
        self.labels = [:]
        self.annotations = [:]
    }
}

extension SecurityGroup: Content {}

// MARK: - DTOs

struct CreateSecurityGroupRequest: Content, ValidatedRequestBody {
    var name: String
    let description: String?
    /// Required by project resolution; optional at decode time so the API can
    /// return a useful error.
    let projectId: UUID?
    var labels: [String: String]? = nil
    var annotations: [String: String]? = nil

    init(name: String, description: String? = nil, projectId: UUID? = nil) {
        self.name = name
        self.description = description
        self.projectId = projectId
    }

    mutating func validate() throws {
        try Validate.labels(labels, annotations: annotations)
        name = try Validate.name(name)
        try Validate.text(description)
    }
}

struct UpdateSecurityGroupRequest: Content, ValidatedRequestBody {
    var name: String?
    var labels: [String: String]? = nil
    var annotations: [String: String]? = nil
    let description: String?

    mutating func validate() throws {
        try Validate.labels(labels, annotations: annotations)
        name = try Validate.name(name)
        try Validate.text(description)
    }
}

struct CreateSecurityGroupRuleRequest: Content, ValidatedRequestBody {
    let direction: SecurityGroupRule.Direction
    let ethertype: SecurityGroupRule.Ethertype
    /// "tcp", "udp", or "icmp"; nil matches any protocol.
    let protocolName: String?
    /// tcp/udp: destination port range (min == max for one port).
    /// icmp: min is the ICMP type, max the code. Nil means all.
    let portRangeMin: Int?
    let portRangeMax: Int?
    /// At most one of `remoteCIDR`/`remoteGroupId`; both nil means "any".
    let remoteCIDR: String?
    let remoteGroupId: UUID?
    /// Log the packets this rule matches (STR-34). Omitted means off.
    let log: Bool?
    let description: String?

    init(
        direction: SecurityGroupRule.Direction,
        ethertype: SecurityGroupRule.Ethertype,
        protocolName: String? = nil,
        portRangeMin: Int? = nil,
        portRangeMax: Int? = nil,
        remoteCIDR: String? = nil,
        remoteGroupId: UUID? = nil,
        log: Bool? = nil,
        description: String? = nil
    ) {
        self.direction = direction
        self.ethertype = ethertype
        self.protocolName = protocolName
        self.portRangeMin = portRangeMin
        self.portRangeMax = portRangeMax
        self.remoteCIDR = remoteCIDR
        self.remoteGroupId = remoteGroupId
        self.log = log
        self.description = description
    }

    mutating func validate() throws {
        try Validate.text(description)
    }
}

/// The attach/detach target: exactly one of `vmId` / `sandboxId`, optionally
/// narrowed to a specific NIC. Both ids are optional on the wire so the
/// sandbox arm (STR-34) could be added without breaking clients that send
/// `vmId`; `requireTarget()` is what actually enforces exactly-one, so no
/// handler has to re-derive the rule.
struct AttachSecurityGroupRequest: Content {
    let vmId: UUID?
    /// The sandbox to attach to. Realizes the group's port group and ACLs, but
    /// not yet the membership — see `SandboxInterfaceSecurityGroup` for which
    /// half of the sync reaches an agent today.
    let sandboxId: UUID?
    /// The NIC to attach to; defaults to the workload's first interface.
    let interfaceId: UUID?

    init(vmId: UUID? = nil, sandboxId: UUID? = nil, interfaceId: UUID? = nil) {
        self.vmId = vmId
        self.sandboxId = sandboxId
        self.interfaceId = interfaceId
    }

    enum Target {
        case vm(UUID)
        case sandbox(UUID)
    }

    /// Resolves the workload the request names, refusing both "neither" and
    /// "both" — a request naming two workloads has no defensible reading, and
    /// silently preferring one would attach the group to the wrong thing.
    func requireTarget() throws -> Target {
        switch (vmId, sandboxId) {
        case (let vmId?, nil): return .vm(vmId)
        case (nil, let sandboxId?): return .sandbox(sandboxId)
        case (nil, nil):
            throw Abort(.badRequest, reason: "Name the target workload with either vmId or sandboxId")
        case (_?, _?):
            throw Abort(.badRequest, reason: "Name either vmId or sandboxId, not both")
        }
    }
}

struct SecurityGroupRuleResponse: Content {
    let id: UUID
    let direction: SecurityGroupRule.Direction
    let ethertype: SecurityGroupRule.Ethertype
    let protocolName: String?
    let portRangeMin: Int?
    let portRangeMax: Int?
    let remoteCIDR: String?
    let remoteGroupId: UUID?
    /// Whether the realized OVN ACL logs matching packets (STR-34).
    let log: Bool
    let description: String?
    let createdAt: Date?

    init(from rule: SecurityGroupRule) throws {
        self.id = try rule.requireID()
        self.direction = rule.direction
        self.ethertype = rule.ethertype
        self.protocolName = rule.protocolName
        self.portRangeMin = rule.portRangeMin
        self.portRangeMax = rule.portRangeMax
        self.remoteCIDR = rule.remoteCIDR
        self.remoteGroupId = rule.$remoteGroup.id
        self.log = rule.log
        self.description = rule.ruleDescription
        self.createdAt = rule.createdAt
    }
}

struct SecurityGroupResponse: Content {
    let id: UUID
    let name: String
    let description: String?
    let projectId: UUID
    let isDefault: Bool
    let rules: [SecurityGroupRuleResponse]
    /// How many NICs currently attach this group (drives "in use" UI and
    /// delete affordances).
    let attachmentCount: Int
    let conditions: ResourceConditions
    let labels: [String: String]
    let annotations: [String: String]
    let createdAt: Date?
    let updatedAt: Date?

    init(from group: SecurityGroup, attachmentCount: Int) throws {
        self.id = try group.requireID()
        self.name = group.name
        self.description = group.groupDescription
        self.projectId = group.$project.id
        self.isDefault = group.isDefault
        self.rules = try group.rules.map(SecurityGroupRuleResponse.init(from:))
        self.attachmentCount = attachmentCount
        self.conditions = group.conditions
        self.labels = group.labels
        self.annotations = group.annotations
        self.createdAt = group.createdAt
        self.updatedAt = group.updatedAt
    }
}

extension SecurityGroup: NetworkFabricConvergingResource {
    var desiredSatisfied: Bool { true }
}
