import Crypto
import Foundation
import StratoShared

/// The transit subnet and probe addresses are inside the NAT64 range reserved
/// from tenant allocation. The IPv4 pool must be free on each gateway host.
public enum NAT64 {
    public static let prefix = "64:ff9b::/96"
    public static let bridge = "br-nat64"
    public static let switchName = "ls-nat64"
    public static let localnetPortName = "ln-nat64"

    /// Stable per project, even when two routers have identical tenant subnets
    /// and no individual uplink addresses. Keep the low addresses for the host.
    public struct Port: Sendable {
        public static let namePrefix = "lrp-nat64-"
        public let name: String
        public let peer: String
        public let address: String
        public let mac: String

        public init(key: String) {
            name = Self.namePrefix + key
            peer = "lsp-nat64-\(key)"
            let bytes = Array(SHA256.hash(data: Data(key.utf8)))
            let id = bytes.prefix(8).reduce(UInt64(0)) { ($0 << 8) | UInt64($1) } | (1 << 63)
            address = IPv6Address(hi: 0x0064_ff9b_0001_6464, lo: id).description
            mac = "02:" + bytes[8..<13].map { String(format: "%02x", $0) }.joined(separator: ":")
        }
    }

    public static let physnet = "strato-nat64"
    public static let gateway = "64:ff9b:1:6464::1"
    public static let probe = "64:ff9b:1:6465::2"
    public static let device = "strato64"
    public static let pool = "192.168.240.0/20"
    public static let directory = "/var/lib/strato/nat64"
    /// Tayga 0.9.7 writes its version to stderr and exits 1 even for --help.
    public static func isVersionHelp(_ result: ProcessResult, arguments: [String]) -> Bool {
        arguments == ["--help"] && result.terminationStatus == 1 && result.combinedOutput.hasPrefix("TAYGA version ")
    }

    public static var binary: String {
        let sibling = URL(fileURLWithPath: "/proc/self/exe").resolvingSymlinksInPath().deletingLastPathComponent()
            .appendingPathComponent("tayga").path
        return FileManager.default.isExecutableFile(atPath: sibling) ? sibling : "/usr/local/bin/tayga"
    }
    public static let unit = "strato-tayga.service"

    /// The firewall sets it on what guests send to the prefix. No other bit is touched.
    private static let mark = "0x10000000"
    private static let guardPriority = "101"
    /// Arguments for `ip`. Refuses what guests send to the prefix without the mark,
    /// so that nothing is translated while the firewall's rules are gone (#2283).
    public static func addGuard(ingress: String) -> [String] {
        [
            "-6", "rule", "add", "iif", ingress, "to", prefix, "fwmark", "0/\(mark)", "priority", guardPriority,
            "unreachable",
        ]
    }
    /// Whichever bridge it names.
    private static let removeGuard = ["-6", "rule", "del", "to", prefix, "priority", guardPriority]

    private static let marker = "# Written by strato-agent for NAT64."

    public static func ownsUnit(at path: String) -> Bool {
        (try? String(contentsOfFile: path, encoding: .utf8))?.hasPrefix(marker + "\n") == true
    }

    public static func conflict(_ host: HostRouting, pools: [String]) -> String? {
        guard let range = IPv4CIDR(pool) else { preconditionFailure("Invalid built-in Tayga pool: \(pool)") }
        let routes = host.routes.filter { $0.device != device }.map(\.destination)
        let addresses = host.addresses.filter { $0.device != device }.map(\.cidr)
        return (routes + addresses + pools).first {
            guard let other = IPv4CIDR($0.contains("/") ? $0 : "\($0)/32") else { return false }
            return other.prefix != 0 && range.overlaps(other)
        }
    }

    // A connected private network alone is not an internet uplink. Do not
    // enable forwarding on it just because it appears in the main table.
    private static let localRanges = [
        "0.0.0.0/8", "10.0.0.0/8", "100.64.0.0/10", "127.0.0.0/8", "169.254.0.0/16",
        "172.16.0.0/12", "192.168.0.0/16", "198.18.0.0/15", "224.0.0.0/3",
    ].compactMap(IPv4CIDR.init)

    /// Use the same set for the firewall and IPv4 return forwarding. Keep the
    /// default route check separate so a single host route cannot satisfy it.
    public static func egress(_ host: HostRouting, ingress: String) -> (links: [String], hasDefault: Bool) {
        var links = Set<String>()
        var hasDefault = false
        for route in host.routes where !route.isIPv6 && route.canForward {
            guard let link = route.device, !["lo", bridge, device, ingress].contains(link),
                !host.guestDevices.contains(link), !link.hasPrefix(resolverHostInterfacePrefix),
                !SharedUplinkAddress.devices.contains(link), route.origin != HostNetworkStep.routeOrigin
            else { continue }
            let destination = route.destination
            if destination == "default" || destination == "0.0.0.0/0" {
                hasDefault = true
            } else {
                guard let range = IPv4CIDR(destination.contains("/") ? destination : destination + "/32"),
                    !localRanges.contains(where: { $0.prefix <= range.prefix && $0.contains(range.base) })
                else { continue }
            }
            links.insert(link)
        }
        return (links.sorted(), hasDefault)
    }

    /// A single IPv4 main-table query on the fast watch. Even if the
    /// response includes a more specific route, it cannot prove readiness.
    public static func defaultLinks(_ json: String, ingress: String) throws -> Set<String> {
        var host = try HostRouting(
            addressJSON: "[]", routeJSON: [json], ruleJSON: "", devices: [], guestDevices: [])
        host.routes.removeAll { $0.destination != "default" && $0.destination != "0.0.0.0/0" }
        return Set(egress(host, ingress: ingress).links)
    }

    /// The unit survives an agent restart. Recover only the links from an exact
    /// Strato unit for this ingress, never execute or copy arbitrary unit text.
    public static func installedLinks(unit: String, binary: String, ingress: String) -> [String]? {
        let prefix = "ExecStartPre=/bin/sh -ec 'p=/proc/sys/net/ipv4/conf/"
        let links = unit.split(separator: "\n").compactMap { line -> String? in
            guard line.hasPrefix(prefix) else { return nil }
            return String(line.dropFirst(prefix.count).prefix { $0 != "/" })
        }
        guard !links.isEmpty, links == Set(links).sorted(),
            (try? firewall(ingress: ingress, addresses: [], links: links)) != nil,
            unit == service(binary: binary, ingress: ingress, links: links)
        else { return nil }
        return links
    }

    /// The links to use now. A route can be gone for a moment, such as while BGP
    /// sessions restart, and a running translator then keeps the ones it has (#2299).
    public static func links(_ found: [String], hasDefault: Bool, running: [String]) -> [String] {
        hasDefault ? found : Set(found + running).sorted()
    }

    /// Four workers carried almost four times the traffic of one and held up
    /// under small packets. More would take cores away from VMs (#2156).
    public static func configuration(cores: Int) -> String {
        """
        tun-device \(device)
        ipv4-addr 192.168.240.1
        ipv6-addr \(probe)
        prefix \(prefix)
        wkpf-strict yes
        workers \(min(max(cores, 1), 4))
        dynamic-pool \(pool)
        data-dir \(directory)

        """
    }

    /// Never interpolate arbitrary host names or addresses in a packet filter.
    public static func firewall(ingress: String, addresses: [String], links: [String] = []) throws -> String {
        let hosts = Set(addresses.compactMap { IPv4Address($0)?.description })
        guard
            ([ingress] + links).allSatisfy({ name in
                !name.isEmpty && name.utf8.count <= 15 && name != "." && name != ".."
                    && name.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || "._-".contains($0)) }
            }),
            hosts.count == Set(addresses).count
        else { throw HostFirewallError.unavailable("Invalid NAT64 bridge or host address") }
        let elements = hosts.isEmpty ? "" : "elements = { \(hosts.sorted().joined(separator: ", ")) }"
        let outputs = Set(links + [ingress]).sorted().map { "\"\($0)\"" }.joined(separator: ", ")
        let lanGuard =
            ingress == bridge
            ? """
            iifname "\(bridge)" ip6 daddr \(prefix) oifname "\(device)" accept
                iifname "\(bridge)" counter drop
            """ : ""
        return """
            table inet strato_nat64
            delete table inet strato_nat64
            table inet strato_nat64 {
                set hosts4 {
                    type ipv4_addr
                    \(elements)
                }
                chain mark_guest {
                    type filter hook prerouting priority mangle; policy accept;
                    iifname "\(ingress)" ip6 daddr \(prefix) meta mark set meta mark | \(mark)
                }
                chain input_filter {
                    type filter hook input priority filter - 15; policy accept;
                    iifname { "\(device)", "\(ingress)" } jump from_guest
                }
                chain from_guest {
                    ct state { established, related } ct direction reply accept
                    icmpv6 type { nd-neighbor-solicit, nd-neighbor-advert, echo-request } accept
                    icmp type echo-request accept
                    counter drop
                }
                chain forward_filter {
                    type filter hook forward priority filter - 15; policy accept;
                    ip6 daddr \(prefix) iifname != "\(ingress)" counter drop
                    ip6 daddr \(prefix) oifname != "\(device)" counter drop
                    ip daddr \(pool) ct state { established, related } ct direction reply accept
                    ip daddr \(pool) counter drop
                    iifname "\(device)" ip daddr @hosts4 counter drop
                    iifname "\(device)" ct status dnat counter drop
                    iifname "\(device)" oifname != { \(outputs) } counter drop
                    \(lanGuard)
                }
                chain translate {
                    type nat hook postrouting priority srcnat; policy accept;
                    iifname "\(device)" ip saddr \(pool) masquerade
                }
            }

            """
    }

    private static let runtimeName = "strato-tayga"
    public static let forwardingDirectory = "/run/" + runtimeName

    /// A persistent TUN lets systemd configure routes before starting Tayga.
    /// Stop removes the device and all routes that point at it, without Tayga,
    /// whose program can be missing by then. The service
    /// outlives the agent, and checks the saved firewall again on every start.
    public static func service(binary: String, ingress: String, links: [String] = []) -> String {
        // Enable IPv4 return forwarding on the actual uplinks only. Remember
        // which settings were already enabled, including by the routed uplink.
        let enable = links.map { link in
            "ExecStartPre=/bin/sh -ec 'p=/proc/sys/net/ipv4/conf/\(link)/forwarding; "
                + "if grep -qx 0 $$p; then touch \(forwardingDirectory)/\(link); echo 1 > $$p; fi'"
        }.joined(separator: "\n")
        // Goes by what was remembered. After a change of the uplinks, systemd runs
        // this from the new unit, which doesn't name the old ones.
        let restore =
            "ExecStopPost=-/bin/sh -c 'for f in \(forwardingDirectory)/*; do if test -f \"$$f\"; then "
            + "echo 0 > \"/proc/sys/net/ipv4/conf/$${f##*/}/forwarding\"; fi; done'"
        let forwarding =
            ingress == bridge
            ? """
            ExecStartPre=/usr/sbin/sysctl -qw net.ipv6.conf.\(bridge).force_forwarding=1
            ExecStartPre=/usr/sbin/sysctl -qw net.ipv6.conf.\(device).force_forwarding=1
            """ : ""
        return """
            \(marker)
            [Unit]
            Description=Strato NAT64
            Requires=strato-nat64-firewall.service
            After=strato-nat64-firewall.service network-online.target openvswitch-switch.service
            Wants=network-online.target
            StartLimitIntervalSec=0

            [Service]
            RuntimeDirectory=\(runtimeName)
            Restart=always
            RestartSec=1s
            ExecStartPre=/usr/sbin/nft -f /var/lib/strato/nat64-firewall.nft
            ExecStartPre=-/usr/sbin/ip \(removeGuard.joined(separator: " "))
            ExecStartPre=/usr/sbin/ip \(addGuard(ingress: ingress).joined(separator: " "))
            ExecStartPre=\(binary) --mktun --config \(directory)/tayga.conf
            ExecStartPre=/usr/sbin/ip link set dev \(device) up
            ExecStartPre=/usr/sbin/ip -6 address add 64:ff9b:1:6465::1/64 dev \(device) nodad
            ExecStartPre=/usr/sbin/sysctl -qw net.ipv4.conf.\(device).forwarding=1
            \(forwarding)
            \(enable)
            ExecStartPre=/usr/sbin/ip -4 route add \(pool) dev \(device)
            ExecStartPre=/usr/sbin/ip -6 route add \(prefix) dev \(device)
            ExecStart=\(binary) --nodetach --journal --config \(directory)/tayga.conf
            ExecStopPost=-/usr/sbin/ip link delete dev \(device)
            ExecStopPost=-/usr/sbin/ip \(removeGuard.joined(separator: " "))
            \(restore)
            NoNewPrivileges=yes

            [Install]
            WantedBy=multi-user.target

            """
    }
}

public struct TaygaDependencyModule: NodeDependencyModule {
    public let id = NodeDependencyID.tayga
    public let role = NodeDependencyRole.networking
    public let ownership = NodeDependencyOwnership.reconcile
    public let affectedCapabilities: [NodeCapability] = []
    let status: @Sendable () async -> HostUplinkStatus
    let version: @Sendable () async -> String?

    public init(
        status: @escaping @Sendable () async -> HostUplinkStatus, version: @escaping @Sendable () async -> String?
    ) {
        self.status = status
        self.version = version
    }

    public func inspect() async -> NodeDependencyInspection {
        let state = await status()
        var reason: NodeDependencyFailureReason?
        if case .failed(let message) = state {
            reason = .init(code: .functionalProbeFailed, message: message)
        }
        return NodeDependencyInspection(
            supervisorState: .notApplicable, installedVersion: await version(), compatibility: .compatible,
            functionalState: reason == nil ? .healthy : .unhealthy, reason: reason, isNeeded: state != .notNeeded)
    }
}
