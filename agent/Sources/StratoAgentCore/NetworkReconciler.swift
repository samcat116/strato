import Foundation
import Logging
import StratoShared

// First-class L3 network reconciliation (issue #342, epic #341).
//
// The control plane sends the authoritative set of logical networks an agent
// should realize (`DesiredStateMessage.networks`). This file is the pure,
// unit-testable core that turns that desired set into an OVN topology plan
// (routers, router ports, external uplinks, SNAT rules) and diffs it against
// what OVN currently has to compute teardown actions. It has no SwiftOVN
// dependency — the live OVSDB side effects live in `NetworkServiceLinux`
// behind `NetworkActuator`, mirroring how `OVNChassisBootstrap` keeps the
// chassis decisions testable off the wire.
//
// Router scope is per-project: every network sharing a `routerKey` shares one
// logical router, so VMs on different switches route to each other (east-west);
// a project-less network keys its router on its own id and still gets SNAT.

// MARK: - Naming and derivation

/// Deterministic OVN object names derived from desired-network identity, so a
/// replayed sync always targets the same rows (idempotency) and teardown can
/// find them again without persisted state.
public enum OVNNaming {
    /// The tenant logical switch name for a network. Derived from the network's
    /// UUID, never its user-chosen name, so a user cannot pick a name that
    /// collides with a Strato-managed switch (e.g. a provider `ls-ext-*` switch)
    /// in OVN's shared `Logical_Switch` namespace (issue #342).
    public static func switchName(networkId: UUID) -> String {
        "net-\(networkId.uuidString.lowercased())"
    }
    /// The network a tenant switch name was derived from, or nil when the name
    /// isn't exactly one `switchName(networkId:)` produces.
    public static func networkId(fromSwitchName name: String) -> UUID? {
        guard name.hasPrefix("net-"), let id = UUID(uuidString: String(name.dropFirst("net-".count))),
            switchName(networkId: id) == name
        else { return nil }
        return id
    }
    public static func routerName(routerKey: String) -> String { "lr-\(routerKey)" }
    /// A network attaches to exactly one router, so its id uniquely names the
    /// router port.
    public static func routerPortName(networkId: UUID) -> String {
        "lrp-\(networkId.uuidString.lowercased())"
    }
    /// The `type=router` switch port peering the tenant switch to its router port.
    public static func switchRouterPortName(networkId: UUID) -> String {
        "lsp-\(networkId.uuidString.lowercased())-router"
    }
    /// The site's uplink switch, which every router with an uplink address of
    /// its own joins.
    public static let uplinkSwitchName = "ls-uplink"
    public static let uplinkLocalnetPortName = "ln-uplink"
    /// The external switch of a router that is not on the uplink switch.
    public static func externalSwitchName(routerKey: String) -> String { "ls-ext-\(routerKey)" }
    public static func externalRouterPortName(routerKey: String) -> String {
        "\(externalRouterPortPrefix)\(routerKey)"
    }
    /// The router key in an external router port's name, or nil for another port.
    public static func routerKey(fromExternalRouterPortName name: String) -> String? {
        name.hasPrefix(externalRouterPortPrefix) ? String(name.dropFirst(externalRouterPortPrefix.count)) : nil
    }
    /// The external port of the router with this name.
    public static func externalRouterPortName(routerName: String) -> String {
        externalRouterPortName(routerKey: String(routerName.dropFirst(routerName.hasPrefix("lr-") ? 3 : 0)))
    }
    private static let externalRouterPortPrefix = "lrp-ext-"
    /// The `type=router` switch port peering the uplink switch, or the router's
    /// own external switch, to the router's gateway port (the external-side
    /// counterpart of a tenant switch port).
    public static func externalSwitchRouterPortName(routerKey: String) -> String {
        "\(externalSwitchRouterPortPrefix)\(routerKey)-router"
    }
    static let externalSwitchRouterPortPrefix = "lsp-ext-"
    public static func localnetPortName(routerKey: String) -> String { "ln-ext-\(routerKey)" }
    /// The `type=localport` switch port publishing a network's *resolver*
    /// addresses (STR-40).
    ///
    /// A second localport rather than more addresses on the metadata one,
    /// because the two are terminated in different places and an OVS interface
    /// can claim exactly one `iface-id`. Metadata stays in the network's own
    /// namespace, where the source address identifies the caller; the resolver
    /// moves to the host namespace, where forwarding upstream is the
    /// hypervisor's own. See ADR 0008.
    public static func resolverPortName(networkId: UUID) -> String {
        "lsp-\(networkId.uuidString.lowercased())-resolver"
    }

    /// A stable, locally-administered unicast MAC for a network's resolver
    /// localport. `02:03:` keeps it disjoint from the router-port (`02:00:`),
    /// floating-IP (`02:01:`) and metadata (`02:02:`) namespaces.
    ///
    /// Derived from the network id rather than the address for
    /// `serviceLocalPortMAC`'s reason — a churning MAC would rewrite the port on
    /// every agent restart and invalidate guest neighbor caches — even though
    /// the resolver's address *is* unique per network and could have seeded it.
    /// Keeping both derivations the same shape is worth more than saving the
    /// four bytes.
    public static func resolverPortMAC(networkId: UUID) -> String {
        let bytes = networkId.uuid
        return String(format: "02:03:%02x:%02x:%02x:%02x", bytes.0, bytes.1, bytes.2, bytes.3)
    }

    /// The `type=localport` switch port publishing a network's instance
    /// metadata addresses on its switch (STR-49). Named in the
    /// `lsp-<uuid>-<role>` family alongside `switchRouterPortName` rather than
    /// after the switch, so every port on a tenant switch reads the same way.
    ///
    /// Carries only the metadata addresses. The resolver briefly shared this
    /// port and now has `resolverPortName`, because the two terminate in
    /// different namespaces and one OVS interface claims one `iface-id`.
    public static func serviceLocalPortName(networkId: UUID) -> String {
        "lsp-\(networkId.uuidString.lowercased())-metadata"
    }
    /// The `Gateway_Chassis` row pinning a router's external port to a chassis,
    /// named `<port>-<chassis>` to match `ovn-nbctl lrp-set-gateway-chassis`.
    public static func gatewayChassisName(portName: String, chassis: String) -> String {
        "\(portName)-\(chassis)"
    }

    /// A stable, locally-administered unicast MAC for a router port, derived
    /// from its gateway IP (gateways are unique per network, so the MAC is too).
    /// `02:` sets the locally-administered bit and clears the multicast bit;
    /// the low four octets are the gateway address. Deterministic, so a replayed
    /// sync never churns the port's MAC. Nil when the gateway isn't IPv4.
    public static func routerPortMAC(gateway: String) -> String? {
        guard let ip = IPv4Address(gateway) else { return nil }
        return String(
            format: "02:00:%02x:%02x:%02x:%02x",
            (ip.raw >> 24) & 0xff, (ip.raw >> 16) & 0xff, (ip.raw >> 8) & 0xff, ip.raw & 0xff)
    }

    /// OVN logical switch port name for one NIC of a VM. NIC 0 keeps the
    /// historical `vm-<vmId>` name so ports created by older agents are still
    /// found and torn down; additional NICs are suffixed with their index.
    /// `vmId` is the canonical (uppercase) UUID string, matching the manifest
    /// keys and the ids the control plane sends in `DesiredVMState`.
    public static func vmPortName(vmId: String, nicIndex: Int) -> String {
        nicIndex == 0 ? "vm-\(vmId)" : "vm-\(vmId)-\(nicIndex)"
    }

    /// OVN logical switch port name for one NIC of a sandbox. Deliberately a
    /// separate namespace from `vmPortName` rather than a reuse of it: a sandbox
    /// port is realized differently (a veth into the jail's network namespace,
    /// not a host TAP), so operators reading `ovs-vsctl show` — and the
    /// floating-IP and port-group code — must be able to tell the two kinds
    /// apart at a glance (issue STR-100).
    public static func sandboxPortName(sandboxId: String, nicIndex: Int) -> String {
        nicIndex == 0 ? "sbx-\(sandboxId)" : "sbx-\(sandboxId)-\(nicIndex)"
    }

    /// The logical switch port name for one NIC of a workload, chosen by where
    /// the NIC is realized. The single place the `vm-`/`sbx-` split is decided.
    public static func portName(workloadId: String, nicIndex: Int, placement: NICPlacement) -> String {
        switch placement {
        case .hostNamespace:
            return vmPortName(vmId: workloadId, nicIndex: nicIndex)
        case .sandboxNetns:
            return sandboxPortName(sandboxId: workloadId, nicIndex: nicIndex)
        }
    }

    /// A stable, locally-administered unicast MAC for a floating IP, derived
    /// from the floating address itself (floating IPs are unique per site, so
    /// the MAC is too). Used as the `dnat_and_snat` rule's `external_mac`, the
    /// address the VM's chassis answers external ARP with for distributed NAT.
    /// The `02:01:` prefix keeps it disjoint from `routerPortMAC`'s `02:00:`
    /// namespace so a floating IP can never mint a router port's MAC. Nil when
    /// the address isn't IPv4.
    public static func floatingIPMAC(externalIP: String) -> String? {
        guard let ip = IPv4Address(externalIP) else { return nil }
        return String(
            format: "02:01:%02x:%02x:%02x:%02x",
            (ip.raw >> 24) & 0xff, (ip.raw >> 16) & 0xff, (ip.raw >> 8) & 0xff, ip.raw & 0xff)
    }

    /// A stable, locally-administered unicast MAC for a network's service
    /// localport.
    ///
    /// Unlike `routerPortMAC` and `floatingIPMAC` this cannot derive from the
    /// address: every network's service port answers at the same
    /// `InstanceMetadataEndpoint` and `NetworkResolverEndpoint` addresses, so an
    /// address-derived MAC would be identical everywhere. It derives from the
    /// network id instead. The
    /// `02:02:` prefix keeps it disjoint from the router-port (`02:00:`) and
    /// floating-IP (`02:01:`) namespaces, so a metadata port can never mint
    /// either of theirs.
    ///
    /// Derived from the id's leading bytes rather than `hashValue`, whose seed
    /// is randomized per process: a churning MAC would rewrite the port on every
    /// agent restart and invalidate guest neighbor caches. Collisions between
    /// networks are harmless — each port lives on its own logical switch, i.e.
    /// its own L2 domain, and each is realized in its own namespace on a
    /// chassis, so the two never share a neighbor table either.
    public static func serviceLocalPortMAC(networkId: UUID) -> String {
        let bytes = networkId.uuid
        return String(format: "02:02:%02x:%02x:%02x:%02x", bytes.0, bytes.1, bytes.2, bytes.3)
    }
}

/// Ownership of tenant logical switches in the shared `Logical_Switch` table.
public enum TenantSwitchIdentity {
    static let managedKey = "strato-managed"
    static let managedValue = "true"
    static let roleKey = "strato-role"
    static let roleValue = "tenant"
    static let descriptionKey = "description"
    static let descriptionValue = "Auto-created network for VM"

    /// The external-ids a tenant switch is created with.
    public static func externalIDs(subnet: String) -> [String: String] {
        [
            managedKey: managedValue,
            roleKey: roleValue,
            "subnet": subnet,
            descriptionKey: descriptionValue,
        ]
    }

    /// Whether Strato created this switch for a network, which makes it a
    /// teardown candidate once that network is gone.
    ///
    /// Agents before STR-387 stamped only the description, so a switch without
    /// the marker is recognized by that description. The name must be one
    /// derived from a network id in either case: a name alone, or a marker on
    /// some other switch, is never enough.
    public static func isOwned(name: String, externalIDs: [String: String]?) -> Bool {
        guard OVNNaming.networkId(fromSwitchName: name) != nil, let externalIDs else { return false }
        if externalIDs[managedKey] == managedValue { return externalIDs[roleKey] == roleValue }
        return externalIDs[descriptionKey] == descriptionValue
    }
}

// MARK: - Desired topology plan

/// An OVN `localport` publishing one of a tenant switch's link-local service
/// address sets: instance metadata (STR-49) or the network's DNS resolver
/// (STR-40).
///
/// A `localport` is the primitive designed for exactly this: `ovn-controller`
/// instantiates it on every chassis and never forwards it across geneve
/// tunnels, so the same address can be published on every switch in a site and
/// each guest still reaches its own host. OVN answers guest ARP and Neighbor
/// Solicitation from this row's `addresses`, which is why the addresses need
/// not belong to the switch's subnets.
///
/// **One port per service, not one port for both.** The two services terminate
/// in different places — metadata in the network's chassis namespace, the
/// resolver in the host's (ADR 0008) — and an OVS internal interface claims
/// exactly one `iface-id`, so a shared row could not be terminated twice. This
/// type describes either of them; which one it is follows from the name it was
/// built with (`OVNNaming.serviceLocalPortName` or `.resolverPortName`).
public struct DesiredServiceLocalPort: Equatable, Sendable {
    public let name: String
    public let switchName: String
    public let mac: String
    /// The addresses this port answers for, v4 first. Both families ride one
    /// port: OVN's `addresses` column is a set and its responder is driven
    /// per-family off the entry, so splitting them would buy nothing.
    ///
    /// The order is load-bearing rather than cosmetic. `addresses` is one
    /// joined string, so the actuator's drift check compares
    /// `"<mac> a b c"` against `"<mac> a c b"` as different — a rebuild of the
    /// same desired state in another order would rewrite the row on every sync.
    public let ips: [String]

    public init(name: String, switchName: String, mac: String, ips: [String]) {
        self.name = name
        self.switchName = switchName
        self.mac = mac
        self.ips = ips
    }

    /// The OVN `addresses` column: a single whitespace-separated
    /// `"<mac> <ip> <ip6>"` entry, not one entry per address.
    public var addresses: [String] { [([mac] + ips).joined(separator: " ")] }
}

/// A tenant logical switch the plan wants to exist.
public struct DesiredSwitch: Equatable, Sendable {
    /// The UUID-derived OVN switch name (`OVNNaming.switchName`).
    public let name: String
    public let subnet: String
    /// The service localport this network wants, if any — metadata addresses,
    /// resolver addresses, or both. It hangs off the *switch* rather than the
    /// router deliberately: a gateway-less (switch-only) network yields no
    /// router at all, and its guests need these services exactly as much as a
    /// routed network's do. The resolver in particular matters *more* there,
    /// since such a network has no path to an external one.
    public let serviceLocalPort: DesiredServiceLocalPort?
    /// The resolver localport this network wants, if any. A second port rather
    /// than more addresses on the one above, because the resolver terminates in
    /// the *host* namespace while metadata stays in the network's own — and one
    /// OVS interface claims one `iface-id`. See ADR 0008.
    public let resolverPort: DesiredServiceLocalPort?

    public init(
        name: String, subnet: String,
        serviceLocalPort: DesiredServiceLocalPort? = nil,
        resolverPort: DesiredServiceLocalPort? = nil
    ) {
        self.name = name
        self.subnet = subnet
        self.serviceLocalPort = serviceLocalPort
        self.resolverPort = resolverPort
    }
}

/// A router port giving one tenant network its L3 gateway, plus the peering
/// `type=router` switch port on that network's switch.
public struct DesiredRouterPort: Equatable, Sendable {
    public let name: String
    public let switchName: String
    public let switchPortName: String
    public let mac: String
    /// The router port's addresses, `gateway/prefix` per family — v4 first
    /// (e.g. `192.168.1.1/24`), then the v6 gateway (`fd..::1/64`) when the
    /// network has IPv6. Both live on one port; OVN's `networks` column is a
    /// set.
    public let cidrs: [String]
    /// OVN `ipv6_ra_configs` for the port when the network is dual-stack —
    /// Router Advertisements are what hand guests their default route (DHCPv6
    /// cannot), so `address_mode: dhcpv6_stateful` RAs accompany DHCPv6-
    /// assigned addresses. Nil on v4-only ports (actuators clear the column).
    public let ipv6RAConfigs: [String: String]?

    public init(
        name: String, switchName: String, switchPortName: String, mac: String, cidrs: [String],
        ipv6RAConfigs: [String: String]? = nil
    ) {
        self.name = name
        self.switchName = switchName
        self.switchPortName = switchPortName
        self.mac = mac
        self.cidrs = cidrs
        self.ipv6RAConfigs = ipv6RAConfigs
    }
}

/// One floating IP the plan wants realized as a `dnat_and_snat` rule on a
/// router (issue #344). `externalIP` is the floating address, `logicalIP` the
/// VM NIC's fixed address. `logicalPort`/`externalMAC` make the NAT
/// *distributed* — OVN then handles the FIP on the chassis hosting the VM's
/// port instead of the gateway chassis; when either is nil the rule stays
/// centralized (still correct, just hairpinned through the gateway).
public struct DesiredDNATRule: Hashable, Sendable {
    public let externalIP: String
    public let logicalIP: String
    public let logicalPort: String?
    public let externalMAC: String?

    public init(externalIP: String, logicalIP: String, logicalPort: String?, externalMAC: String?) {
        self.externalIP = externalIP
        self.logicalIP = logicalIP
        self.logicalPort = logicalPort
        self.externalMAC = externalMAC
    }

    /// Matches what the VM sends out through `router` on a host that OVN doesn't
    /// count as the port's own, or nil for a centralized rule.
    ///
    /// A live migration has such a moment: the guest runs on the target, and the
    /// port still belongs to the source. OVN applies a distributed rule on the
    /// port's own host only, so unless the source is the gateway host, the packets
    /// would leave from the project's shared address. A connection that has
    /// sent one is broken for good. One that has not only sends it again.
    public func strayTrafficMatch(router: String) -> String? {
        guard let logicalPort, externalMAC != nil else { return nil }
        let family = externalIP.contains(":") ? "ip6" : "ip4"
        return "\(family).src == \(logicalIP) && outport == \"\(OVNNaming.externalRouterPortName(routerName: router))\""
            + " && !is_chassis_resident(\"\(logicalPort)\")"
    }
}

/// One per-project (or per-global-network) logical router the plan wants.
public struct DesiredRouter: Equatable, Sendable {
    public let name: String
    public let routerKey: String
    public let ports: [DesiredRouterPort]
    /// Tenant subnets (CIDR) that should egress via SNAT to the site uplink.
    public let snatSubnets: [String]
    /// Floating IPs to realize as `dnat_and_snat` rules on this router.
    public let dnatRules: [DesiredDNATRule]
    /// Whether the router joins the site's uplink switch or has an external
    /// switch to itself. See `NetworkReconciler.plan` for which one it gets.
    public var usesUplinkSwitch: Bool
    /// This router's own addresses on the uplink, from the site's range. Nil
    /// uses the ones in `[ovn_uplink]`, which only one router at a site can hold.
    public var uplinkAddress: String?
    public var uplinkAddress6: String?
    /// Set when an operator asked to move the site's routers to the uplink
    /// switch. See `UplinkSwitchMove`.
    public let uplinkMoveAttempt: UInt32?

    public init(
        name: String, routerKey: String, ports: [DesiredRouterPort], snatSubnets: [String],
        dnatRules: [DesiredDNATRule] = [], uplinkAddress: String? = nil, uplinkAddress6: String? = nil,
        usesUplinkSwitch: Bool = false, uplinkMoveAttempt: UInt32? = nil
    ) {
        self.name = name
        self.routerKey = routerKey
        self.ports = ports
        self.snatSubnets = snatSubnets
        self.dnatRules = dnatRules
        self.uplinkAddress = uplinkAddress
        self.uplinkAddress6 = uplinkAddress6
        self.usesUplinkSwitch = usesUplinkSwitch
        self.uplinkMoveAttempt = uplinkMoveAttempt
    }

    /// Whether this router needs an external uplink attachment (any NAT — a
    /// floating IP needs the uplink exactly like subnet SNAT does).
    public var needsUplink: Bool { !snatSubnets.isEmpty || !dnatRules.isEmpty }
    /// The switch that connects this router to the provider network.
    public var externalSwitchName: String {
        usesUplinkSwitch ? OVNNaming.uplinkSwitchName : OVNNaming.externalSwitchName(routerKey: routerKey)
    }
    public var externalRouterPortName: String { OVNNaming.externalRouterPortName(routerKey: routerKey) }
    public var externalSwitchRouterPortName: String {
        OVNNaming.externalSwitchRouterPortName(routerKey: routerKey)
    }
    public var localnetPortName: String {
        usesUplinkSwitch ? OVNNaming.uplinkLocalnetPortName : OVNNaming.localnetPortName(routerKey: routerKey)
    }
}

/// The complete desired OVN L3 topology for one agent, derived purely from the
/// control plane's desired networks. Concrete uplink addressing (the host's
/// outbound IP) is resolved later by the actuator, not here.
public struct NetworkTopologyPlan: Equatable, Sendable {
    public let switches: [DesiredSwitch]
    public let routers: [DesiredRouter]

    public let usesTranslationBridge: Bool

    public init(switches: [DesiredSwitch], routers: [DesiredRouter], usesTranslationBridge: Bool = false) {
        self.usesTranslationBridge = usesTranslationBridge
        self.switches = switches
        self.routers = routers
    }

    /// The observed topology this plan implies once fully realized — the set of
    /// object identities the diff should converge to. Used to compute teardown
    /// (observed − desired) and as the fixture for idempotency tests.
    public var expectedTopology: ObservedNetworkTopology { expectedTopology(withoutUplinksOn: []) }

    /// `expectedTopology` minus everything that hangs off the external uplink
    /// (its switch and ports, SNAT, floating IPs) on the named routers.
    ///
    /// The plan is pure and wants an uplink wherever a network wants egress; it
    /// can't see that this host's `[ovn_uplink]` was removed. Naming those
    /// routers here is what makes their uplink objects teardown candidates.
    public func expectedTopology(withoutUplinksOn withdrawn: Set<String>) -> ObservedNetworkTopology {
        var routerNames = Set<String>()
        var routerPortNames = Set<String>()
        var switchRouterPortNames = Set<String>()
        var externalSwitchNames = Set<String>()
        var routerKeysOnOwnSwitch = Set<String>()
        var snatRules = Set<SNATRuleKey>()
        var dnatRules = Set<DNATRuleKey>()

        for router in routers {
            routerNames.insert(router.name)
            for port in router.ports {
                routerPortNames.insert(port.name)
                switchRouterPortNames.insert(port.switchPortName)
            }
            if router.needsUplink, !withdrawn.contains(router.name) {
                if usesTranslationBridge {
                    let port = NAT64.Port(key: router.routerKey)
                    routerPortNames.insert(port.name)
                    switchRouterPortNames.insert(port.peer)
                    externalSwitchNames.insert(NAT64.switchName)
                }
                externalSwitchNames.insert(router.externalSwitchName)
                if !router.usesUplinkSwitch { routerKeysOnOwnSwitch.insert(router.routerKey) }
                routerPortNames.insert(router.externalRouterPortName)
                switchRouterPortNames.insert(router.externalSwitchRouterPortName)
                for subnet in router.snatSubnets {
                    snatRules.insert(SNATRuleKey(router: router.name, logicalIP: subnet))
                }
                for rule in router.dnatRules {
                    dnatRules.insert(DNATRuleKey(router: router.name, externalIP: rule.externalIP))
                }
            }
        }

        return ObservedNetworkTopology(
            routerNames: routerNames,
            routerPortNames: routerPortNames,
            switchRouterPortNames: switchRouterPortNames,
            externalSwitchNames: externalSwitchNames,
            snatRules: snatRules,
            dnatRules: dnatRules,
            // Both localport kinds share one set. They are indistinguishable to
            // the sweep — same `type=localport`, same ownership marker — and
            // both are ours, so one difference covers both.
            serviceLocalPortNames: Set(
                switches.compactMap { $0.serviceLocalPort?.name }
                    + switches.compactMap { $0.resolverPort?.name }),
            tenantSwitchNames: Set(switches.map(\.name)),
            routerKeysOnOwnSwitch: routerKeysOnOwnSwitch)
    }
}

// MARK: - Observed topology and teardown

/// Identity of one SNAT rule, keyed by the router it lives on and the tenant
/// subnet it translates. The external IP is deliberately excluded: it can be
/// re-set in place (the uplink IP may change) without a delete/recreate.
public struct SNATRuleKey: Hashable, Sendable {
    public let router: String
    public let logicalIP: String
    public init(router: String, logicalIP: String) {
        self.router = router
        self.logicalIP = logicalIP
    }
}

/// Identity of one `dnat_and_snat` (floating IP) rule, keyed by the router it
/// lives on and the floating (external) address. The logical IP is
/// deliberately excluded: re-attaching a floating IP to another VM re-points
/// the same rule in place (like SNAT's re-pointable external IP) rather than
/// delete/recreate.
public struct DNATRuleKey: Hashable, Sendable {
    public let router: String
    public let externalIP: String
    public init(router: String, externalIP: String) {
        self.router = router
        self.externalIP = externalIP
    }
}

/// A snapshot of the OVN L3 objects this reconciler owns, as observed on the
/// host. Gathered by the actuator from OVSDB; diffed against a plan to find
/// what to tear down.
public struct ObservedNetworkTopology: Equatable, Sendable {
    public var routerNames: Set<String>
    public var routerPortNames: Set<String>
    public var switchRouterPortNames: Set<String>
    /// The site's uplink switch and the external switches of single routers.
    public var externalSwitchNames: Set<String>
    public var snatRules: Set<SNATRuleKey>
    public var dnatRules: Set<DNATRuleKey>
    /// `type=localport` metadata ports (STR-49). A separate set from
    /// `switchRouterPortNames` because the actuator filters that one on
    /// `portType == "router"`.
    public var serviceLocalPortNames: Set<String>
    /// The switches of the tenant networks that still have rows here: the switch
    /// itself, or `DHCP_Options` rows that outlived it. Both are root tables, so
    /// nothing in OVN collects either once the network is gone (STR-387).
    public var tenantSwitchNames: Set<String>
    /// The routers connected through an external switch of their own. Says how
    /// objects are connected rather than naming one, so teardown ignores it.
    public var routerKeysOnOwnSwitch: Set<String>
    /// Moves to the uplink switch that aren't finished or failed, by router key.
    /// Teardown ignores these too.
    public var uplinkMoves: [String: UplinkMoveRecord]

    public init(
        routerNames: Set<String> = [],
        routerPortNames: Set<String> = [],
        switchRouterPortNames: Set<String> = [],
        externalSwitchNames: Set<String> = [],
        snatRules: Set<SNATRuleKey> = [],
        dnatRules: Set<DNATRuleKey> = [],
        serviceLocalPortNames: Set<String> = [],
        tenantSwitchNames: Set<String> = [],
        routerKeysOnOwnSwitch: Set<String> = [],
        uplinkMoves: [String: UplinkMoveRecord] = [:]
    ) {
        self.routerNames = routerNames
        self.routerPortNames = routerPortNames
        self.switchRouterPortNames = switchRouterPortNames
        self.externalSwitchNames = externalSwitchNames
        self.snatRules = snatRules
        self.dnatRules = dnatRules
        self.serviceLocalPortNames = serviceLocalPortNames
        self.tenantSwitchNames = tenantSwitchNames
        self.routerKeysOnOwnSwitch = routerKeysOnOwnSwitch
        self.uplinkMoves = uplinkMoves
    }

    public var isEmpty: Bool {
        routerNames.isEmpty && routerPortNames.isEmpty && switchRouterPortNames.isEmpty
            && externalSwitchNames.isEmpty && snatRules.isEmpty && dnatRules.isEmpty
            && serviceLocalPortNames.isEmpty && tenantSwitchNames.isEmpty
    }

    /// Merge another topology's identities into this one.
    public mutating func formUnion(_ other: ObservedNetworkTopology) {
        routerNames.formUnion(other.routerNames)
        routerPortNames.formUnion(other.routerPortNames)
        switchRouterPortNames.formUnion(other.switchRouterPortNames)
        externalSwitchNames.formUnion(other.externalSwitchNames)
        snatRules.formUnion(other.snatRules)
        dnatRules.formUnion(other.dnatRules)
        serviceLocalPortNames.formUnion(other.serviceLocalPortNames)
        tenantSwitchNames.formUnion(other.tenantSwitchNames)
        routerKeysOnOwnSwitch.formUnion(other.routerKeysOnOwnSwitch)
    }
}

/// One teardown side effect: an owned OVN object present on the host that the
/// desired plan no longer wants. Ordered by the reconciler so dependents go
/// before the objects they reference.
public enum NetworkTeardownAction: Equatable, Sendable {
    case dnat(router: String, externalIP: String)
    case snat(router: String, logicalIP: String)
    /// Nothing references a metadata localport, so its position in the order is
    /// free; it sits with the other switch-port removals.
    case serviceLocalPort(name: String)
    case switchRouterPort(name: String)
    case routerPort(name: String)
    case externalSwitch(name: String)
    case router(name: String)
    /// Last, so the ports the actions above remove are already off the switch:
    /// it is only deleted once nothing is attached to it.
    case tenantSwitch(name: String)

    /// Whether this takes a router off the uplink: its gateway port, or the
    /// switch port that connects it.
    var removesGatewayPort: Bool {
        switch self {
        case .routerPort(let name): name.hasPrefix(OVNNaming.externalRouterPortName(routerKey: ""))
        case .switchRouterPort(let name): name.hasPrefix(OVNNaming.externalSwitchRouterPortPrefix)
        default: false
        }
    }
}

/// What `NetworkActuator.ensureUplink` found for a router that wants egress.
public enum UplinkState: Equatable, Sendable {
    /// The uplink is realized; NAT can be programmed over it.
    case ready
    /// No usable uplink this pass (a configuration error, or another host is the
    /// gateway). Nothing new is programmed and nothing live is touched.
    case unavailable
    /// The operator removed this host's uplink configuration and no other host
    /// is the gateway, so what an earlier configuration realized is torn down.
    case withdrawn
}

/// OVN object identities that teardown must never touch, regardless of the plan.
/// Built only from the networks a sync *skipped as stale* (present in the sync
/// but at a generation older than one already applied), so those networks —
/// absent from the applied plan yet still live — are left exactly as-is. It is
/// deliberately NOT built from current networks: a current network's dropped
/// objects (e.g. SNAT after `externalAccess` is turned off) must still be torn
/// down. SNAT is protected precisely by (router, subnet), not by router, so a
/// stale network can't shield a current sibling's SNAT on a shared router.
public typealias ProtectedTopology = ObservedNetworkTopology

// MARK: - Reconciler

/// Pure planning for L3 network reconciliation. No side effects, fully testable.
public enum NetworkReconciler {

    /// Build the desired OVN topology from the control plane's desired networks.
    ///
    /// * One tenant switch per network.
    /// * Networks grouped by `routerKey` share one logical router; each network
    ///   with a gateway contributes a router port (its L3 gateway) — this is
    ///   what gives cross-switch east-west within a project.
    /// * A network with a gateway and `externalAccess` contributes a SNAT subnet
    ///   on its router — outbound internet.
    /// * A router-key group with no gatewayed network yields no router (nothing
    ///   to route). Output is fully sorted, so the plan is deterministic.
    /// * A router with an uplink address of its own joins the site's uplink
    ///   switch. Without one it would claim the same address and MAC as other
    ///   routers there, so it gets an external switch to itself.
    /// * Floating IPs on a network in `announced` stay on the gateway host.
    /// * A router in `routerKeysOnOwnSwitch` stays on its own switch, address or
    ///   not. `UplinkSwitchMove` moves one that carries traffic.
    public static func plan(
        networks: [DesiredNetworkState], routerKeysOnOwnSwitch: Set<String> = [], announced: Set<UUID> = [],
        usesTranslationBridge: Bool = false
    ) -> NetworkTopologyPlan {
        // Sorted by (name, id): names are unique only within a project (issue
        // #765), so name alone is not a total order and Swift's sort is not
        // stable — two same-named networks would order arbitrarily.
        let sorted = networks.sorted { ($0.name, $0.networkID) < ($1.name, $1.networkID) }

        let switches = sorted.map { network -> DesiredSwitch in
            let switchName = OVNNaming.switchName(networkId: validatedProtocolUUID(network.networkID))
            let serviceLocalPort =
                network.metadataEnabled
                ? DesiredServiceLocalPort(
                    name: OVNNaming.serviceLocalPortName(networkId: validatedProtocolUUID(network.networkID)),
                    switchName: switchName,
                    mac: OVNNaming.serviceLocalPortMAC(networkId: validatedProtocolUUID(network.networkID)),
                    ips: InstanceMetadataEndpoint.addresses)
                : nil
            // The resolver's own localport, carrying this network's distinct
            // address pair. Separate from the metadata port because the two
            // terminate in different namespaces (ADR 0008), and present only
            // when the control plane has actually allocated the pair — an
            // address it has not committed to is one no agent should publish.
            var resolverPort: DesiredServiceLocalPort?
            if network.resolverEnabled, network.hasResolverAddresses,
                !network.resolverAddresses.values.isEmpty
            {
                resolverPort = DesiredServiceLocalPort(
                    name: OVNNaming.resolverPortName(networkId: validatedProtocolUUID(network.networkID)),
                    switchName: switchName,
                    mac: OVNNaming.resolverPortMAC(networkId: validatedProtocolUUID(network.networkID)),
                    ips: network.resolverAddresses.values)
            }
            return DesiredSwitch(
                name: switchName, subnet: network.subnet.isEmpty ? network.subnet6 : network.subnet,
                serviceLocalPort: serviceLocalPort,
                resolverPort: resolverPort)
        }

        // Group by router key, preserving deterministic order.
        var groups: [String: [DesiredNetworkState]] = [:]
        for network in sorted { groups[network.routerKey, default: []].append(network) }

        var routers: [DesiredRouter] = []
        for routerKey in groups.keys.sorted() {
            let members = groups[routerKey] ?? []
            var ports: [DesiredRouterPort] = []
            var snatSubnets: [String] = []
            var dnatRules: [DesiredDNATRule] = []

            for network in members {
                guard let gateway = gateway(of: network) else { continue }

                ports.append(
                    DesiredRouterPort(
                        name: OVNNaming.routerPortName(networkId: validatedProtocolUUID(network.networkID)),
                        switchName: OVNNaming.switchName(networkId: validatedProtocolUUID(network.networkID)),
                        switchPortName: OVNNaming.switchRouterPortName(
                            networkId: validatedProtocolUUID(network.networkID)),
                        mac: gateway.mac,
                        cidrs: gateway.cidrs,
                        ipv6RAConfigs: gateway.subnet6 == nil
                            ? nil : Self.ipv6RAConfigs(externalAccess: network.externalAccess)))

                // The v6 prefix gets its own SNAT rule beside the v4 one, so the
                // default route the port's RAs advertise actually leads
                // somewhere (issue #519). Planned whenever the port has
                // IPv6 — the actuator skips it when the operator configured no
                // IPv6 uplink, exactly as it skips v4 SNAT with no `[ovn_uplink]`
                // at all. Canonical (RFC 5952, masked) form, so
                // the key matches what OVN reports back and never churns.
                if network.externalAccess {
                    snatSubnets += [gateway.subnet, gateway.subnet6].compactMap(\.self)

                    // Floating IPs (issue #344): each attachment becomes a
                    // `dnat_and_snat` rule on this router, with the VM's LSP
                    // name + a derived MAC so the NAT is distributed to the
                    // VM's chassis. Gated on `externalAccess` — an isolated
                    // (`-internal`) router must never grow an uplink, and the
                    // control plane rejects attaching to no-egress networks.
                    // One that leads to a load balancer is an address of the
                    // load balancer instead (`LoadBalancerReconciler`).
                    let balanced = Set(network.loadBalancers.values.map(\.vip))
                    // The VM's own host would also translate its answers to
                    // clients that reached it at its private address, which only
                    // an announced network has. The gateway host knows them apart.
                    let isAnnounced = announced.contains(validatedProtocolUUID(network.networkID))
                    for fip in network.floatingIPs.values where !balanced.contains(fip.logicalIp) {
                        let logicalPort: String?
                        if fip.hasVmID, fip.hasNicIndex, !isAnnounced {
                            logicalPort = OVNNaming.vmPortName(
                                vmId: fip.vmID, nicIndex: Int(fip.nicIndex))
                        } else {
                            // Without a VM's port the NAT stays on the gateway host.
                            logicalPort = nil
                        }
                        dnatRules.append(
                            DesiredDNATRule(
                                externalIP: fip.externalIp,
                                logicalIP: fip.logicalIp,
                                logicalPort: logicalPort,
                                externalMAC: logicalPort == nil
                                    ? nil : OVNNaming.floatingIPMAC(externalIP: fip.externalIp)))
                    }
                }
            }

            // No gatewayed network in this group → no router to create.
            guard !ports.isEmpty else { continue }

            let uplinkAddress = members.lazy.compactMap(\.optionalUplinkAddress).first
            routers.append(
                DesiredRouter(
                    name: OVNNaming.routerName(routerKey: routerKey),
                    routerKey: routerKey,
                    ports: ports,
                    snatSubnets: snatSubnets,
                    dnatRules: dnatRules.sorted { $0.externalIP < $1.externalIP },
                    uplinkAddress: uplinkAddress,
                    uplinkAddress6: members.lazy.compactMap(\.optionalUplinkAddress6).first,
                    usesUplinkSwitch: uplinkAddress != nil && !routerKeysOnOwnSwitch.contains(routerKey),
                    uplinkMoveAttempt: members.lazy.compactMap(\.optionalUplinkMoveAttempt).max()))
        }

        return NetworkTopologyPlan(switches: switches, routers: routers, usesTranslationBridge: usesTranslationBridge)
    }

    /// The OVN objects protected from teardown for the networks a sync skipped
    /// as stale — every object each (and its shared router/uplink) could own, so
    /// a stale network keeps its live objects. Pass ONLY the stale-skipped
    /// networks: current networks are governed by the plan so their dropped
    /// objects are still torn down. SNAT is protected precisely by (router,
    /// subnet) so a stale network shields only its own SNAT on a shared router.
    public static func protectedTopology(forStale stale: [DesiredNetworkState]) -> ProtectedTopology {
        var protected = ProtectedTopology()
        for network in stale {
            let routerName = OVNNaming.routerName(routerKey: network.routerKey)
            protected.routerPortNames.insert(
                OVNNaming.routerPortName(networkId: validatedProtocolUUID(network.networkID)))
            protected.switchRouterPortNames.insert(
                OVNNaming.switchRouterPortName(networkId: validatedProtocolUUID(network.networkID)))
            protected.routerNames.insert(routerName)
            protected.externalSwitchNames.insert(OVNNaming.externalSwitchName(routerKey: network.routerKey))
            protected.externalSwitchNames.insert(OVNNaming.uplinkSwitchName)
            let translation = NAT64.Port(key: network.routerKey)
            protected.routerPortNames.insert(translation.name)
            protected.switchRouterPortNames.insert(translation.peer)
            protected.externalSwitchNames.insert(NAT64.switchName)
            protected.routerPortNames.insert(OVNNaming.externalRouterPortName(routerKey: network.routerKey))
            protected.switchRouterPortNames.insert(
                OVNNaming.externalSwitchRouterPortName(routerKey: network.routerKey))
            if !network.subnet.isEmpty {
                protected.snatRules.insert(SNATRuleKey(router: routerName, logicalIP: network.subnet))
            }
            // Protect the v6 SNAT rule on the same terms. Keyed off `subnet6`
            // parsing alone — a superset of the condition that plans the rule —
            // because over-protecting only defers a teardown, while
            // under-protecting drops a stale network's live egress.
            if network.hasSubnet6, let cidr6 = IPv6CIDR(network.subnet6) {
                protected.snatRules.insert(SNATRuleKey(router: routerName, logicalIP: cidr6.description))
            }
            // A stale network's floating IPs keep their live NAT rules, on the
            // same over-protection-is-safe terms as SNAT.
            for fip in network.floatingIPs.values {
                protected.dnatRules.insert(DNATRuleKey(router: routerName, externalIP: fip.externalIp))
            }
            protected.tenantSwitchNames.insert(
                OVNNaming.switchName(networkId: validatedProtocolUUID(network.networkID)))
            // A stale network keeps *both* its localports, unconditionally
            // rather than only when the matching flag is set: over-protection
            // defers a teardown by one sync, under-protection drops a live
            // service. Both are named here rather than one, because they are
            // separate rows since ADR 0008 — and the resolver is the costlier
            // of the two to drop, since a guest whose resolver address stops
            // answering ARP loses external name resolution as well as internal.
            protected.serviceLocalPortNames.insert(
                OVNNaming.serviceLocalPortName(networkId: validatedProtocolUUID(network.networkID)))
            protected.serviceLocalPortNames.insert(
                OVNNaming.resolverPortName(networkId: validatedProtocolUUID(network.networkID)))
        }
        return protected
    }

    /// Resolver localports whose networks express no resolver opinion are
    /// protected from teardown. Resolver capability remains optional because
    /// it is deliberately withheld when the site cannot provide the service.
    ///
    /// Deliberately the one thing protected from a *current* network, against
    /// the rule `protectedTopology(forStale:)` documents. It has to be: teardown
    /// is `observed − desired`, so silence from a rolled-back control plane
    /// would plan no port and thereby delete a live one on every pass — a
    /// downgrade would take the metadata service down fleet-wide. `false` is an
    /// opinion and is *not* protected, which is what makes turning the feature
    /// off actually remove the port.
    ///
    /// Pass the networks the sync applied (the same list handed to `plan`).
    public static func serviceLocalPortProtection(for networks: [DesiredNetworkState]) -> ProtectedTopology {
        var protected = ProtectedTopology()
        for network in networks where !network.hasResolverEnabled {
            protected.serviceLocalPortNames.insert(
                OVNNaming.resolverPortName(networkId: validatedProtocolUUID(network.networkID)))
        }
        return protected
    }

    /// Owned OVN objects present on the host that the plan no longer wants,
    /// ordered so dependents are removed before the objects they reference
    /// (SNAT rules and peered ports before their routers/switches). Objects in
    /// `protected` are never torn down — they belong to a network still present
    /// in the sync whose (stale) generation kept it out of the applied plan.
    /// `withdrawnUplinks` names the routers whose uplink configuration is gone.
    public static func teardownActions(
        desired: NetworkTopologyPlan,
        observed: ObservedNetworkTopology,
        protected: ProtectedTopology = ProtectedTopology(),
        withdrawnUplinks: Set<String> = []
    ) -> [NetworkTeardownAction] {
        let want = desired.expectedTopology(withoutUplinksOn: withdrawnUplinks)
        var actions: [NetworkTeardownAction] = []

        for rule in observed.dnatRules.subtracting(want.dnatRules).sorted(by: dnatOrder)
        where !protected.dnatRules.contains(rule) {
            actions.append(.dnat(router: rule.router, externalIP: rule.externalIP))
        }
        for rule in observed.snatRules.subtracting(want.snatRules).sorted(by: snatOrder)
        where !protected.snatRules.contains(rule) {
            actions.append(.snat(router: rule.router, logicalIP: rule.logicalIP))
        }
        for name in observed.serviceLocalPortNames.subtracting(want.serviceLocalPortNames).sorted()
        where !protected.serviceLocalPortNames.contains(name) {
            actions.append(.serviceLocalPort(name: name))
        }
        for name in observed.switchRouterPortNames.subtracting(want.switchRouterPortNames).sorted()
        where !protected.switchRouterPortNames.contains(name) {
            actions.append(.switchRouterPort(name: name))
        }
        for name in observed.routerPortNames.subtracting(want.routerPortNames).sorted()
        where !protected.routerPortNames.contains(name) {
            actions.append(.routerPort(name: name))
        }
        for name in observed.externalSwitchNames.subtracting(want.externalSwitchNames).sorted()
        where !protected.externalSwitchNames.contains(name) {
            actions.append(.externalSwitch(name: name))
        }
        for name in observed.routerNames.subtracting(want.routerNames).sorted()
        where !protected.routerNames.contains(name) {
            actions.append(.router(name: name))
        }
        for name in observed.tenantSwitchNames.subtracting(want.tenantSwitchNames).sorted()
        where !protected.tenantSwitchNames.contains(name) {
            actions.append(.tenantSwitch(name: name))
        }
        return actions
    }

    // MARK: - Helpers

    /// What a network's router port is made of.
    struct Gateway: Equatable {
        let mac: String
        /// The port's addresses, v4 first.
        let cidrs: [String]
        /// The subnets behind the port. Canonical for IPv6, as sent for IPv4.
        let subnet: String?
        let subnet6: String?
    }

    /// The L3 gateway a network wants, or nil when it is switch-only.
    ///
    /// L3 needs a gateway address (the router port's) and a prefix from the same
    /// family's subnet. A network with an IPv4 subnet but no usable IPv4 gateway
    /// stays switch-only, whatever its IPv6 says. Unparsable IPv6 leaves such a
    /// port with IPv4 only and never drops it, because IPv4 service must survive
    /// a bad IPv6 edit.
    static func gateway(of network: DesiredNetworkState) -> Gateway? {
        var cidrs: [String] = []
        if !network.subnet.isEmpty {
            guard network.hasGateway, IPv4Address(network.gateway) != nil,
                let prefix = prefixLength(ofCIDR: network.subnet)
            else { return nil }
            cidrs.append("\(network.gateway)/\(prefix)")
        }
        var subnet6: String?
        if network.hasSubnet6, network.hasGateway6,
            let cidr6 = IPv6CIDR(network.subnet6), let address = IPv6Address(network.gateway6),
            cidr6.contains(address)
        {
            cidrs.append("\(address)/\(cidr6.prefix)")
            subnet6 = cidr6.description
        }
        guard !cidrs.isEmpty else { return nil }
        // Networks from before `router_mac` keep the MAC derived from their IPv4
        // gateway: another one would invalidate guests' neighbor caches and the
        // link-local address of their IPv6 default route.
        let mac =
            network.optionalRouterMac.flatMap(MACAddress.init(allocated:))?.description
            ?? OVNNaming.routerPortMAC(gateway: network.gateway)
            ?? NetworkRouterMAC.make(networkId: validatedProtocolUUID(network.networkID))
        return Gateway(
            mac: mac, cidrs: cidrs, subnet: network.subnet.isEmpty ? nil : network.subnet, subnet6: subnet6)
    }

    /// The `ipv6_ra_configs` map for a router port with IPv6. Stateful mode:
    /// addresses come from DHCPv6 (control-plane IPAM pins them), while the RA
    /// carries the on-link prefix and default route — the piece DHCPv6 cannot
    /// deliver. Periodic sends keep guests' routes alive without solicitation.
    ///
    /// Every router announces itself as a default router: OVN 26.03 has no way
    /// to announce a lifetime of 0. A network without external access asks
    /// guests to prefer another network's router, for guests with NICs on both.
    public static func ipv6RAConfigs(externalAccess: Bool) -> [String: String] {
        var configs = [
            "address_mode": "dhcpv6_stateful",
            "send_periodic": "true",
            "max_interval": "900",
            "min_interval": "300",
        ]
        if !externalAccess { configs["router_preference"] = "LOW" }
        return configs
    }

    /// The prefix length of a CIDR string such as `192.168.1.0/24` → 24.
    static func prefixLength(ofCIDR cidr: String) -> Int? {
        guard let slash = cidr.firstIndex(of: "/") else { return nil }
        let value = cidr[cidr.index(after: slash)...]
        guard let prefix = Int(value), (0...32).contains(prefix) else { return nil }
        return prefix
    }

    private static func snatOrder(_ a: SNATRuleKey, _ b: SNATRuleKey) -> Bool {
        (a.router, a.logicalIP) < (b.router, b.logicalIP)
    }

    private static func dnatOrder(_ a: DNATRuleKey, _ b: DNATRuleKey) -> Bool {
        (a.router, a.externalIP) < (b.router, b.externalIP)
    }

    private static func switchOwners(
        _ switchName: String, in networks: [DesiredNetworkState]
    ) -> Set<UUID> {
        Set(
            networks.filter { OVNNaming.switchName(networkId: validatedProtocolUUID($0.networkID)) == switchName }.map {
                validatedProtocolUUID($0.networkID)
            })
    }

    private static func routerOwners(
        _ routerName: String, in networks: [DesiredNetworkState]
    ) -> Set<UUID> {
        Set(
            networks.filter { network in
                OVNNaming.routerName(routerKey: network.routerKey) == routerName && gateway(of: network) != nil
            }.map { validatedProtocolUUID($0.networkID) })
    }

    /// Retired router-scoped rows have already disappeared from the desired
    /// subnet or floating-IP list. Attribute their removal by the stable
    /// router key instead of the obsolete value being removed.
    private static func routerIdentityOwners(
        _ routerName: String, in networks: [DesiredNetworkState]
    ) -> Set<UUID> {
        Set(
            networks.filter {
                OVNNaming.routerName(routerKey: $0.routerKey) == routerName
            }.map { validatedProtocolUUID($0.networkID) })
    }

    private static func routerPortOwners(
        _ portName: String, in networks: [DesiredNetworkState]
    ) -> Set<UUID> {
        let direct = Set(
            networks.filter {
                OVNNaming.routerPortName(networkId: validatedProtocolUUID($0.networkID)) == portName
                    || OVNNaming.switchRouterPortName(networkId: validatedProtocolUUID($0.networkID)) == portName
            }.map { validatedProtocolUUID($0.networkID) })
        if !direct.isEmpty { return direct }
        return Set(
            networks.filter {
                OVNNaming.externalRouterPortName(routerKey: $0.routerKey) == portName
                    || OVNNaming.externalSwitchRouterPortName(routerKey: $0.routerKey) == portName
            }.map { validatedProtocolUUID($0.networkID) })
    }

    private static func servicePortOwners(
        _ portName: String, in networks: [DesiredNetworkState]
    ) -> Set<UUID> {
        Set(
            networks.filter {
                OVNNaming.serviceLocalPortName(networkId: validatedProtocolUUID($0.networkID)) == portName
                    || OVNNaming.resolverPortName(networkId: validatedProtocolUUID($0.networkID)) == portName
            }.map { validatedProtocolUUID($0.networkID) })
    }

    private static func snatOwners(
        router: String, logicalIP: String, in networks: [DesiredNetworkState]
    ) -> Set<UUID> {
        Set(
            networks.filter { network in
                guard OVNNaming.routerName(routerKey: network.routerKey) == router else { return false }
                if network.subnet == logicalIP { return true }
                return network.hasSubnet6 && IPv6CIDR(network.subnet6)?.description == logicalIP
            }.map { validatedProtocolUUID($0.networkID) })
    }

    private static func dnatOwners(
        router: String, externalIP: String, in networks: [DesiredNetworkState]
    ) -> Set<UUID> {
        Set(
            networks.filter { network in
                OVNNaming.routerName(routerKey: network.routerKey) == router
                    && network.floatingIPs.values.contains { $0.externalIp == externalIP }
            }.map { validatedProtocolUUID($0.networkID) })
    }

    /// An uplink exists only for the networks that contributed NAT to this
    /// router. Gatewayed siblings that requested no external access still own
    /// router ports and east-west routing, but not this egress dependency.
    private static func uplinkOwners(
        _ router: DesiredRouter, in networks: [DesiredNetworkState]
    ) -> Set<UUID> {
        var owners = Set<UUID>()
        for subnet in router.snatSubnets {
            owners.formUnion(snatOwners(router: router.name, logicalIP: subnet, in: networks))
        }
        for rule in router.dnatRules {
            owners.formUnion(dnatOwners(router: router.name, externalIP: rule.externalIP, in: networks))
        }
        return owners
    }

    private static func teardownOwners(
        _ action: NetworkTeardownAction, in networks: [DesiredNetworkState]
    ) -> Set<UUID> {
        switch action {
        case .dnat(let router, _), .snat(let router, _):
            return routerIdentityOwners(router, in: networks)
        case .serviceLocalPort(let name):
            return servicePortOwners(name, in: networks)
        case .switchRouterPort(let name), .routerPort(let name):
            return routerPortOwners(name, in: networks)
        case .externalSwitch(OVNNaming.uplinkSwitchName):
            return Set(networks.filter(\.externalAccess).map { validatedProtocolUUID($0.networkID) })
        case .externalSwitch(let name):
            return Set(
                networks.filter {
                    OVNNaming.externalSwitchName(routerKey: $0.routerKey) == name
                }.map { validatedProtocolUUID($0.networkID) })
        case .router(let name):
            return routerIdentityOwners(name, in: networks)
        case .tenantSwitch(let name):
            return switchOwners(name, in: networks)
        }
    }
}

// MARK: - Actuator and apply orchestration

/// The live OVN side effects the reconciler drives, implemented by
/// `NetworkServiceLinux`. Every method must be idempotent at the "already
/// satisfied" level — level-triggered syncs re-drive them — so ensuring a
/// router that exists or removing one that is already gone is a no-op.
public protocol NetworkActuator: Sendable {
    /// Snapshot of the L3 objects this reconciler owns, from OVSDB.
    func observeTopology() async throws -> ObservedNetworkTopology
    func ensureSwitch(_ desired: DesiredSwitch) async throws
    /// Ensure a network's metadata `localport` exists with the right type and
    /// addresses, rewriting a drifted row in place — the name is derived from
    /// the network, so the row is stable across edits.
    func ensureServiceLocalPort(_ port: DesiredServiceLocalPort) async throws
    func removeServiceLocalPort(name: String) async throws
    func ensureRouter(_ router: DesiredRouter) async throws
    /// Create the tenant router port and its peering `type=router` switch port.
    func ensureRouterPort(_ port: DesiredRouterPort, onRouter routerName: String) async throws
    /// Ensure the external uplink attachment (the uplink switch or the router's
    /// own external switch, its localnet port, and a gateway router port) for a
    /// router that needs SNAT. Anything but `.ready`
    /// skips NAT this pass; `.withdrawn` also tears down what is there. Must
    /// not remove anything itself: only the reconciler knows what is protected.
    func ensureUplink(for router: DesiredRouter) async throws -> UplinkState
    /// Remove the default routes a withdrawn uplink installed on the router.
    /// Separate from the teardown actions because the topology snapshot doesn't
    /// carry static routes.
    func removeUplinkRoutes(for router: DesiredRouter) async throws
    /// Translate `logicalIP` to the address the router holds on the uplink.
    func ensureSNAT(router: DesiredRouter, logicalIP: String) async throws
    func removeSNAT(router routerName: String, logicalIP: String) async throws
    /// Ensure a floating IP's `dnat_and_snat` rule (issue #344), re-pointing
    /// an existing rule for the same external IP in place when the attachment
    /// moved to another VM.
    func ensureDNAT(router routerName: String, rule: DesiredDNATRule) async throws
    func removeDNAT(router routerName: String, externalIP: String) async throws
    func removeSwitchRouterPort(name: String) async throws
    func removeRouterPort(name: String) async throws
    func removeExternalSwitch(name: String) async throws
    func removeRouter(name: String) async throws
    /// Remove a deleted network's switch and its `DHCP_Options` rows. Leaves
    /// both alone, without failing, while a port is still on the switch: the
    /// workload it belongs to is removed first, and a later pass finishes this.
    func removeTenantSwitch(name: String) async throws
    /// The Strato-managed `DNS` rows in the northbound database, with the
    /// switches currently referencing each (STR-39). Rows without the managed
    /// marker are never reported: an operator's own rows in the shared `DNS`
    /// table are not this reconciler's to converge.
    func observeDNSZones() async throws -> [ObservedDNSZone]
    /// Apply one zone's decided convergence: create or update its row, then
    /// attach and detach the switches named in the write. The write already
    /// says what changed, so this must not re-derive the diff.
    func ensureDNSZone(_ write: DNSZoneWrite) async throws
    /// Delete a managed `DNS` row. `Logical_Switch.dns_records` is a weak
    /// reference set, so no detach is needed first.
    func removeDNSZone(uuid: String) async throws
}

extension NetworkReconciler {
    /// Converge the host's OVN L3 topology toward the desired networks. Ensures
    /// desired objects first (idempotent), then tears down owned objects the
    /// plan no longer wants. Gateway ports are the exception: an obsolete one can
    /// hold the uplink address a new router was just given, so it goes before any
    /// router is ensured. Best-effort per object: a single failing network is
    /// logged and skipped so it can't stall the rest of the sync — the periodic
    /// level-triggered sync retries it. Throws only when the topology snapshot
    /// itself can't be read (teardown can't be computed safely without it).
    @discardableResult
    public static func reconcile(
        networks: [DesiredNetworkState],
        actuator: any NetworkActuator,
        logger: Logger,
        protected: ProtectedTopology = ProtectedTopology(),
        announced: Set<UUID> = [], usesTranslationBridge: Bool = false
    ) async throws -> [ReconcileStepFailure] {
        for network in networks { try network.validateProtocol() }
        // Only assigned addresses let a router use the uplink switch or take an
        // address another router had, so other syncs don't pay for this snapshot.
        let before =
            networks.contains(where: { $0.optionalUplinkAddress != nil })
            ? try await actuator.observeTopology() : nil
        let topology = plan(
            networks: networks, routerKeysOnOwnSwitch: before?.routerKeysOnOwnSwitch ?? [], announced: announced,
            usesTranslationBridge: usesTranslationBridge)
        var failures: [ReconcileStepFailure] = []

        for desired in topology.switches {
            let owners = switchOwners(desired.name, in: networks)
            if let failure = await observeAttempt(
                logger, "ensure switch \(desired.name)",
                affectedNetworkIds: owners,
                {
                    try await actuator.ensureSwitch(desired)
                })
            {
                failures.append(failure)
                continue
            }
            if let metadata = desired.serviceLocalPort,
                let failure = await observeAttempt(
                    logger, "ensure metadata port \(metadata.name)",
                    affectedNetworkIds: owners,
                    {
                        try await actuator.ensureServiceLocalPort(metadata)
                    })
            {
                failures.append(failure)
            }
            if let resolver = desired.resolverPort,
                let failure = await observeAttempt(
                    logger, "ensure resolver port \(resolver.name)",
                    affectedNetworkIds: owners,
                    {
                        try await actuator.ensureServiceLocalPort(resolver)
                    })
            {
                failures.append(failure)
            }
        }

        if let before {
            let obsoleteGatewayPorts = teardownActions(desired: topology, observed: before, protected: protected)
                .filter(\.removesGatewayPort)
            failures += await tearDown(obsoleteGatewayPorts, networks: networks, actuator: actuator, logger: logger)
        }

        var withdrawnUplinks = Set<String>()
        for router in topology.routers {
            let affectedRouterIDs = routerOwners(router.name, in: networks)
            let affectedUplinkIDs = uplinkOwners(router, in: networks)
            if let failure = await observeAttempt(
                logger, "ensure router \(router.name)",
                affectedNetworkIds: affectedRouterIDs,
                {
                    try await actuator.ensureRouter(router)
                })
            {
                failures.append(failure)
                continue
            }

            for port in router.ports {
                if let failure = await observeAttempt(
                    logger, "ensure router port \(port.name)",
                    affectedNetworkIds: routerPortOwners(port.name, in: networks),
                    {
                        try await actuator.ensureRouterPort(port, onRouter: router.name)
                    })
                {
                    failures.append(failure)
                }
            }

            guard router.needsUplink else { continue }
            var uplink = UplinkState.unavailable
            if let failure = await observeAttempt(
                logger, "ensure uplink for \(router.name)",
                affectedNetworkIds: affectedUplinkIDs,
                {
                    uplink = try await actuator.ensureUplink(for: router)
                })
            {
                failures.append(failure)
            }
            // A network skipped as stale may still be using this router's uplink,
            // so all of it waits, this router's other networks included: taking
            // only part of it away would cut the protected network's egress.
            if uplink == .withdrawn,
                !protected.externalSwitchNames.contains(OVNNaming.externalSwitchName(routerKey: router.routerKey))
            {
                if let failure = await observeAttempt(
                    logger, "remove uplink routes from \(router.name)",
                    affectedNetworkIds: affectedUplinkIDs,
                    {
                        try await actuator.removeUplinkRoutes(for: router)
                    })
                {
                    failures.append(failure)
                } else {
                    withdrawnUplinks.insert(router.name)
                }
            }
            guard uplink == .ready else {
                logger.warning(
                    "No detectable host uplink; skipping SNAT this pass",
                    metadata: ["router": .string(router.name)])
                failures.append(
                    ReconcileStepFailure(
                        message: "No detectable host uplink for \(router.name); SNAT is not realized",
                        classification: .blocked,
                        affectedNetworkIds: affectedUplinkIDs))
                continue
            }
            for subnet in router.snatSubnets {
                if let failure = await observeAttempt(
                    logger, "ensure SNAT \(subnet) on \(router.name)",
                    affectedNetworkIds: snatOwners(
                        router: router.name, logicalIP: subnet, in: networks),
                    {
                        try await actuator.ensureSNAT(router: router, logicalIP: subnet)
                    })
                {
                    failures.append(failure)
                }
            }
            for rule in router.dnatRules {
                if let failure = await observeAttempt(
                    logger, "ensure floating IP \(rule.externalIP) on \(router.name)",
                    affectedNetworkIds: dnatOwners(
                        router: router.name, externalIP: rule.externalIP, in: networks),
                    { try await actuator.ensureDNAT(router: router.name, rule: rule) })
                {
                    failures.append(failure)
                }
            }
        }

        let observed = try await actuator.observeTopology()
        // The way back for a router that hasn't been seen working on the uplink
        // switch yet.
        var protected = protected
        for router in topology.routers
        where router.usesUplinkSwitch && !withdrawnUplinks.contains(router.name)
            && observed.uplinkMoves[router.routerKey]?.state == .checking
        {
            protected.externalSwitchNames.insert(OVNNaming.externalSwitchName(routerKey: router.routerKey))
        }
        let actions = teardownActions(
            desired: topology, observed: observed, protected: protected, withdrawnUplinks: withdrawnUplinks)
        failures += await tearDown(actions, networks: networks, actuator: actuator, logger: logger)
        return failures
    }

    private static func tearDown(
        _ actions: [NetworkTeardownAction], networks: [DesiredNetworkState], actuator: any NetworkActuator,
        logger: Logger
    ) async -> [ReconcileStepFailure] {
        var failures: [ReconcileStepFailure] = []
        for action in actions {
            if let failure = await observeAttempt(
                logger, "teardown \(action)",
                affectedNetworkIds: teardownOwners(action, in: networks),
                {
                    switch action {
                    case .dnat(let router, let externalIP):
                        try await actuator.removeDNAT(router: router, externalIP: externalIP)
                    case .snat(let router, let logicalIP):
                        try await actuator.removeSNAT(router: router, logicalIP: logicalIP)
                    case .serviceLocalPort(let name):
                        try await actuator.removeServiceLocalPort(name: name)
                    case .switchRouterPort(let name):
                        try await actuator.removeSwitchRouterPort(name: name)
                    case .routerPort(let name):
                        try await actuator.removeRouterPort(name: name)
                    case .externalSwitch(let name):
                        try await actuator.removeExternalSwitch(name: name)
                    case .router(let name):
                        try await actuator.removeRouter(name: name)
                    case .tenantSwitch(let name):
                        try await actuator.removeTenantSwitch(name: name)
                    }
                })
            {
                failures.append(failure)
            }
        }
        return failures
    }

}
