import Foundation

public typealias SiteUplinkType = Strato_Agent_V1_SiteUplinkType

/// How the receiving agent's site reaches the outside network (STR-433, ADR
/// 0017). Gateway candidates and the NAT64 prefix are shared. Whether to run
/// the translator depends on the host. A message without one means a site that nobody has set a type for,
/// which takes its uplink from the agents' own configuration.
public typealias DesiredSiteUplink = Strato_Agent_V1_DesiredSiteUplink
extension Strato_Agent_V1_DesiredSiteUplink {

    public init(
        type: SiteUplinkType,
        gatewayCIDR: String,
        gatewayCIDR6: String? = nil,
        asNumber: UInt32? = nil,
        addressPools: [String],
        gatewayHosts: [SiteUplinkGatewayHost],
        hosts: [SiteUplinkHost] = [],
        sharedAddress: String? = nil,
        sharedAddress6: String? = nil,
        peerSecret: String? = nil,
        announcedNetworks: [SiteUplinkAnnouncedNetwork] = []
    ) {
        self.init()
        self.uplinkType = type
        self.gatewayCidr = gatewayCIDR
        self.optionalGatewayCidr6 = gatewayCIDR6
        self.optionalAsNumber = asNumber
        self.addressPools.values = addressPools
        self.gatewayHosts.values = gatewayHosts
        self.hosts.values = hosts
        self.optionalSharedAddress = sharedAddress
        self.optionalSharedAddress6 = sharedAddress6
        self.optionalPeerSecret = peerSecret
        self.announcedNetworks.values = announcedNetworks
    }

    /// What OVN calls the gateway hosts, as far as it is known.
    public var gatewayChassisNames: Set<String> {
        let ids = Set(gatewayHosts.values.map(\.agentID))
        return Set(hosts.values.filter { ids.contains($0.agentID) }.compactMap(\.optionalChassisName))
    }

}

/// A host of the site.
public typealias SiteUplinkHost = Strato_Agent_V1_SiteUplinkHost
extension Strato_Agent_V1_SiteUplinkHost {

    public init(
        agentId: UUID, name: String, chassisName: String?, address: String? = nil, isRouteReflector: Bool? = nil
    ) {
        self.init()
        self.agentID = agentId.uuidString
        self.name = name
        self.optionalChassisName = chassisName
        self.optionalAddress = address
        self.optionalIsRouteReflector = isRouteReflector
    }

}

/// A host that can carry a project's outbound traffic.
public typealias SiteUplinkGatewayHost = Strato_Agent_V1_SiteUplinkGatewayHost
extension Strato_Agent_V1_SiteUplinkGatewayHost {

    public init(agentId: UUID, name: String) {
        self.init()
        self.agentID = agentId.uuidString
        self.name = name
    }

}

public typealias NetworkAnnouncementType = Strato_Agent_V1_NetworkAnnouncementType

/// A project network whose private subnets the site announces (STR-448).
public typealias SiteUplinkAnnouncedNetwork = Strato_Agent_V1_SiteUplinkAnnouncedNetwork
extension Strato_Agent_V1_SiteUplinkAnnouncedNetwork {

    public init(
        networkId: UUID, type: NetworkAnnouncementType, routeTable: UInt32, subnet: String?, nextHop: String,
        subnet6: String? = nil, nextHop6: String? = nil
    ) {
        self.init()
        self.networkID = networkId.uuidString
        self.announcementType = type
        self.routeTable = routeTable
        self.subnet = subnet ?? ""
        self.nextHop = nextHop
        self.optionalSubnet6 = subnet6
        self.optionalNextHop6 = nextHop6
    }

}
