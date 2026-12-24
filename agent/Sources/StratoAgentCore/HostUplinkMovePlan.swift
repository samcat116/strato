import Crypto
import Foundation
import StratoShared

/// What a network device carries for the host. The device that takes over must
/// end up with exactly this (STR-440).
public struct HostAddressing: Sendable, Equatable, Codable {
    public struct Route: Sendable, Hashable, Codable, CustomStringConvertible {
        public let destination: String
        public let gateway: String?
        public let table: String

        public init(destination: String, gateway: String? = nil, table: String = "main") {
            self.destination = destination
            self.gateway = gateway
            self.table = table
        }

        public var description: String {
            destination + (gateway.map { " via \($0)" } ?? "") + (table == "main" ? "" : " table \(table)")
        }
    }

    /// With their prefix lengths. Without link-local addresses, which every
    /// device has, and temporary ones, which change by themselves.
    public var addresses: Set<String>
    public var routes: Set<Route>
    public var dnsServers: Set<String>

    public init(addresses: Set<String> = [], routes: Set<Route> = [], dnsServers: Set<String> = []) {
        self.addresses = addresses
        self.routes = routes
        self.dnsServers = dnsServers
    }

    public var gateways: Set<String> { Set(routes.filter { $0.destination == "default" }.compactMap(\.gateway)) }

    /// What `current` lacks, in words. Nil when it has everything.
    public func missing(from current: HostAddressing) -> String? {
        let parts = [
            ("address", addresses.subtracting(current.addresses).sorted()),
            ("route", routes.subtracting(current.routes).map(\.description).sorted()),
            ("DNS server", dnsServers.subtracting(current.dnsServers).sorted()),
        ]
        let missing = parts.filter { !$0.1.isEmpty }.map { "\($0.0) \($0.1.joined(separator: ", "))" }
        return missing.isEmpty ? nil : missing.joined(separator: "; ")
    }
}

/// A network device as systemd-networkd and the kernel report it.
public struct NetworkdLink: Sendable, Equatable {
    public var name: String
    public var hardwareAddress: String
    public var mtu: Int
    /// Ethernet, and not a bond, bridge, VLAN or another virtual device.
    public var isPhysicalCard: Bool
    /// `configured` once networkd has finished with the device.
    public var state: String
    public var networkFile: String?
    public var dropIns: [String]
    public var addressing: HostAddressing
    /// Addresses and routes that something other than networkd added. They would
    /// not come back on another device.
    public var foreign: [String]
    /// The identifier that networkd derives from the device's name and sends to
    /// DHCP servers, which would otherwise hand out another address.
    public var dhcpIdentity: UInt32?
    public var dhcp6Identity: UInt32?

    public init(
        name: String, hardwareAddress: String, mtu: Int = 1500, isPhysicalCard: Bool = true,
        state: String = "configured", networkFile: String? = nil, dropIns: [String] = [],
        addressing: HostAddressing = .init(), foreign: [String] = [], dhcpIdentity: UInt32? = nil,
        dhcp6Identity: UInt32? = nil
    ) {
        self.name = name
        self.hardwareAddress = hardwareAddress
        self.mtu = mtu
        self.isPhysicalCard = isPhysicalCard
        self.state = state
        self.networkFile = networkFile
        self.dropIns = dropIns
        self.addressing = addressing
        self.foreign = foreign
        self.dhcpIdentity = dhcpIdentity
        self.dhcp6Identity = dhcp6Identity
    }
}

/// Everything about the host that decides whether, and how, its card can move.
public struct HostUplinkMoveObservation: Sendable, Equatable {
    public struct Bridge: Sendable, Equatable {
        public var hasController: Bool
        public var isFailSecure: Bool
        public var hardwareAddress: String?
        /// OVS interface types by port name, without the bridge's own port.
        public var ports: [String: String]
        public var addresses: [String]

        public init(
            hasController: Bool = false, isFailSecure: Bool = false, hardwareAddress: String? = nil,
            ports: [String: String] = [:], addresses: [String] = []
        ) {
            self.hasController = hasController
            self.isFailSecure = isFailSecure
            self.hardwareAddress = hardwareAddress
            self.ports = ports
            self.addresses = addresses
        }
    }

    public var card: NetworkdLink
    /// The text of `card.networkFile`, followed by its drop-ins, in the order in
    /// which networkd reads them.
    public var configuration: [String]
    /// The bridge that the card would go to. Nil when it does not exist yet.
    public var bridge: Bridge?
    /// The Open vSwitch bridge that has the card now.
    public var currentBridge: String?
    /// Devices stacked on the card, such as a VLAN.
    public var cardUsers: [String]
    /// The names of all `.network` files that networkd reads.
    public var networkFiles: Set<String>
    public var switchStartsAtBoot: Bool
    /// The text of `systemd-networkd-wait-online.service`, followed by its drop-ins.
    /// Netplan writes one that names the cards to wait for at boot.
    public var waitOnlineUnit: [String]

    public init(
        card: NetworkdLink, configuration: [String], bridge: Bridge? = nil, currentBridge: String? = nil,
        cardUsers: [String] = [], networkFiles: Set<String> = [], switchStartsAtBoot: Bool = true,
        waitOnlineUnit: [String] = []
    ) {
        self.card = card
        self.configuration = configuration
        self.bridge = bridge
        self.currentBridge = currentBridge
        self.cardUsers = cardUsers
        self.networkFiles = networkFiles
        self.switchStartsAtBoot = switchStartsAtBoot
        self.waitOnlineUnit = waitOnlineUnit
    }
}

public struct HostUplinkMoveRefusal: Error, Equatable, LocalizedError {
    public let reasons: [String]
    public var errorDescription: String? { reasons.joined(separator: "\n") }
}

/// How a host's only network card moves onto the uplink bridge, together with the
/// host's addresses (STR-440).
///
/// The bridge gets a copy of the card's systemd-networkd configuration, under the
/// card's MAC address and DHCP identity, so DHCP servers and routers see the same
/// host as before. The copy lives in files of its own that networkd reads before
/// all others. Nothing the operator wrote is changed, whether by hand or through
/// Netplan, and deleting the two files brings it back.
public struct HostUplinkMovePlan: Sendable, Equatable {
    public struct File: Sendable, Equatable {
        public let path: String
        public let contents: String
    }

    public static let directory = "/etc/systemd/network"
    /// On the bridge and the port, in OVS. The value is the ID of the move.
    public static let moveKey = "strato-uplink-move"
    private static let filePrefix = "05-strato-uplink-"

    /// Sorts after Netplan's `10-netplan.conf`.
    private static let waitOnlinePath =
        "/etc/systemd/system/systemd-networkd-wait-online.service.d/90-strato-uplink.conf"

    /// Every file that a move can write.
    public static func filePaths(card: String, bridge: String) -> [String] {
        [filePath(for: bridge), filePath(for: card), waitOnlinePath]
    }

    static func filePath(for device: String) -> String { "\(directory)/\(filePrefix)\(device).network" }

    public let card: String
    public let bridge: String
    public let hardwareAddress: String
    public let mtu: Int
    public let files: [File]
    public let addressing: HostAddressing
    public let createsBridge: Bool
    public let previousHardwareAddress: String?
    /// Of the configuration that the bridge gets a copy of.
    public let sourceDigest: String

    public init(_ host: HostUplinkMoveObservation, bridge: String) throws(HostUplinkMoveRefusal) {
        let reasons = Self.reasonsAgainst(host, bridge: bridge)
        guard reasons.isEmpty else { throw HostUplinkMoveRefusal(reasons: reasons) }
        card = host.card.name
        self.bridge = bridge
        hardwareAddress = host.card.hardwareAddress
        mtu = host.card.mtu
        addressing = host.card.addressing
        createsBridge = host.bridge == nil
        previousHardwareAddress = host.bridge?.hardwareAddress
        sourceDigest = Self.digest(of: host.configuration)
        files = [
            File(path: Self.filePath(for: bridge), contents: Self.bridgeFile(host, bridge: bridge)),
            File(path: Self.filePath(for: host.card.name), contents: Self.cardFile(host, bridge: bridge)),
            Self.waitOnlineFile(host, bridge: bridge).map { File(path: Self.waitOnlinePath, contents: $0) },
        ].compactMap { $0 }
    }

    public static func digest(of configuration: [String]) -> String {
        SHA256.hash(data: Data(configuration.joined(separator: "\n").utf8))
            .map { String(format: "%02x", $0) }.joined()
    }

    /// The `ovs-vsctl` arguments that attach the card, as one transaction.
    public func attachArguments(moveID: String) -> [String] {
        [
            "--may-exist", "add-br", bridge,
            "--", "set", "bridge", bridge, "other-config:hwaddr=\"\(hardwareAddress)\"",
            "external_ids:\(Self.moveKey)=\(moveID)",
            "--", "set", "interface", bridge, "mtu_request=\(mtu)",
            "--", "add-port", bridge, card,
            "--", "set", "port", card, "external_ids:\(Self.moveKey)=\(moveID)",
        ]
    }

    // MARK: - Files

    private static func header(_ card: String, _ bridge: String) -> String {
        """
        # Written by "strato-agent host-uplink move", which moved this host's
        # addresses from \(card) to the Open vSwitch bridge \(bridge). Don't edit it.
        # "strato-agent host-uplink undo" moves them back.

        """
    }

    private static func bridgeFile(_ host: HostUplinkMoveObservation, bridge: String) -> String {
        var text = header(host.card.name, bridge)
        let sources = [host.card.networkFile].compactMap { $0 } + host.card.dropIns
        text += "# Copied from \(sources.joined(separator: ", "))\n"
        text += "[Match]\nName=\(bridge)\n"
        for source in host.configuration {
            for section in NetworkdFile(source).sections where !["Match", "SR-IOV"].contains(section.name) {
                // Open vSwitch gives the bridge the card's address.
                let lines = section.lines.filter { section.name != "Link" || NetworkdFile.key(of: $0) != "MACAddress" }
                text += "\n[\(section.name)]\n" + lines.map { $0 + "\n" }.joined()
            }
        }
        // Later assignments win. These are the values in use already.
        if let identity = host.card.dhcpIdentity { text += "\n[DHCPv4]\nIAID=\(identity)\n" }
        if let identity = host.card.dhcp6Identity { text += "\n[DHCPv6]\nIAID=\(identity)\n" }
        return text
    }

    private static func cardFile(_ host: HostUplinkMoveObservation, bridge: String) -> String {
        let sources = host.configuration.map(NetworkdFile.init)
        var text = header(host.card.name, bridge)
        text += "[Match]\nName=\(host.card.name)\n\n[Link]\nRequiredForOnline=no\nMTUBytes=\(host.card.mtu)\n"
        if let address = sources.flatMap({ $0.values(of: "MACAddress", in: "Link") }).last(where: { !$0.isEmpty }) {
            text += "MACAddress=\(address)\n"
        }
        text += "\n[Network]\nDHCP=no\nIPv6AcceptRA=no\nLinkLocalAddressing=no\nLLMNR=no\nMulticastDNS=no\n"
        for section in sources.flatMap(\.sections) where section.name == "SR-IOV" {
            text += "\n[SR-IOV]\n" + section.lines.map { $0 + "\n" }.joined()
        }
        return text
    }

    /// Without it, the host would wait two minutes at boot for the card to get an
    /// address, and start the agent only then. Nil when nothing names the card.
    private static func waitOnlineFile(_ host: HostUplinkMoveObservation, bridge: String) -> String? {
        let card = host.card.name
        var commands: [String] = []
        for command in host.waitOnlineUnit.map(NetworkdFile.init).flatMap({ $0.values(of: "ExecStart", in: "Service") })
        {
            // An empty one drops all that came before it.
            if command.isEmpty { commands = [] } else { commands.append(command) }
        }
        let renamed = commands.map { command in
            command.split(separator: " ", omittingEmptySubsequences: false).map { word in
                // A device can come with the state to wait for, as in `ens18:degraded`.
                for prefix in ["", "--interface="] where word == prefix + card || word.hasPrefix("\(prefix)\(card):") {
                    return prefix + bridge + word.dropFirst(prefix.count + card.count)
                }
                return String(word)
            }.joined(separator: " ")
        }
        guard renamed != commands else { return nil }
        return header(card, bridge) + "[Service]\nExecStart=\n" + renamed.map { "ExecStart=\($0)\n" }.joined()
    }

    // MARK: - Refusals

    /// `[Network]` settings that put the card into, or under, another device.
    private static let stackingKeys = [
        "BatmanAdvanced", "Bond", "Bridge", "HSR", "IPoIB", "IPVLAN", "IPVTAP", "MACsec", "MACVLAN", "MACVTAP",
        "Tunnel", "VLAN", "VRF", "VXLAN", "Xfrm",
    ]

    private static func reasonsAgainst(_ host: HostUplinkMoveObservation, bridge name: String) -> [String] {
        let card = host.card
        if let current = host.currentBridge {
            return ["\(card.name) is already on the Open vSwitch bridge \(current)."]
        }
        guard card.isPhysicalCard, card.name != name else {
            return ["\(card.name) is not a physical network card. Only a plain Ethernet card can be moved."]
        }
        guard card.networkFile != nil, card.state != "unmanaged" else {
            return [
                "systemd-networkd doesn't manage \(card.name). Hosts that use NetworkManager, ifupdown or another "
                    + "network manager are not supported."
            ]
        }
        var reasons: [String] = []
        if card.state != "configured" {
            reasons.append("systemd-networkd has not finished setting up \(card.name) (state: \(card.state)).")
        }
        if card.addressing.addresses.isEmpty {
            reasons.append(
                "\(card.name) has no address, so there is nothing to move. Set it as interface in the agent's "
                    + "[host_uplink] section, and the agent attaches it.")
        }
        if !card.foreign.isEmpty {
            reasons.append(
                "Something other than systemd-networkd added \(card.foreign.joined(separator: ", ")) to \(card.name). "
                    + "It would be lost. Add it to the host's network configuration first.")
        }
        if !host.cardUsers.isEmpty {
            reasons.append("\(card.name) is in use by \(host.cardUsers.joined(separator: ", ")).")
        }
        let files = host.configuration.map(NetworkdFile.init)
        let stacking = stackingKeys.filter { key in files.contains { !$0.values(of: key, in: "Network").isEmpty } }
        if !stacking.isEmpty {
            reasons.append(
                "The configuration of \(card.name) uses \(stacking.joined(separator: ", ")), which can't be moved.")
        }
        let own = Set([name, card.name].map { "\(filePrefix)\($0).network" })
        if let first = own.min(), let earlier = host.networkFiles.subtracting(own).filter({ $0 < first }).min() {
            reasons.append(
                "networkd reads \(earlier) before the files of this command, so it could override them. Rename it to "
                    + "sort after \(filePrefix).")
        }
        if !host.networkFiles.isDisjoint(with: own) {
            reasons.append("Files from an earlier move are still in \(directory). Run strato-agent host-uplink undo.")
        }
        if !host.switchStartsAtBoot {
            reasons.append(
                "Open vSwitch does not start at boot, so the host would have no network after a reboot. Run "
                    + "systemctl enable openvswitch-switch first.")
        }
        if let bridge = host.bridge {
            let cards = bridge.ports.filter { !["patch", "internal"].contains($0.value) }.keys.sorted()
            if !cards.isEmpty { reasons.append("The bridge \(name) already has \(cards.joined(separator: ", ")).") }
            if !bridge.addresses.isEmpty {
                reasons.append("The bridge \(name) already has \(bridge.addresses.sorted().joined(separator: ", ")).")
            }
            if bridge.hasController || bridge.isFailSecure {
                reasons.append(
                    "An OpenFlow controller manages the bridge \(name), or it is set to drop traffic without one "
                        + "(fail_mode secure). It would not pass the host's traffic.")
            }
        }
        return reasons
    }
}

/// A systemd-networkd configuration file, split into sections. Sections can
/// repeat, and their order matters.
struct NetworkdFile {
    struct Section: Equatable {
        let name: String
        var lines: [String]
    }

    private(set) var sections: [Section] = []

    init(_ text: String) {
        for line in text.split(separator: "\n").map({ $0.trimmingCharacters(in: .whitespaces) }) {
            if line.isEmpty || line.hasPrefix("#") || line.hasPrefix(";") { continue }
            if line.hasPrefix("["), line.hasSuffix("]") {
                sections.append(Section(name: String(line.dropFirst().dropLast()), lines: []))
            } else if !sections.isEmpty {
                sections[sections.count - 1].lines.append(line)
            }
        }
    }

    static func key(of line: String) -> String {
        line.prefix { $0 != "=" }.trimmingCharacters(in: .whitespaces)
    }

    func values(of key: String, in section: String) -> [String] {
        sections.filter { $0.name == section }.flatMap(\.lines).filter { Self.key(of: $0) == key }
            .map { $0.drop { $0 != "=" }.dropFirst().trimmingCharacters(in: .whitespaces) }
    }
}
