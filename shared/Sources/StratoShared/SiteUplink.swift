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
        gatewayHosts: [SiteUplinkGatewayHost]
    ) {
        self.init()
        self.uplinkType = type
        self.gatewayCidr = gatewayCIDR
        self.optionalGatewayCidr6 = gatewayCIDR6
        self.optionalAsNumber = asNumber
        self.addressPools.values = addressPools
        self.gatewayHosts.values = gatewayHosts
    }

}

/// A host that may carry a project's outbound traffic.
public typealias SiteUplinkGatewayHost = Strato_Agent_V1_SiteUplinkGatewayHost
extension Strato_Agent_V1_SiteUplinkGatewayHost {

    public init(agentId: UUID, name: String) {
        self.init()
        self.agentID = agentId.uuidString
        self.name = name
    }

}
