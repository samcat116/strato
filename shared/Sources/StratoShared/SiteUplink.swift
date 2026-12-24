import Foundation

public typealias SiteUplinkType = Strato_Agent_V1_SiteUplinkType

/// How the receiving agent's site reaches the outside network (STR-433, ADR
/// 0017): what its hosts must agree on. Every agent of the site gets the same
/// value. A message without one means a site that nobody has set a type for,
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
        hosts: [SiteUplinkHost] = []
    ) {
        self.init()
        self.uplinkType = type
        self.gatewayCidr = gatewayCIDR
        self.optionalGatewayCidr6 = gatewayCIDR6
        self.optionalAsNumber = asNumber
        self.addressPools.values = addressPools
        self.gatewayHosts.values = gatewayHosts
        self.hosts.values = hosts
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

    public init(agentId: UUID, name: String, chassisName: String?) {
        self.init()
        self.agentID = agentId.uuidString
        self.name = name
        self.optionalChassisName = chassisName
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
