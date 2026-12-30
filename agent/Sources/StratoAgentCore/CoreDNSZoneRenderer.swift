import Foundation
import StratoShared

/// Renders one network's resolver configuration: a Corefile and the zone files
/// it references (STR-40, roadmap #769 phase 4).
///
/// Pure by construction, like `CloudInitProvisioner.networkConfigYAML` and
/// `DomainXMLBuilder`, and for the sharper version of their reason. A zone file
/// is a document with its own grammar that a CoreDNS parses at load time: one
/// malformed line does not cost a record, it costs the whole zone, and a whole
/// zone is every name on the network. So the construction lives where tests can
/// reach it and the process supervision — which cannot be imported from tests —
/// only writes bytes and starts a binary.
///
/// The zone files themselves come from `DNSZoneFileRenderer`, which the control
/// plane shares. What is the agent's own is the Corefile, where each network's
/// files live, and the serial.
///
/// ## What this backend expresses that the OVN one does not
///
/// `OVNDNSRecords.flatten` answers A/AAAA/PTR because that is the whole of
/// `Logical_Switch.dns_records`. A zone file has the full vocabulary, so CNAME,
/// TXT and SRV are realized here — which is the point of the phase. OVN stays in
/// front regardless: it intercepts UDP/53 whatever the destination and answers
/// what it can, so this backend dying degrades a network to "internal A/AAAA/PTR
/// still resolve, everything else does not" rather than to no DNS at all.
public enum CoreDNSZoneRenderer {
    /// One file to write.
    public struct RenderedFile: Equatable, Sendable {
        /// Path relative to the network's configuration directory.
        public let relativePath: String
        public let contents: String

        public init(relativePath: String, contents: String) {
            self.relativePath = relativePath
            self.contents = contents
        }
    }

    /// Everything one network's resolver needs on disk, plus what could not be
    /// rendered.
    public struct Rendering: Equatable, Sendable {
        /// `Corefile` first, then the zone files it references.
        public let files: [RenderedFile]
        /// Human-readable notes about records that were dropped. Never a
        /// failure — see `validated(_:)`.
        public let diagnostics: [String]

        public init(files: [RenderedFile], diagnostics: [String]) {
            self.files = files
            self.diagnostics = diagnostics
        }
    }

    // MARK: - Entry point

    /// Renders the resolver configuration for one network.
    ///
    /// `zones` are the zones attached to this network — the caller filters
    /// `DesiredDNSZone.networkIds`, because a sync carries every zone this agent
    /// has anything to do with and each namespace serves only its own network's.
    ///
    /// `upstreams` are the network's `dnsServers`, which under this feature are
    /// forwarders rather than what the guest is told. An empty list renders no
    /// `forward` at all: the resolver then answers its zones and fails everything
    /// else with SERVFAIL, which is a fast, legible failure. Synthesizing a public
    /// default instead would put a tenant's queries somewhere the operator never
    /// chose.
    /// One network's inputs to the host-wide rendering.
    public struct Network: Sendable, Equatable {
        public let networkId: UUID
        /// This network's own resolver addresses, which is what its server
        /// blocks `bind` and therefore what tells CoreDNS which network a query
        /// arrived for. Distinct per network — that distinctness is what lets
        /// one process in the host namespace serve them all.
        public let bindAddresses: [String]
        public let zones: [DesiredDNSZone]
        public let upstreams: [String]
        public let searchDomain: String?
        /// The name of the S3 gateway whose connections this host takes at the
        /// network's IPv4 resolver address (ADR 0024). Nil when it takes none.
        public let objectGatewayHost: String?
        public let dns64: DNS64?

        public init(
            networkId: UUID, bindAddresses: [String], zones: [DesiredDNSZone], upstreams: [String],
            searchDomain: String?, objectGatewayHost: String? = nil, dns64: DNS64? = nil
        ) {
            self.networkId = networkId
            self.bindAddresses = bindAddresses
            self.zones = zones
            self.upstreams = upstreams
            self.searchDomain = searchDomain
            self.objectGatewayHost = objectGatewayHost
            self.dns64 = dns64
        }
    }

    public struct DNS64: Equatable, Sendable {
        let prefix: String
        let translateAll: Bool

        public init?(networkID: UUID, site: DesiredSiteUplink?) {
            guard let translation = site?.optionalTranslation, translation.synthesize,
                translation.networks.values.contains(networkID.uuidString),
                let range = IPv6CIDR(translation.prefix), [32, 40, 48, 56, 64, 96].contains(range.prefix)
            else { return nil }
            prefix = range.description
            translateAll = translation.translateAll
        }
    }

    /// Renders the whole host's resolver configuration: one Corefile covering
    /// every network, and one zone file per network per origin.
    ///
    /// **One process, not one per network**, which is what moving to the host
    /// namespace buys. CoreDNS keys a server block on its zone *and* its bind
    /// addresses, so two networks can both serve `corp.example.com` with
    /// different contents from the same process — verified against 1.12.0
    /// before this was built on. The addresses being distinct per network is
    /// what makes that work, and is the same property that lets the host route
    /// each reply back to the right switch.
    ///
    /// Zone files are namespaced by network for exactly that reason: two
    /// networks may hold the same zone name with different records, so a flat
    /// `zones/<origin>.zone` would have one silently overwrite the other.
    public static func render(networks: [Network]) -> Rendering {
        var diagnostics: [String] = []
        var files: [RenderedFile] = []
        var blocks: [String] = []

        for network in networks.sorted(by: { $0.networkId.uuidString < $1.networkId.uuidString }) {
            let (networkFiles, origins, networkDiagnostics) = renderZones(for: network)
            files.append(contentsOf: networkFiles)
            diagnostics.append(contentsOf: networkDiagnostics)
            blocks.append(contentsOf: serverBlocks(for: network, origins: origins))
            if let host = network.objectGatewayHost, origins.contains(host) {
                diagnostics.append(
                    "network \(network.networkId.uuidString): its own zone \(host) has the S3 gateway's name, "
                        + "so guests get no private object storage")
            }
        }

        files.insert(
            RenderedFile(relativePath: "Corefile", contents: blocks.joined(separator: "\n\n") + "\n"),
            at: 0)
        return Rendering(files: files, diagnostics: diagnostics)
    }

    /// The zone files for one network, plus the origins its server blocks
    /// should reference.
    private static func renderZones(
        for network: Network
    ) -> (files: [RenderedFile], origins: [String], diagnostics: [String]) {
        var (zones, diagnostics) = DNSZoneFileRenderer.zones(from: network.zones)
        var files: [RenderedFile] = []
        for zone in zones {
            // The serial follows the records rather than coming from the
            // caller: forward and synthesized-reverse zones are seeded alike.
            let (contents, zoneDiagnostics) = DNSZoneFileRenderer.contents(
                of: zone, serial: serial(from: serialSeed(zone.records)), timers: soaTimers)
            diagnostics.append(contentsOf: zoneDiagnostics)
            files.append(
                RenderedFile(
                    relativePath: zoneFilePath(networkId: network.networkId, origin: zone.origin),
                    contents: contents))
        }
        return (files, zones.map(\.origin), diagnostics)
    }

    /// Nothing transfers these zones, so only `minimum`, how long a resolver
    /// may remember that a name does not exist, has any effect.
    private static let soaTimers = DNSZoneFileRenderer.SOATimers(
        refresh: 7200, retry: 3600, expire: 1_209_600, minimum: DNSZoneFileRenderer.defaultTTL)

    // MARK: - Corefile

    /// One network's server blocks: one per zone it serves, plus a catch-all
    /// that forwards everything else.
    ///
    /// `bind` is what scopes each block to its network. Without it every block
    /// would answer on every address in the host namespace, and a guest on one
    /// network would resolve another's private names — the failure the distinct
    /// addresses exist to prevent.
    ///
    /// The `file` plugin's own `reload` is what makes a record edit cost no
    /// process restart, and the server-level `reload` does the same for an
    /// upstream-list edit. Both matter more now than they did with a process per
    /// network: a restart here is a gap for *every* network on the host, which
    /// is the cost of the single process and the reason nothing routine causes
    /// one.
    static func serverBlocks(for network: Network, origins: [String]) -> [String] {
        guard !network.bindAddresses.isEmpty else { return [] }
        let bind = "\n    bind \(network.bindAddresses.joined(separator: " "))"
        var blocks: [String] = []

        for origin in origins.sorted() {
            blocks.append(
                """
                \(origin):\(NetworkResolverEndpoint.port) {\(bind)
                    file \(zoneFilePath(networkId: network.networkId, origin: origin)) {
                        reload 10s
                    }
                    errors
                }
                """)
        }

        // The gateway's name, and those below it for buckets that are part of the
        // name. A second block for a zone the network has would keep CoreDNS from
        // starting, so the network's own zone wins.
        if let host = network.objectGatewayHost, !origins.contains(host),
            let address = network.bindAddresses.first(where: IPFamily.ipv4.matches)
        {
            blocks.append(
                """
                \(host):\(NetworkResolverEndpoint.port) {\(bind)
                    template IN A {
                        answer "{{ .Name }} 60 IN A \(address)"
                    }
                    template ANY ANY {
                        rcode NOERROR
                    }
                    errors
                }
                """)
        }

        // The catch-all. Everything that is not one of this network's zones
        // lands here: guest lookups of public names, and reverse lookups outside
        // the prefixes it authors. This is the block the whole move to the host
        // namespace was for — `forward` here reaches the upstreams through the
        // *hypervisor's* routing, which is what a resolver inside the network's
        // own namespace could never do.
        var root = """
            .:\(NetworkResolverEndpoint.port) {\(bind)
                errors
                cache 30
                reload 10s
            """
        if let dns64 = network.dns64, !network.upstreams.isEmpty {
            root += "\n    dns64 {\n        prefix \(dns64.prefix)"
            if dns64.translateAll { root += "\n        translate_all" }
            root += "\n    }"
        }
        if !network.upstreams.isEmpty {
            root += "\n    forward . \(network.upstreams.joined(separator: " "))"
        }
        if let searchDomain = network.searchDomain,
            DNSNameSyntax.isValidDomainName(searchDomain)
        {
            // Not a resolution mechanism — the guest's own `search` list does
            // that — but recorded so the file explains itself to an operator
            // reading it on the host, which is the only place it is ever read.
            root += "\n    # network search domain: \(searchDomain)"
        }
        root += "\n}"
        blocks.append(root)
        return blocks
    }

    // MARK: - Serials

    /// The serial is derived from the zone's content digest, not from a clock or
    /// a counter. It changes when and only when the zone does, which is what a
    /// serial is for; it is **not monotonic**, which would matter if anything
    /// ever transferred these zones. Nothing does — each is rendered from
    /// desired state on the host that serves it — and a monotonic serial would
    /// need durable state the agent deliberately does not keep for anything it
    /// can rederive.
    static func serial(from seed: String) -> UInt32 {
        // FNV-1a over the seed, matching how `OVNDHCPOptionsBuilder.serverMAC`
        // derives a stable value from a string, rather than `hashValue` — whose
        // seed is randomized per process, so the serial would change on every
        // agent restart and a `reload`-watching CoreDNS would re-read every zone
        // for nothing.
        let hash = FNV1a.legacyStratoHash64(seed)
        // Non-zero: BIND-lineage tooling treats serial 0 as "unset".
        return UInt32(truncatingIfNeeded: hash) | 1
    }

    /// The seed a zone's serial is derived from: its own contents, in the same
    /// canonical order the file is written in.
    ///
    /// Deliberately **not** the control plane's `recordsHash`, though a forward
    /// zone has one. Two reasons. A synthesized reverse zone has no such hash at
    /// all — it is assembled here from PTRs spread across several forward
    /// zones, and an operator-authored reverse zone may contribute to the same
    /// origin. And a content-derived seed changes exactly when the *file*
    /// changes, whereas `recordsHash` also moves when a record this renderer
    /// drops does, which would bump a serial with no visible edit behind it.
    private static func serialSeed(_ records: [DesiredDNSRecord]) -> String {
        records
            .sorted { ($0.name, $0.type) < ($1.name, $1.type) }
            .map { "\($0.name)|\($0.type)|\($0.ttl)|\($0.values.values.joined(separator: ","))" }
            .joined(separator: ";")
    }

    // MARK: - Names

    /// The file a zone's records are written to, under its network's own
    /// directory.
    ///
    /// Namespaced by network because two networks may attach zones with the same
    /// name and different contents — the whole point of a per-network resolver —
    /// so a flat path would have one silently overwrite the other. Derived from
    /// the origin within that, so a zone renamed in the control plane lands in a
    /// new file and the old one is swept rather than two racing for one path.
    static func zoneFilePath(networkId: UUID, origin: String) -> String {
        "zones/\(networkId.uuidString.lowercased())/\(origin).zone"
    }
}
