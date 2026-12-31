import Foundation
import StratoShared

/// How this host has to connect to its site's outside network (STR-434).
public struct HostUplinkTarget: Sendable, Equatable {
    /// Nil on a host whose configuration names none: it keeps the bridge that
    /// `physnet` is already mapped to, and otherwise gets the default one.
    public let bridge: String?
    public let physnet: String
    /// The card the agent attaches. Nil when the operator does that, and at a
    /// routed site, which has none.
    public let interface: String?
    /// Set at a routed site.
    public let routed: RoutedHostUplink?

    public init(bridge: String?, physnet: String, interface: String?, routed: RoutedHostUplink? = nil) {
        self.bridge = bridge
        self.physnet = physnet
        self.interface = routed == nil ? interface : nil
        self.routed = routed
    }

    /// Nil when nothing asks for an uplink on this host.
    public init?(
        site: DesiredSiteUplink?, configured: OVNUplinkConfig?, host: HostUplinkConfig?,
        chassis: OVNChassisConfig = .init()
    ) throws {
        var routed: RoutedHostUplink?
        if let site {
            switch site.uplinkType {
            case .lan: break
            case .bgp, .peered:
                switch host?.path ?? .kernel {
                case .kernel: routed = try RoutedHostUplink(site: site, host: host, chassis: chassis)
                }
            default: throw SiteUplinkError.unsupportedType(site.uplinkType)
            }
        }
        guard site != nil || configured != nil || host?.interface != nil else { return nil }
        self.init(
            bridge: host?.bridge ?? configured?.bridge,
            physnet: host?.physnet ?? configured?.physnet ?? OVNUplinkConfig.defaultPhysnet,
            interface: host?.interface, routed: routed)
    }
}

/// Whether this host is connected to its site's outside network (STR-434).
public enum HostUplinkStatus: Sendable, Equatable {
    /// Nothing asks for an uplink here, or no sync has said so yet.
    case notNeeded
    case ready
    case failed(String)
}

/// What the host has now, as far as its uplink is concerned.
public struct HostUplinkState: Sendable, Equatable {
    public struct Bridge: Sendable, Equatable {
        public let name: String
        public let externalIDs: [String: String]
        public let otherConfig: [String: String]
        public internal(set) var ports: [Port]

        public init(
            name: String, externalIDs: [String: String] = [:], otherConfig: [String: String] = [:], ports: [Port] = []
        ) {
            self.name = name
            self.externalIDs = externalIDs
            self.otherConfig = otherConfig
            self.ports = ports
        }
    }

    public struct Port: Sendable, Equatable {
        public let name: String
        public let externalIDs: [String: String]
        public let interfaces: [Interface]

        public init(name: String, externalIDs: [String: String] = [:], interfaces: [Interface]) {
            self.name = name
            self.externalIDs = externalIDs
            self.interfaces = interfaces
        }
    }

    public struct Interface: Sendable, Equatable {
        public let name: String
        /// The OVS type. Empty for a device of the host, such as a card.
        public let type: String
        /// Why Open vSwitch could not open the device.
        public let error: String?
        /// Nil when Open vSwitch doesn't say.
        public let isLinkUp: Bool?

        public init(name: String, type: String = "", error: String? = nil, isLinkUp: Bool? = nil) {
            self.name = name
            self.type = type
            self.error = error
            self.isLinkUp = isLinkUp
        }
    }

    /// A network device as the kernel has it.
    public struct Device: Sendable, Equatable {
        public let isUp: Bool
        public let isLoopback: Bool
        /// Without link-local ones, which every IPv6 device has.
        public internal(set) var addresses: [String]
        /// The destinations routed through the device, again without link-local.
        public internal(set) var routes: [String]
        /// What is stacked on the device: a bond, a Linux bridge or a VLAN.
        public let users: [String]

        public init(
            isUp: Bool = true, isLoopback: Bool = false, addresses: [String] = [], routes: [String] = [],
            users: [String] = []
        ) {
            self.isUp = isUp
            self.isLoopback = isLoopback
            self.addresses = addresses
            self.routes = routes
            self.users = users
        }

        /// Whether the host itself depends on the device.
        var isInUse: Bool { !addresses.isEmpty || !routes.isEmpty || !users.isEmpty }
    }

    /// The `external_ids` of the `Open_vSwitch` record.
    public let externalIDs: [String: String]
    public let bridges: [Bridge]
    public let devices: [String: Device]
    /// Read only when a routed uplink is wanted or has to be undone.
    public let routing: HostRouting

    public init(
        externalIDs: [String: String], bridges: [Bridge], devices: [String: Device], routing: HostRouting = .init()
    ) {
        self.externalIDs = externalIDs
        self.bridges = bridges
        self.devices = devices
        self.routing = routing
    }
}

/// The changes that connect a host to its site's outside network, or put it back
/// as it was once nothing asks for an uplink there (STR-434).
///
/// The plan marks in OVS what it adds, so that a later agent process undoes only
/// that and leaves an operator's own bridge, card and mapping alone.
///
/// A card that carries an address, a route or another device is never attached:
/// Open vSwitch takes all its traffic, so the host would lose that address.
public struct HostUplinkPlan: Sendable, Equatable {
    /// On a bridge that the agent created.
    public static let bridgeKey = "strato-uplink-bridge"
    /// On a port that the agent added. The value says how the card was before:
    /// `up` or `down`.
    public static let cardKey = "strato-uplink-card"
    /// On the `Open_vSwitch` record: the mapping that the agent added.
    public static let mappingKey = "strato-uplink-mapping"
    /// On the `Open_vSwitch` record, when the agent set `ovn-monitor-all`.
    public static let monitorAllKey = "strato-uplink-monitor-all"
    /// On a bridge: the addresses that the agent gave it at a routed site.
    public static let addressesKey = "strato-uplink-addresses"
    /// On a bridge: the MAC address that the agent set.
    public static let macKey = "strato-uplink-mac"
    /// On the `Open_vSwitch` record: the devices that the agent made the kernel
    /// forward packets from.
    public static let forwardingKey = "strato-uplink-forwarding"
    /// On the `Open_vSwitch` record: the tunnel address that the agent set, and
    /// the one before it, as `new/old`.
    public static let tunnelKey = "strato-uplink-tunnel"

    /// On the `Open_vSwitch` record: the card that carries the shared address of a
    /// peered site, whose settings the agent changed.
    public static let sharedCardKey = "strato-uplink-shared-card"

    /// Changes to the host that come before the transaction. They undo a routed
    /// uplink, because a card must not join a bridge that still has the gateway's
    /// address.
    public private(set) var before: [HostNetworkStep] = []
    /// Changes to the host that come after it.
    public private(set) var after: [HostNetworkStep] = []
    /// The commands of one `ovs-vsctl` transaction.
    public private(set) var commands: [[String]] = []
    /// Cards to bring up after the transaction.
    public private(set) var cardsUp: [String] = []
    /// Cards to take down after it, because they were down before.
    public private(set) var cardsDown: [String] = []
    /// The bridge that a target asks for. Nil without one.
    public private(set) var bridge: String?
    /// Why the host has no working uplink. Nil when it has one or needs none.
    public private(set) var problem: String?
    /// The routed uplink that the plan sets up or keeps. Nil when the target has
    /// none, or when a `problem` keeps the host from having it at all.
    public private(set) var routed: RoutedHostUplink?
    /// The announced networks that this host doesn't route, with the reasons.
    public private(set) var refused: [UUID: String] = [:]
    /// Whether the plan is to change nothing, because the target can't be set up.
    /// Then `routed` doesn't tell whether VM traffic is still routed here.
    public private(set) var leavesHostAlone = false
    /// The devices that the kernel routes its traffic to and from.
    public private(set) var uplinkDevices: [String] = []
    /// Once OVS records these devices, Tayga must no longer undo their forwarding.
    public private(set) var adoptedForwarding: Set<String> = []

    public var isEmpty: Bool {
        commands.isEmpty && cardsUp.isEmpty && cardsDown.isEmpty && before.isEmpty && after.isEmpty
            && adoptedForwarding.isEmpty
    }

    /// The arguments for `ovs-vsctl`, without its options.
    public var ovsArguments: [String] { Array(commands.joined(separator: ["--"])) }

    /// `read` returns a kernel setting by its path under `/proc/sys`. Only a
    /// routed uplink needs it.
    public init(
        target: HostUplinkTarget?, state: HostUplinkState, translatorForwarding: Set<String> = [],
        read: (String) -> String? = { _ in nil }
    ) {
        let mappings = OVNBridgeMappings.parse(state.externalIDs["ovn-bridge-mappings"])
        let recorded = OVNBridgeMappings.parse(state.externalIDs[Self.mappingKey]).first
        // The agent's record counts only while the mapping is still as it says.
        let ours = recorded.flatMap { mappings.contains($0) ? $0 : nil }

        var wanted: OVNBridgeMappings.Mapping?
        if let target {
            let current = mappings.first { $0.physnet == target.physnet }
            let name = target.bridge ?? current?.bridge ?? OVNUplinkConfig.defaultBridge
            bridge = name
            if let current, current.bridge != name, current != ours {
                // An operator's own setup. Changing it could cut a working uplink.
                problem =
                    "\(current.physnet) is already mapped to the bridge \(current.bridge), and the agent's "
                    + "configuration names \(name). Set bridge = \"\(current.bridge)\" in [host_uplink], or remove "
                    + "the mapping from ovn-bridge-mappings."
                leavesHostAlone = true
                return
            }
            wanted = .init(physnet: target.physnet, bridge: name)
        }

        let blocker = target?.interface.flatMap { Self.blocker(of: $0, bridge: bridge, state: state) }
        var kept = state.bridges
        for (index, bridge) in state.bridges.enumerated() {
            let released = bridge.ports.filter { port in
                port.externalIDs[Self.cardKey] != nil
                    && !(bridge.name == self.bridge && port.name == target?.interface && blocker == nil)
            }
            for port in released {
                commands.append(["--if-exists", "del-port", bridge.name, port.name])
                // A card that the host uses by now stays up. One that moves to
                // another bridge stays up as well.
                if port.externalIDs[Self.cardKey] == "down", state.devices[port.name]?.isInUse == false,
                    port.name != target?.interface
                {
                    cardsDown.append(port.name)
                }
            }
            kept[index].ports.removeAll(where: released.contains)
        }
        planChassis(wanted: wanted, ours: ours, mappings: mappings, state: state)
        let routedProblem = target?.routed.flatMap { routedBlocker(of: $0, kept: kept, state: state) }
        routed = routedProblem == nil ? target?.routed : nil
        // One project's choice of subnet must not cost the host its uplink.
        for network in routed?.announced ?? [] {
            if let reason = network.conflict(with: state.routing) { refused[network.networkID] = reason }
        }
        routed?.announced.removeAll { refused[$0.networkID] != nil }
        if let routed {
            uplinkDevices = Self.uplinkDevices(of: routed, bridge: bridge, state: state)
            adoptedForwarding = translatorForwarding.intersection(uplinkDevices + [bridge].compactMap { $0 })
        }
        for bridge in kept where bridge.name != self.bridge || routed == nil { undoRouted(bridge, state: state) }
        planForwarding(state: state, read: read)
        planSharedAddress(state: state, read: read)
        planTunnels(target?.routed, state: state)
        for bridge in kept where bridge.externalIDs[Self.bridgeKey] != nil && bridge.name != self.bridge {
            let isMapped = mappings.contains { $0.bridge == bridge.name && $0 != ours }
            guard !isMapped, !Self.isInUse(bridge, state: state),
                bridge.ports.allSatisfy({ $0.comes(with: bridge.name) })
            else { continue }
            commands.append(["--if-exists", "del-br", bridge.name])
        }
        guard let target, let name = bridge else { return }
        guard target.routed == nil else {
            if !kept.contains(where: { $0.name == name }) { addBridge(name) }
            guard let routed else {
                problem = routedProblem
                return
            }
            planRoutedBridge(name, routed, current: kept.first { $0.name == name }, state: state, read: read)
            return
        }
        planBridge(name, interface: target.interface, blocker: blocker, kept: kept, state: state)
    }

    /// The bridge mapping and `ovn-monitor-all`.
    private mutating func planChassis(
        wanted: OVNBridgeMappings.Mapping?, ours: OVNBridgeMappings.Mapping?, mappings: [OVNBridgeMappings.Mapping],
        state: HostUplinkState
    ) {
        let others = mappings.filter { $0 != ours }
        let isOperators = wanted.map(others.contains) ?? false
        let ownMapping = isOperators ? nil : wanted
        let result = others + [ownMapping].compactMap { $0 }
        if Set(result) != Set(mappings) {
            set("ovn-bridge-mappings", to: result.isEmpty ? nil : OVNBridgeMappings.format(result))
        }
        if state.externalIDs[Self.mappingKey] != ownMapping?.description {
            set(Self.mappingKey, to: ownMapping?.description)
        }

        // Without it, ovn-controller misses changes to ports on other hosts and
        // can keep answering for a floating IP whose VM has moved away.
        let monitorAll = state.externalIDs["ovn-monitor-all"]
        let isOurs = state.externalIDs[Self.monitorAllKey] != nil
        if wanted != nil, monitorAll == nil {
            set("ovn-monitor-all", to: "true")
            set(Self.monitorAllKey, to: "true")
        } else if wanted == nil, isOurs {
            if monitorAll == "true" { set("ovn-monitor-all", to: nil) }
            set(Self.monitorAllKey, to: nil)
        }
    }

    private mutating func addBridge(_ name: String) {
        commands.append([
            "--may-exist", "add-br", name, "--", "set", "bridge", name, "external_ids:\(Self.bridgeKey)=true",
        ])
    }

    private mutating func planBridge(
        _ name: String, interface: String?, blocker: String?, kept: [HostUplinkState.Bridge], state: HostUplinkState
    ) {
        let current = kept.first { $0.name == name }
        if current == nil { addBridge(name) }
        if let blocker {
            problem = blocker
            return
        }
        guard let interface else {
            let cards = (current?.ports ?? []).filter { !$0.comes(with: name) }.flatMap(\.interfaces)
                .filter { $0.type != "internal" }
            // One working card is enough, such as in a bond.
            guard cards.allSatisfy({ $0.error?.isEmpty == false }) else { return }
            problem =
                cards.first.flatMap(Self.openError)
                ?? "The bridge \(name) has no network card. Set interface in the agent's [host_uplink] section to "
                + "the card that connects this host to the outside network."
            return
        }
        let port = current?.ports.first { $0.interfaces.contains { $0.name == interface } }
        let isUp = state.devices[interface]?.isUp ?? false
        guard let port else {
            let before = state.bridges.lazy.flatMap(\.ports).first { $0.name == interface }?.externalIDs[Self.cardKey]
            commands.append([
                "add-port", name, interface, "--", "set", "port", interface,
                "external_ids:\(Self.cardKey)=\(before ?? (isUp ? "up" : "down"))",
            ])
            cardsUp.append(interface)
            return
        }
        // An operator's own port is theirs to bring up.
        if !isUp, port.externalIDs[Self.cardKey] != nil { cardsUp.append(interface) }
        problem = port.interfaces.first { $0.name == interface }.flatMap(Self.openError)
    }

    // MARK: - Routed sites

    private static func list(_ text: String?) -> [String] {
        (text ?? "").split(separator: ",").map(String.init)
    }

    /// Why the kernel path cannot be set up here at all. Nil when it can.
    private func routedBlocker(
        of routed: RoutedHostUplink, kept: [HostUplinkState.Bridge], state: HostUplinkState
    ) -> String? {
        if let current = kept.first(where: { $0.name == bridge }) {
            // The bridges of all hosts have the same addresses, so none of them
            // may be connected to a network.
            let card = current.ports.filter { !$0.comes(with: current.name) }.flatMap(\.interfaces)
                .first { $0.type != "internal" }
            if card != nil, current.externalIDs[HostUplinkMovePlan.moveKey] != nil {
                return "This host's network card was moved to the bridge \(current.name). A routed site needs the "
                    + "bridge for itself, so run strato-agent host-uplink undo on the host."
            }
            if let card {
                return "The bridge \(current.name) has the network card \(card.name). At a routed site the host's "
                    + "kernel connects the bridge to the outside, so take the card off the bridge."
            }
            if let mac = current.otherConfig["hwaddr"], mac != current.externalIDs[Self.macKey],
                mac.lowercased() != routed.macAddress
            {
                return "The bridge \(current.name) has the MAC address \(mac) in other_config:hwaddr. Remove it: at a "
                    + "routed site every host's bridge needs the same one."
            }
        }
        return routed.conflict(with: state.routing, bridge: bridge)
    }

    private static func uplinkDevices(
        of routed: RoutedHostUplink, bridge: String?, state: HostUplinkState
    ) -> [String] {
        let shared = routed.sharedCard(on: state.routing)
        guard routed.links.isEmpty else {
            let links = routed.links.filter(state.routing.devices.contains)
            return links + [shared].compactMap { $0 }.filter { !links.contains($0) }
        }
        return Set(state.routing.defaultRoutes.compactMap(\.device) + [shared].compactMap { $0 })
            .subtracting([bridge].compactMap { $0 }).sorted()
    }

    /// Take the shared address of a peered site off the host once it has none, or
    /// has it on another card.
    private mutating func planSharedAddress(state: HostUplinkState, read: (String) -> String?) {
        let card = routed?.sharedCard(on: state.routing)
        var kept: [String] = []
        if let card, let shared = routed?.shared {
            kept = shared.wanted.map(\.device).filter {
                $0 != SharedUplinkAddress.device6 || shared.hasIPv6(card, on: state.routing)
            }
        }
        for device in SharedUplinkAddress.devices where state.routing.links[device] != nil && !kept.contains(device) {
            before.append(.ip(["link", "del", "dev", device]))
        }
        let marked = state.externalIDs[Self.sharedCardKey]
        guard marked != card else { return }
        if let marked {
            for (key, _) in HostNetworkStep.sharedCardSettings {
                guard let current = read(key(marked)), let value = read(key("default")), value != current else {
                    continue
                }
                before.append(.set(key(marked), value))
            }
        }
        set(Self.sharedCardKey, to: card)
    }

    /// Whether the host itself depends on a bridge, apart from what the agent
    /// added there at a routed site.
    private static func isInUse(_ bridge: HostUplinkState.Bridge, state: HostUplinkState) -> Bool {
        guard var device = state.devices[bridge.name] else { return false }
        let marked = list(bridge.externalIDs[addressesKey])
        // Every address brings a route to its subnet.
        let routes =
            marked.compactMap { address in
                IPv4CIDR(address).map { "\($0.networkAddress)/\($0.prefix)" } ?? IPv6CIDR(address)?.description
            }
            + state.routing.routes
            .filter { $0.device == bridge.name && $0.origin == HostNetworkStep.routeOrigin }.map(\.destination)
        device.addresses.removeAll { address in marked.contains { $0.hasPrefix("\(address)/") } }
        device.routes.removeAll(where: routes.contains)
        return device.isInUse
    }

    /// Take what the agent added at a routed site off a bridge.
    private mutating func undoRouted(_ bridge: HostUplinkState.Bridge, state: HostUplinkState) {
        if let marked = bridge.externalIDs[Self.addressesKey] {
            undoAddresses(of: bridge.name, except: nil, marked: Self.list(marked), state: state)
            commands.append(["remove", "bridge", bridge.name, "external_ids", Self.addressesKey])
        }
        if let marked = bridge.externalIDs[Self.macKey] {
            if bridge.otherConfig["hwaddr"] == marked {
                commands.append(["remove", "bridge", bridge.name, "other-config", "hwaddr"])
            }
            commands.append(["remove", "bridge", bridge.name, "external_ids", Self.macKey])
        }
    }

    /// Take the addresses and routes that `routed` doesn't have off the bridge.
    private mutating func undoAddresses(
        of bridge: String, except routed: RoutedHostUplink?, marked: [String], state: HostUplinkState
    ) {
        for route in state.routing.routes
        where route.device == bridge && route.origin == HostNetworkStep.routeOrigin
            && routed?.routes.contains(.init(destination: route.destination, gateway: route.gateway)) != true
        {
            before.append(
                .ip(
                    HostNetworkStep.family(of: route.destination) + ["route", "del", route.destination]
                        // Another route of ours can have the same destination.
                        + (route.gateway.map { ["via", $0] } ?? []) + ["dev", bridge]))
        }
        for address in marked
        where routed?.addresses.contains(address) != true
            && state.routing.addresses.contains(.init(device: bridge, cidr: address))
        {
            before.append(.ip(HostNetworkStep.family(of: address) + ["addr", "del", address, "dev", bridge]))
        }
    }

    /// Remember which devices the agent makes the kernel forward from, and put
    /// back the ones that no longer have to.
    private mutating func planForwarding(state: HostUplinkState, read: (String) -> String?) {
        let marked = Self.list(state.externalIDs[Self.forwardingKey])
        let wanted = routed == nil ? [] : [bridge].compactMap { $0 } + uplinkDevices
        for device in marked where !wanted.contains(device) {
            // What a device gets when nobody has said anything about it.
            let isBridge = state.bridges.contains { $0.name == device }
            for key in isBridge ? HostNetworkStep.bridgeSettings : HostNetworkStep.linkSettings {
                guard let current = read(key(device)), let value = read(key("default")), value != current else {
                    continue
                }
                before.append(.set(key(device), value))
            }
        }
        // An operator's setting stays theirs. A setting enabled by our translator
        // transfers to the routed uplink until the latter is removed.
        let ours = wanted.filter {
            marked.contains($0) || adoptedForwarding.contains($0) || read(HostNetworkStep.forwarding($0)) != "1"
        }
        let mark = ours.isEmpty ? nil : ours.joined(separator: ",")
        if mark != state.externalIDs[Self.forwardingKey] { set(Self.forwardingKey, to: mark) }
    }

    /// The tunnels move only for a site that is routed or no longer is. They keep
    /// the loopback while a problem with the bridge stops outside traffic.
    private mutating func planTunnels(_ routed: RoutedHostUplink?, state: HostUplinkState) {
        let current = state.externalIDs["ovn-encap-ip"]
        let record = state.externalIDs[Self.tunnelKey]?.split(
            separator: "/", maxSplits: 1, omittingEmptySubsequences: false
        ).map(String.init)
        let address = routed?.tunnelAddress.flatMap { address in
            // Tunnels from an address that the host doesn't have carry nothing.
            state.routing.addresses.contains { $0.ip == address } ? address : nil
        }
        if let address {
            guard current != address else { return }
            set("ovn-encap-ip", to: address)
            // Keep the first one: `current` may be an earlier loopback of ours.
            let old = record.flatMap { $0.first == current ? $0.last : nil } ?? current
            set(Self.tunnelKey, to: "\(address)/\(old ?? "")")
        } else if routed?.tunnelAddress == nil, let record {
            if current == record.first, let old = record.last, !old.isEmpty { set("ovn-encap-ip", to: old) }
            set(Self.tunnelKey, to: nil)
        }
    }

    private mutating func planRoutedBridge(
        _ name: String, _ routed: RoutedHostUplink, current: HostUplinkState.Bridge?, state: HostUplinkState,
        read: (String) -> String?
    ) {
        let marks = [Self.addressesKey: routed.addresses.joined(separator: ","), Self.macKey: routed.macAddress]
        for (key, value) in marks.sorted(by: { $0.key < $1.key }) where current?.externalIDs[key] != value {
            commands.append(["set", "bridge", name, "external_ids:\(key)=\(value)"])
        }
        if current?.otherConfig["hwaddr"] != routed.macAddress {
            commands.append(["set", "bridge", name, "other-config:hwaddr=\(routed.macAddress)"])
        }
        undoAddresses(
            of: name, except: routed, marked: Self.list(current?.externalIDs[Self.addressesKey]), state: state)
        after = HostNetworkStep.kernelPath(
            routed, bridge: name, links: uplinkDevices, isUp: state.devices[name]?.isUp ?? false, host: state.routing,
            read: read)
        let sharedCard = routed.sharedCard(on: state.routing)
        if let shared = routed.shared, let sharedCard {
            after += HostNetworkStep.sharedAddress(shared, on: sharedCard, host: state.routing, read: read)
        }

        let missing = routed.links.filter { !state.routing.devices.contains($0) }
        if let address = routed.tunnelAddress, !state.routing.addresses.contains(where: { $0.ip == address }) {
            problem = "This host doesn't have the address \(address) that [host_uplink] names as its loopback."
        } else if !missing.isEmpty {
            problem =
                "This host has no network device \(missing.joined(separator: ", ")), which [host_uplink] links names."
        } else if let shared = routed.shared, sharedCard == nil {
            problem =
                "This host has no address in the subnet of the site's shared address \(shared.address), so it can't "
                + "take part in the peered site."
        } else if uplinkDevices.isEmpty {
            problem = "This host has no default route. Name its upstream links in [host_uplink] links."
        } else if routed.gateway6 != nil, !HostNetworkStep.hasIPv6(read) {
            problem = "The site has an IPv6 gateway, and this host's kernel runs without IPv6. Only IPv4 works here."
        } else if let shared = routed.shared, let address6 = shared.address6, let sharedCard,
            !shared.hasIPv6(sharedCard, on: state.routing)
        {
            problem =
                "The network card \(sharedCard) has no address in the subnet of the site's shared address \(address6). "
                + "A host needs both shared addresses' networks on the same card. Only IPv4 works here."
        }
    }

    private static func openError(of card: HostUplinkState.Interface) -> String? {
        guard let error = card.error, !error.isEmpty else { return nil }
        return "Open vSwitch can't use the network card \(card.name): \(error)"
    }

    private mutating func set(_ key: String, to value: String?) {
        commands.append(
            value.map { ["set", "open_vswitch", ".", "external_ids:\(key)=\($0)"] }
                ?? ["remove", "open_vswitch", ".", "external_ids", key])
    }

    /// Why `card` cannot be on `bridge`. Nil when it can, or when an operator has
    /// already put it there.
    private static func blocker(of card: String, bridge: String?, state: HostUplinkState) -> String? {
        let owner = state.bridges.first { $0.ports.contains { $0.interfaces.contains { $0.name == card } } }
        let isOurs = owner?.ports.contains { $0.name == card && $0.externalIDs[cardKey] != nil } ?? false
        if let owner, !isOurs {
            guard owner.name != bridge else { return nil }
            return "The network card \(card) is already on the Open vSwitch bridge \(owner.name)."
        }
        guard let device = state.devices[card] else {
            return "The network card \(card) from the agent's [host_uplink] section does not exist on this host."
        }
        if device.isLoopback || state.bridges.contains(where: { $0.name == card }) {
            return "\(card) is not a network card, so it can't connect this host to the outside network."
        }
        let advice = "Use another card, or a VLAN interface on this one that the host doesn't use itself."
        if !device.addresses.isEmpty {
            return "The network card \(card) carries this host's address \(device.addresses.joined(separator: ", ")). "
                + "The host would lose it if the card moved to the bridge. \(advice) If this is the host's only card, "
                + "run strato-agent host-uplink move on the host, which moves the address too."
        }
        if !device.users.isEmpty {
            return "The network card \(card) is in use by \(device.users.joined(separator: ", ")). \(advice)"
        }
        if !device.routes.isEmpty {
            return
                "This host routes \(device.routes.joined(separator: ", ")) through the network card \(card). \(advice)"
        }
        return nil
    }
}

extension HostUplinkState.Port {
    /// Whether the port is the bridge's own or one that ovn-controller added,
    /// rather than an operator's.
    func comes(with bridge: String) -> Bool {
        name == bridge
            || externalIDs["ovn-localnet-port"] != nil && interfaces.allSatisfy { $0.type == "patch" }
    }
}

extension HostUplinkState.Bridge {
    /// The network cards on the bridge.
    public var cards: [HostUplinkState.Interface] {
        ports.flatMap(\.interfaces).filter { $0.type.isEmpty || $0.type == "system" }
    }

    /// Why no traffic gets out, when every card on the bridge has lost its link.
    public var linkProblem: String? {
        guard !cards.isEmpty, cards.allSatisfy({ $0.isLinkUp == false }) else { return nil }
        return "No link on \(cards.map(\.name).joined(separator: ", ")), so the bridge \(name) can't reach the "
            + "outside network. Check the cable and the switch."
    }
}

extension HostUplinkState.Device {
    private struct Link: Decodable {
        struct Address: Decodable {
            let local: String?
            let scope: String?
        }
        let flags: [String]
        let addresses: [Address]

        enum CodingKeys: String, CodingKey {
            case flags
            case addresses = "addr_info"
        }
    }

    private struct Route: Decodable {
        let dst: String
    }

    /// From the output of `ip -j addr show dev` and `ip -j route show dev`.
    public init(addressJSON: String, routeJSON: [String], users: [String]) throws {
        let decoder = JSONDecoder()
        let link = try decoder.decode([Link].self, from: Data(addressJSON.utf8)).first
        // Some versions of iproute2 print nothing at all for an empty list.
        let routes = try routeJSON.filter { !$0.allSatisfy(\.isWhitespace) }
            .flatMap { try decoder.decode([Route].self, from: Data($0.utf8)) }
        self.init(
            isUp: link?.flags.contains("UP") ?? false, isLoopback: link?.flags.contains("LOOPBACK") ?? false,
            addresses: (link?.addresses ?? []).filter { $0.scope != "link" }.compactMap(\.local),
            routes: routes.map(\.dst).filter { !$0.hasPrefix("fe80:") }, users: users)
    }
}
