import Fluent
import Vapor

/// One rule of a `SecurityGroup`, realized agent-side as one OVN ACL on the
/// group's port group. Rules are immutable — editing is delete + recreate —
/// so concurrent editors can never half-overwrite each other's changes; every
/// mutation bumps the owning group's `generation`.
/// Safety: this mutable Fluent model stays inside one logical operation; child tasks
/// receive IDs or immutable snapshots and reload their own instance.
final class SecurityGroupRule: Model, @unchecked Sendable {
    static let schema = "security_group_rules"

    enum Direction: String, Codable, Sendable {
        /// Traffic to the VM (`to-lport` OVN ACLs).
        case ingress
        /// Traffic from the VM (`from-lport` OVN ACLs).
        case egress
    }

    enum Ethertype: String, Codable, Sendable {
        case ipv4
        case ipv6
    }

    @ID(key: .id)
    var id: UUID?

    @Parent(key: "security_group_id")
    var securityGroup: SecurityGroup

    /// Stored as plain strings (not DB enum types) so adding values never
    /// needs an enum-type migration and stale rows can't trap FluentKit's
    /// persisted-@Enum decoding.
    @Field(key: "direction")
    var direction: Direction

    @Field(key: "ethertype")
    var ethertype: Ethertype

    /// "tcp", "udp", or "icmp"; nil matches any protocol of the ethertype.
    @OptionalField(key: "protocol")
    var protocolName: String?

    /// tcp/udp: destination port range (min == max for a single port).
    /// icmp: `portRangeMin` is the ICMP type and `portRangeMax` the code.
    /// Nil means all ports/types.
    @OptionalField(key: "port_range_min")
    var portRangeMin: Int?

    @OptionalField(key: "port_range_max")
    var portRangeMax: Int?

    /// CIDR peer (source for ingress, destination for egress). Mutually
    /// exclusive with `remoteGroup`; both nil means "any".
    @OptionalField(key: "remote_cidr")
    var remoteCIDR: String?

    /// Security-group peer: matches the current member addresses of the
    /// referenced group (OVN's auto-generated port-group address set). The FK
    /// is RESTRICT — a group cannot be deleted while another group's rule
    /// references it; the API surfaces that as a 409.
    @OptionalParent(key: "remote_group_id")
    var remoteGroup: SecurityGroup?

    /// Whether the realized OVN ACL logs the packets it matches (STR-34).
    /// Off by default: logging every allowed flow on a busy NIC is expensive,
    /// so it is an opt-in diagnostic rather than a posture. Immutable with the
    /// rest of the rule — flipping it is delete + recreate, which bumps the
    /// group's generation and so reaches agents on the next sync.
    @Field(key: "log")
    var log: Bool

    @OptionalField(key: "description")
    var ruleDescription: String?

    @Timestamp(key: "created_at", on: .create)
    var createdAt: Date?

    init() {}

    init(
        id: UUID? = nil,
        securityGroupID: UUID,
        direction: Direction,
        ethertype: Ethertype,
        protocolName: String? = nil,
        portRangeMin: Int? = nil,
        portRangeMax: Int? = nil,
        remoteCIDR: String? = nil,
        remoteGroupID: UUID? = nil,
        log: Bool = false,
        description: String? = nil
    ) {
        self.id = id
        self.$securityGroup.id = securityGroupID
        self.direction = direction
        self.ethertype = ethertype
        self.protocolName = protocolName
        self.portRangeMin = portRangeMin
        self.portRangeMax = portRangeMax
        self.remoteCIDR = remoteCIDR
        self.$remoteGroup.id = remoteGroupID
        self.log = log
        self.ruleDescription = description
    }

    /// Whether both rules do exactly the same, whatever their descriptions say.
    func isSameRule(as other: SecurityGroupRule) -> Bool {
        direction == other.direction && ethertype == other.ethertype && protocolName == other.protocolName
            && portRangeMin == other.portRangeMin && portRangeMax == other.portRangeMax
            && remoteCIDR == other.remoteCIDR && $remoteGroup.id == other.$remoteGroup.id && log == other.log
    }
}
