import Foundation
import SwiftProtobuf

/// One network port of a card in a hypervisor host, for operators to look at.
/// Scheduling and reconciliation don't read it.
public typealias HostNetworkPort = Strato_Agent_V1_HostNetworkPort
extension Strato_Agent_V1_HostNetworkPort: Codable {
    public init(name: String, linkUp: Bool) {
        self.init()
        self.name = name
        self.linkUp = linkUp
        carriesVmUplink = false
        carriesTunnels = false
        carriesDefaultRoute = false
    }

    private enum CodingKeys: String, CodingKey {
        case name, linkUp, speedMbps, connector, macAddress, mtu, driver, cardAddress, cardModel, attachedTo, addresses
        case carriesVmUplink, carriesTunnels, carriesDefaultRoute
        case receivedBitsPerSecond, sentBitsPerSecond, errorCount
    }

    public init(from decoder: any Swift.Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            name: try container.decode(String.self, forKey: .name),
            linkUp: try container.decode(Bool.self, forKey: .linkUp))
        optionalSpeedMbps = try container.decodeIfPresent(Int64.self, forKey: .speedMbps)
        optionalConnector = try container.decodeIfPresent(String.self, forKey: .connector)
        optionalMacAddress = try container.decodeIfPresent(String.self, forKey: .macAddress)
        optionalMtu = try container.decodeIfPresent(Int64.self, forKey: .mtu)
        optionalDriver = try container.decodeIfPresent(String.self, forKey: .driver)
        optionalCardAddress = try container.decodeIfPresent(String.self, forKey: .cardAddress)
        optionalCardModel = try container.decodeIfPresent(String.self, forKey: .cardModel)
        optionalAttachedTo = try container.decodeIfPresent(String.self, forKey: .attachedTo)
        if let values = try container.decodeIfPresent([String].self, forKey: .addresses) { addresses.values = values }
        carriesVmUplink = try container.decode(Bool.self, forKey: .carriesVmUplink)
        carriesTunnels = try container.decode(Bool.self, forKey: .carriesTunnels)
        carriesDefaultRoute = try container.decode(Bool.self, forKey: .carriesDefaultRoute)
        optionalReceivedBitsPerSecond = try container.decodeIfPresent(Int64.self, forKey: .receivedBitsPerSecond)
        optionalSentBitsPerSecond = try container.decodeIfPresent(Int64.self, forKey: .sentBitsPerSecond)
        optionalErrorCount = try container.decodeIfPresent(Int64.self, forKey: .errorCount)
    }

    public func encode(to encoder: any Swift.Encoder) throws {
        try validateProtocol()
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(name, forKey: .name)
        try container.encode(linkUp, forKey: .linkUp)
        try container.encodeIfPresent(optionalSpeedMbps, forKey: .speedMbps)
        try container.encodeIfPresent(optionalConnector, forKey: .connector)
        try container.encodeIfPresent(optionalMacAddress, forKey: .macAddress)
        try container.encodeIfPresent(optionalMtu, forKey: .mtu)
        try container.encodeIfPresent(optionalDriver, forKey: .driver)
        try container.encodeIfPresent(optionalCardAddress, forKey: .cardAddress)
        try container.encodeIfPresent(optionalCardModel, forKey: .cardModel)
        try container.encodeIfPresent(optionalAttachedTo, forKey: .attachedTo)
        try container.encodeIfPresent(hasAddresses ? addresses.values : nil, forKey: .addresses)
        try container.encode(carriesVmUplink, forKey: .carriesVmUplink)
        try container.encode(carriesTunnels, forKey: .carriesTunnels)
        try container.encode(carriesDefaultRoute, forKey: .carriesDefaultRoute)
        try container.encodeIfPresent(optionalReceivedBitsPerSecond, forKey: .receivedBitsPerSecond)
        try container.encodeIfPresent(optionalSentBitsPerSecond, forKey: .sentBitsPerSecond)
        try container.encodeIfPresent(optionalErrorCount, forKey: .errorCount)
    }
}
