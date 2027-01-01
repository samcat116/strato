import Foundation
import Logging
import StratoShared
import StratoAgentCore

#if os(Linux)
import SwiftOVN
#endif

actor NetworkServiceLinux: NetworkServiceProtocol {
    let logger: Logger
    /// OVN NB connection string in OVN syntax (`unix:<path>`, `tcp:<host>:<port>`,
    /// `ssl:<host>:<port>`). Defaults to the legacy per-node local socket; a
    /// site's agents all point it at the site's shared ovn-central (issue #343).
    let ovnNBConnection: String
    /// TLS material for an `ssl:` NB endpoint (CA, client cert/key). Nil for
    /// `unix:`/`tcp:` connections, or for `ssl:` with system trust roots.
    let ovnNBTLS: OVNNorthboundTLSConfig?
    let ovsSocketPath: String
    let chassisConfig: OVNChassisConfig
    /// Site uplink for SNAT egress; nil disables SNAT (issue #342). SNAT needs a
    /// dedicated external IP the host doesn't own, so it is explicit config.
    let uplinkConfig: OVNUplinkConfig?
    /// This host's `[host_uplink]`, and what its site's hosts share (STR-433),
    /// from the last sync.
    let hostUplink: HostUplinkConfig?
    var siteUplink: DesiredSiteUplink?
    /// The result of the last `reconcileHostUplink`. Nil before the first.
    var hostUplinkStatus: HostUplinkStatus?
    /// The bridge that connects this host to the outside. Nil without an uplink.
    var hostUplinkBridge: String?
    /// The links that the kernel routes VM traffic to. Empty at a LAN site.
    var hostUplinkLinks: [String] = []
    var hostUplinkFailedAt: ContinuousClock.Instant?
    /// The announced networks that this host doesn't route, with the reasons.
    var refusedAnnouncements: [UUID: String] = [:]
    /// False after the host's firewall rules couldn't be read, to log that once.
    var canCheckFirewall = true
    /// The external router ports of the networks with external access in the last
    /// sync, by network id.
    var uplinkPortNames: [UUID: String] = [:]
    /// The hosts that can be the gateway, first choice first, for each external
    /// router port whose gateway Strato has to move itself.
    var watchedGateways: [String: [String]] = [:]
    var gatewayWatch = GatewayHostWatch()
    var upstreamRecovery = UpstreamRecovery.healthy
    var gatewayWatchTask: Task<Void, Never>?
    /// What the last look at the gateways went by, when it left nothing to do.
    var settledGatewayHosts: [String: GatewayHostWatch.Reachability]?
    /// Whether an unreachable gateway host was still in use, to log that once.
    var isUnreachableGatewayInUse = false
    /// Logs withheld peered takeovers once; the witness is retried every watch pass.
    var isPeeredGatewayTakeoverWithheld = false
    /// Unconfigured sites retain historical takeover behavior, with a warning.
    var didWarnPeeredWitnessDisabled = false
    /// Whether BGP connects this host to an upstream router, if FRR says.
    let hasUpstreamSession: @Sendable () async -> Bool?
    /// Protection for translated traffic, independent of the site uplink firewall.
    let nat64Firewall: HostFirewall
    var translatorStatus: HostUplinkStatus?
    var translatorTask: Task<Void, Never>?
    /// What the running translator was set up with. Empty when it was removed.
    var translatorLinks: [String] = []
    var isTranslatorWaitingForRoute = false
    /// Keeps VMs away from this host's own services at a routed site (STR-444).
    let uplinkFirewall: HostFirewall
    /// Keeps VMs away from them on the interfaces of the networks' resolvers.
    let resolverFirewall: HostFirewall
    /// Why the last try to load those rules failed, to log that once.
    var resolverFirewallFailure: String?
    /// Says when an operator is moving the host's only card (STR-440).
    let hostUplinkMoves = HostUplinkMoveStore.standard
    /// Absolute paths to iproute2's `ip` and `tc`, plus procps's `sysctl`,
    /// resolved once at agent start. The sandbox netns path invokes them directly
    /// rather than through `/usr/bin/env` like the host-namespace path does: a
    /// service manager's stripped `PATH` must not break namespace attachment on
    /// a host the start-time probe already declared usable. Nil means the host
    /// has no such binary, and networked sandboxes are refused with that reason
    /// instead of failing halfway through wiring one up.
    let ipBinaryPath: String?
    let tcBinaryPath: String?
    let sysctlBinaryPath: String?
    /// Aggregate ingress packet-rate cap on each of a network's link-local
    /// service interfaces (STR-40); 0 disables the policer. Applied to *both*
    /// feet — the metadata one in the network's chassis namespace and the
    /// resolver one in the host's — because since ADR 0008 they are separate
    /// devices and each carries its own traffic. Operator-configurable
    /// (`[resolver] rate_limit_pps`) because the right ceiling depends on how
    /// many guests share a hypervisor.
    let linkLocalServiceRatePPS: Int
    /// Runs the host's CoreDNS, which serves every resolver-enabled network this
    /// host has a NIC on (STR-40). Nil when the host has no usable CoreDNS
    /// binary, in which case the agent also registers `resolverCapable: false`
    /// and the control plane withholds the resolver from every network in the
    /// site — so this being nil while networks still want a resolver is a
    /// mixed-version window, not a steady state.
    let resolverSupervisor: ResolverSupervisor?

    /// Whether this agent may author NB topology (switches, routers, NAT,
    /// teardown), per the control plane's last sync. False on agents sharing a
    /// site NB that another agent (the site's network controller) writes; such
    /// agents only bind their own VMs' ports. Defaults true: an agent that has
    /// never received a sync owns its local NB (the legacy model).
    var topologyAuthority = true
    /// The fencing token of this agent's current tenure as its site's network
    /// controller (STR-378), from the control plane's last authoritative sync.
    /// Nil when the control plane sends none (it predates fencing) or this
    /// agent is not the controller. While set, every topology write runs inside
    /// a write fence for it: see `NetworkServiceLinux+TopologyFence.swift`.
    var topologyEpoch: UInt64?

    /// Replay protection advances as soon as a desired generation is accepted;
    /// observed convergence advances only after every attributed write succeeds.
    /// Keeping both cursors prevents a failed newer pass from admitting an older
    /// reordered payload while still reporting the last known-good generation.
    var networkGenerationLedger = NetworkGenerationLedger()
    /// Highest security-group generation this authority has verified. This is
    /// kept separately from the desired input so a later failed retry can
    /// report the last known-good generation without falsely advancing it.
    var securityGroupGenerations: [UUID: Int64] = [:]
    var lastObservedLoadBalancers: [ObservedLoadBalancerState]?
    /// By load balancer id. See `NetworkServiceLinux+BackendWatch.swift`.
    var loadBalancersWithWaitingBackends: [UUID: WatchedLoadBalancer] = [:]
    var checkedLoadBalancers: [UUID: DesiredLoadBalancer] = [:]
    var backendWatchRevision: UInt64 = 0
    var backendHealthChanged: (@Sendable (Set<String>) async -> Void)?
    var backendWatchTask: Task<Void, Never>?

    #if os(Linux)
    var ovnManager: OVNManager?
    /// Read-only Southbound connection used for Service_Monitor health. The
    /// NB manager cannot read this table even when both databases share one
    /// ovn-central process.
    var ovnSouthboundManager: OVNManager?
    var ovsManager: OVSManager?
    var isConnected = false
    /// The rate limits that could not be set, by service port. Each reconcile
    /// pass tries them again.
    var missingRateLimits: [String: IngressRateLimit] = [:]
    /// The S3 gateway's port, by the resolver ports whose rate limit leaves it out.
    var unlimitedGatewayPorts: [String: Int] = [:]
    /// Made for the first network that asks for private object storage.
    var objectGatewayProxy: ObjectGatewayProxy?
    var connecting: Task<Void, any Error>?
    var disconnecting = false
    var southboundConnecting: Task<Void, any Error>?
    var southboundRetryAfter: ContinuousClock.Instant?
    #endif

    init(
        nbConnection: String? = nil,
        nbTLS: OVNNorthboundTLSConfig? = nil,
        ovsSocketPath: String = "/var/run/openvswitch/db.sock",
        chassisConfig: OVNChassisConfig = OVNChassisConfig(),
        uplink: OVNUplinkConfig? = nil,
        hostUplink: HostUplinkConfig? = nil,
        ipBinaryPath: String? = nil,
        tcBinaryPath: String? = nil,
        sysctlBinaryPath: String? = nil,
        linkLocalServiceRatePPS: Int = NetworkResolverDefaults.rateLimitPPS,
        resolverSupervisor: ResolverSupervisor? = nil,
        hasUpstreamSession: @escaping @Sendable () async -> Bool? = { await FRRHost().hasSession() },
        logger: Logger
    ) {
        self.ovnNBConnection = nbConnection ?? "unix:/var/run/ovn/ovnnb_db.sock"
        self.ovnNBTLS = nbTLS
        self.ovsSocketPath = ovsSocketPath
        self.chassisConfig = chassisConfig
        self.uplinkConfig = uplink
        self.hostUplink = hostUplink
        self.ipBinaryPath = ipBinaryPath
        self.tcBinaryPath = tcBinaryPath
        self.sysctlBinaryPath = sysctlBinaryPath
        self.linkLocalServiceRatePPS = linkLocalServiceRatePPS
        self.resolverSupervisor = resolverSupervisor
        self.hasUpstreamSession = hasUpstreamSession
        self.nat64Firewall = HostFirewall(host: HostFirewallHost(.nat64), logger: logger)
        self.uplinkFirewall = HostFirewall(host: HostFirewallHost(.uplink), logger: logger)
        self.resolverFirewall = HostFirewall(host: HostFirewallHost(.resolver), logger: logger)
        self.logger = logger

        #if os(Linux)
        logger.info("Network service initialized with SwiftOVN support")
        #else
        logger.warning("Network service running in development mode - operations will be mocked")
        #endif
    }

    /// Bridge that OVN's `ovn-controller` binds VM ports onto.
    static let ovnIntegrationBridge = "br-int"

    /// External-id ownership marker stamped on every OVN object the reconciler
    /// creates, so teardown can identify its own objects without relying on name
    /// prefixes (which an operator or another feature might also use).
    static let managedKey = "strato-managed"
    /// The floating IP a router policy belongs to.
    static let floatingIPKey = "strato-floating-ip"
    static let managedValue = "true"
    /// Distinguishes the external/provider logical switch from tenant switches
    /// (both are `Logical_Switch`es), which are torn down on different terms:
    /// see `TenantSwitchIdentity` for the tenant side.
    static let externalRoleKey = "strato-role"
    static let externalRoleValue = "external"
    /// The site's uplink switch. A role of its own, because an agent from before
    /// STR-436 removes any `external` switch it did not plan, and with it the
    /// uplink of every router on it.
    static let uplinkRoleValue = "uplink"
    static let translationRoleValue = "nat64"
    /// OVN port type for the metadata port (STR-49). `localport` is instantiated
    /// on every chassis by `ovn-controller` and never forwarded across geneve
    /// tunnels, which is what lets one address be published on every switch in a
    /// site and still reach the guest's own host.
    static let localPortType = "localport"

    /// Whether an OVN object's external-ids mark it as created by this reconciler.
    static func isManaged(_ externalIDs: [String: String]?) -> Bool {
        externalIDs?[managedKey] == managedValue
    }

    /// A router port has one intended parent. Treat a missing, stale, or
    /// multiply-attached relationship as drift so reconciliation repairs it
    /// before reporting the network generation as observed.
    static func routerPortNeedsReparent(
        portUUID: String,
        desiredRouter: String,
        routers: [(name: String, portUUIDs: Set<String>)]
    ) -> Bool {
        routers.filter { $0.portUUIDs.contains(portUUID) }.map(\.name) != [desiredRouter]
    }

    /// OVN logical switch port name for one NIC of any workload. Sandbox NICs
    /// take the disjoint `sbx-` namespace so the two kinds of port are
    /// distinguishable in OVN and OVS (issue STR-100).
    static func portName(workloadId: String, nicIndex: Int, placement: NICPlacement) -> String {
        OVNNaming.portName(workloadId: workloadId, nicIndex: nicIndex, placement: placement)
    }

    /// Bound on `ovs-vsctl` so a config change can't hang the network actor
    /// forever when `ovs-vswitchd` is down/overloaded (the default waits forever).
    static let ovsCommandTimeoutSeconds = 10

    /// How many times to re-read a freshly attached port's `ofport` before
    /// giving up, and the pause between attempts. Small: `ovs-vsctl` already
    /// waits for `ovs-vswitchd`, so this only covers a narrow assignment window.
    static let ovsBindingReadbackAttempts = 3
    static let ovsBindingReadbackDelay: Duration = .milliseconds(50)

    /// How often to try a service port's rate limit, and the pause in between.
    static let rateLimitAttempts = 3
    static let rateLimitRetryDelay: Duration = .milliseconds(100)

    /// Bound on each `ip`/`tc` invocation in the sandbox namespace path, so a
    /// wedged child cannot park the attach forever. Generous: these are local
    /// netlink operations that answer in milliseconds.
    static let netnsCommandTimeout: Duration = .seconds(15)
}
