import StratoShared

/// The OVN router through which one host of a routed site announces the outside
/// addresses that live on it (STR-443, ADR 0017).
///
/// It is tied to the host and has a port on the uplink switch. It has no address
/// and carries no traffic. It only makes `ovn-controller` on that host write the
/// addresses to `routeTable`, from which FRR announces them.
///
/// The table is all that FRR knows about. Something other than these routers can
/// fill it, which very large sites will need: OVN stores a row per host for
/// every address.
public struct AdvertiserRouter: Equatable, Sendable {
    /// The host's name in OVN: `external_ids:system-id` in its Open vSwitch.
    public let chassis: String

    public var name: String { "adv-\(chassis)" }
    public var portName: String { "lrp-adv-\(chassis)" }
    public var switchPortName: String { "lsp-adv-\(chassis)-router" }
    /// Derived from the name, so that it stays the same. `02:04:` keeps it apart
    /// from the other addresses Strato derives (see `OVNNaming`).
    public var mac: String {
        let hash = UInt32(truncatingIfNeeded: FNV1a.hash64(chassis))
        return "02:04:"
            + stride(from: 24, through: 0, by: -8).map { shift in
                let byte = String((hash >> UInt32(shift)) & 0xff, radix: 16)
                return byte.count == 1 ? "0\(byte)" : byte
            }.joined(separator: ":")
    }

    public init(chassis: String) {
        self.chassis = chassis
    }

    /// The kernel table with the addresses that live on this host.
    public static let routeTable = 4200

    /// The first OVN release with `dynamic-routing-vrf-id`. An older one ignores
    /// the option and writes the routes to some other table.
    public static let minimumOVN = OVNVersion(major: 26, minor: 3)

    public var options: [String: String] {
        [
            // Without a host to live on, OVN installs no routes for a router.
            "chassis": chassis,
            "dynamic-routing": "true",
            // Floating IPs, the addresses that project routers translate to, and
            // the addresses of load balancers. OVN reads them from the other
            // routers on the switch. It adds load balancers' addresses inside a
            // project too, which FRR's filter doesn't let out.
            "dynamic-routing-redistribute": "lb,nat",
            // Only what lives on this host.
            "dynamic-routing-redistribute-local-only": "true",
            // Routes that FRR learned are the kernel's, not OVN's.
            "dynamic-routing-no-learning": "true",
            "dynamic-routing-vrf-id": String(Self.routeTable),
        ]
    }

    /// The routers a site needs: one for each host, and none at a LAN site,
    /// where OVN answers for the addresses itself.
    public static func desired(site: DesiredSiteUplink?, chassis: [String]) -> [AdvertiserRouter] {
        isNeeded(at: site) ? Set(chassis).sorted().map(AdvertiserRouter.init) : []
    }

    public static func isNeeded(at site: DesiredSiteUplink?) -> Bool {
        site?.uplinkType == .bgp || site?.uplinkType == .peered
    }

    /// A value that differs when any of the ports is another one.
    public static func fingerprint(ofPorts uuids: [String]) -> String {
        String(FNV1a.hash64(uuids.sorted().joined(separator: " ")), radix: 16)
    }
}

/// An OVN release, as far as Strato has to tell them apart.
public struct OVNVersion: Sendable, Comparable, CustomStringConvertible {
    public let major: Int
    public let minor: Int

    public init(major: Int, minor: Int) {
        self.major = major
        self.minor = minor
    }

    /// Reads the version at the start of `text`, like `26.03.0-21.9.0-88.0-81.10`.
    public init?(_ text: String) {
        let parts = text.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count >= 2, let major = Int(parts[0]), let minor = Int(parts[1].prefix(while: \.isNumber)) else {
            return nil
        }
        self.init(major: major, minor: minor)
    }

    public static func < (lhs: Self, rhs: Self) -> Bool { (lhs.major, lhs.minor) < (rhs.major, rhs.minor) }
    public var description: String { "\(major).\(minor < 10 ? "0" : "")\(minor)" }
}
