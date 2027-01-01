import Foundation
import StratoShared

/// IP address math lives in StratoShared so the control plane's IPAM and the
/// agent share one implementation; the alias keeps existing call sites.
public typealias IPv4Address = StratoShared.IPv4Address

/// How a VM's NIC is realized on this host, as resolved by the platform network
/// service. Hypervisor drivers translate the descriptor into their native
/// configuration (QEMU netdev arguments, Firecracker API calls) and reject
/// kinds their backend cannot realize — Firecracker, for example, only
/// supports `.tap`.
public enum NetworkAttachment: Codable, Sendable, Equatable {
    /// A kernel TAP device (created and bridged by the network service) the
    /// hypervisor should open by name.
    case tap(interface: String)
    /// Hypervisor-internal user-mode (SLIRP) networking; nothing exists on the
    /// host for this attachment.
    case userMode

    /// True for a host TAP device — the only attachment OVN's DHCP responder can
    /// serve (user-mode NICs are addressed by the hypervisor's own SLIRP DHCP).
    public var isTap: Bool {
        if case .tap = self { return true }
        return false
    }
}

/// One NIC of a VM after the network service has realized it on this host:
/// the typed attachment plus the addressing the hypervisor driver and guest
/// provisioning need. This is what drivers consume — they never talk to the
/// network service themselves.
public struct ResolvedNetworkAttachment: Sendable {
    /// Logical network name from the spec.
    public let network: String
    /// How the hypervisor should realize this NIC.
    public let attachment: NetworkAttachment
    public let macAddress: String?
    /// Static IP pushed down by the control plane (or recovered from an
    /// existing port), when one exists.
    public let ipAddress: String?
    public let netmask: String?
    public let gateway: String?
    /// Static IPv6 address on a dual-stack network, with its prefix length
    /// (v6 has no dotted-netmask form) and per-family gateway.
    public let ip6Address: String?
    public let prefixLength6: Int?
    public let gateway6: String?
    public let mtu: Int?
    /// When true, this NIC's L3 config is delivered by the network's DHCP
    /// responder (OVN), so guest provisioning omits static addressing and lets
    /// the guest DHCP instead.
    public let dhcpEnabled: Bool
    /// DNS resolvers for this NIC. Delivered over DHCP when `dhcpEnabled`;
    /// otherwise written into the static guest config as `nameservers`.
    ///
    /// With `resolverEnabled` these are *not* what the guest is told — it is
    /// pointed at `NetworkResolverEndpoint` instead, and these become that
    /// resolver's upstream forwarders (STR-40). Both readings live on one field
    /// because the value is the same list either way; only its consumer moves.
    public let dnsServers: [String]
    /// DNS search domain for this NIC. Delivered over DHCP (`domain_name` /
    /// `domain_search`) when `dhcpEnabled`; otherwise written into the static
    /// guest config as the `nameservers` `search` list.
    public let domainName: String?
    /// Whether this NIC's network publishes the instance metadata service, and
    /// therefore whether the guest needs a route to
    /// `InstanceMetadataEndpoint`'s addresses (STR-53). True only for a NIC
    /// realized as a real TAP: under user-mode (SLIRP) networking there is no
    /// OVN `localport` terminating those addresses, so a route to them would
    /// lead nowhere.
    public let metadataEnabled: Bool
    /// This NIC's network's own resolver addresses, v4 first, or empty when the
    /// network has no resolver (STR-40). What the guest is pointed at, and what
    /// it is given a route to. Emptied for a NIC realized as anything but a real
    /// TAP, for `metadataEnabled`'s reason: under user-mode (SLIRP) there is no
    /// `localport` terminating the address, and a guest told to resolve through
    /// it would have no working DNS at all — strictly worse than the missing
    /// metadata route, which is why the fallback hands it `dnsServers` instead.
    public let resolverAddresses: [String]
    /// Whether this NIC's network leads outside. Nil from a control plane that
    /// predates the field. See `CloudInitProvisioner.defaultRouteRanks`.
    public let externalAccess: Bool?
    /// The project's other subnets that only this NIC's router reaches, as
    /// CIDRs. Empty unless another NIC of the VM leads outside.
    public let routedSubnets: [String]

    public init(
        network: String,
        attachment: NetworkAttachment,
        macAddress: String? = nil,
        ipAddress: String? = nil,
        netmask: String? = nil,
        gateway: String? = nil,
        ip6Address: String? = nil,
        prefixLength6: Int? = nil,
        gateway6: String? = nil,
        mtu: Int? = nil,
        dhcpEnabled: Bool = false,
        dnsServers: [String] = [],
        domainName: String? = nil,
        metadataEnabled: Bool = false,
        resolverAddresses: [String] = [],
        externalAccess: Bool? = nil,
        routedSubnets: [String] = []
    ) {
        self.network = network
        self.attachment = attachment
        self.macAddress = macAddress
        self.ipAddress = ipAddress
        self.netmask = netmask
        self.gateway = gateway
        self.ip6Address = ip6Address
        self.prefixLength6 = prefixLength6
        self.gateway6 = gateway6
        self.mtu = mtu
        self.dhcpEnabled = dhcpEnabled
        self.dnsServers = dnsServers
        self.domainName = domainName
        self.metadataEnabled = metadataEnabled
        self.resolverAddresses = resolverAddresses
        self.externalAccess = externalAccess
        self.routedSubnets = routedSubnets
    }
}

/// Derives the network CIDR (e.g. "192.168.1.0/24") from an interface's IP
/// and dotted-quad netmask. Nil when either part is missing or unparsable.
public func subnetCIDR(ipAddress: String?, netmask: String?) -> String? {
    guard let ipAddress, let netmask,
        let ip = IPv4Address(ipAddress),
        let mask = IPv4Address(netmask),
        let prefix = mask.prefixLength
    else {
        return nil
    }
    let network = IPv4Address(raw: ip.raw & mask.raw)
    return "\(network)/\(prefix)"
}

/// Derives the IPv6 network CIDR (e.g. "fd12:3456:789a::/64") from an
/// interface's address and prefix length. Nil when either part is missing or
/// unparsable.
public func subnet6CIDR(ip6Address: String?, prefixLength: Int?) -> String? {
    guard let ip6Address, let prefixLength,
        let address = IPv6Address(ip6Address), (0...128).contains(prefixLength)
    else {
        return nil
    }
    return IPv6CIDR(base: address, prefix: prefixLength).description
}
