import Foundation
import StratoShared

/// How a Ceph cluster is at one moment.
struct CephClusterLook {
    /// A host that Ceph's orchestrator knows, from `ceph orch host ls`.
    struct Host: Decodable, Equatable {
        let hostname: String
        let addr: String
        let labels: [String]
        /// Empty while nothing is wrong.
        let status: String
    }

    var orchestratorKey = ""
    var monEndpoints: [String] = []
    /// The kinds of key that may be used. Nil when Ceph is too old to say.
    var allowedCiphers: [String]?
    var status = ObservedCephStatus()
    /// The health checks that somebody silenced.
    var mutedChecks: Set<String> = []
    /// Without one Ceph answers nothing about hosts, disks and usage.
    var hasManager = false
    var hosts: [Host] = []
    var osds: [ObservedCephOsd] = []
    var pools: [ObservedCephPool] = []

    /// The hosts where Ceph can put data.
    var hostsWithDisks: Set<String> { Set(osds.filter { $0.isUp && $0.isIn }.compactMap(\.optionalHostname)) }

    static func take(on host: any CephClusterHosting, fsid: String) async throws -> CephClusterLook {
        var look = CephClusterLook()
        // The monitors answer these alone. The rest would hang without a manager.
        let basics = try await host.read(
            [["ceph", "mon", "dump", "--format", "json"], ["ceph", "status", "--format", "json"]], fsid: fsid)
        look.monEndpoints = try CephOutput.monEndpoints(basics[0])
        look.allowedCiphers = try CephOutput.allowedCiphers(basics[0])
        look.status = try CephOutput.status(basics[1])
        look.mutedChecks = try CephOutput.mutedChecks(basics[1])
        look.hasManager = try CephOutput.hasManager(basics[1])
        guard look.hasManager else { return look }
        let details = try await host.read(
            [
                ["ceph", "cephadm", "get-pub-key"], ["ceph", "orch", "host", "ls", "--format", "json"],
                ["ceph", "osd", "df", "--format", "json"], ["ceph", "osd", "metadata", "--format", "json"],
                ["ceph", "df", "--format", "json"],
            ], fsid: fsid)
        look.orchestratorKey = try CephOutput.orchestratorKey(details[0])
        look.hosts = try CephOutput.hosts(details[1])
        look.osds = try CephOutput.osds(usage: details[2], metadata: details[3])
        look.pools = try CephOutput.pools(details[4])
        return look
    }
}

/// What a cluster was told to be like.
struct CephClusterSettings {
    /// From `ceph osd pool ls detail`. The names are Ceph's.
    struct Pool: Decodable {
        let pool_name: String
        let application_metadata: [String: [String: String]]?
    }
    /// From `identitiesCommand`.
    struct Identity: Decodable {
        let entity: String
        let keyDigest: String
        let caps: [String: String]
    }

    /// `ceph auth ls` prints the keys of the whole cluster. This leaves everything
    /// but Strato's own identities in the container, and hashes their keys.
    static let identitiesCommand = [
        "python3", "-c",
        """
        import hashlib, json, subprocess
        listing = subprocess.run(
            ["ceph", "--connect-timeout", "20", "auth", "ls", "--format", "json"], check=True, stdout=subprocess.PIPE)
        print(json.dumps([
            {"entity": e["entity"], "caps": e["caps"], "keyDigest": hashlib.sha256(e["key"].encode()).hexdigest()}
            for e in json.loads(listing.stdout)["auth_dump"] if e["entity"].startswith("\(DesiredCephClient.namePrefix)")]))
        """,
    ]

    /// By name, like `mon` and `osd.strato-node-1`.
    var services: [String: CephServiceSpec]
    /// Where monitors may be, in CIDR notation.
    var monitorNetworks: Set<String>
    var pools: [String: Pool]
    var identities: [String: Identity]

    static func read(on host: any CephClusterHosting, fsid: String) async throws -> CephClusterSettings {
        let output = try await host.read(
            [
                ["ceph", "orch", "ls", "--export", "--format", "json"],
                ["ceph", "config", "get", "mon", "public_network"],
                ["ceph", "osd", "pool", "ls", "detail", "--format", "json"],
                Self.identitiesCommand,
            ], fsid: fsid)
        let networks = String(decoding: output[1], as: UTF8.self).split { $0 == "," || $0.isWhitespace }
        return CephClusterSettings(
            services: try CephOutput.services(output[0]), monitorNetworks: Set(networks.map(String.init)),
            pools: try CephOutput.poolSettings(output[2]), identities: try CephOutput.identities(output[3]))
    }
}

/// The parts that Strato uses of what `ceph orch apply` takes and `ceph orch ls
/// --export` prints. The names are Ceph's.
struct CephServiceSpec: Codable, Equatable {
    struct Placement: Codable, Equatable {
        var hosts: [String]?
    }
    struct Disks: Codable, Equatable {
        struct Selection: Codable, Equatable { var paths: [String]? }
        var data_devices: Selection?
    }

    var service_type: String
    var service_id: String?
    var service_name: String?
    var placement: Placement?
    var unmanaged: Bool?
    var spec: Disks?

    static func monitors(on hosts: [String]) -> CephServiceSpec {
        CephServiceSpec(service_type: "mon", placement: Placement(hosts: hosts))
    }

    /// One service for each host, because a disk's path means something on its
    /// own host only.
    static func disks(_ paths: [String], on host: String) -> CephServiceSpec {
        CephServiceSpec(
            service_type: "osd", service_id: "strato-\(host)", placement: Placement(hosts: [host]),
            spec: Disks(data_devices: Disks.Selection(paths: paths)))
    }

    static func disksName(on host: String) -> String { "osd.strato-\(host)" }
}
