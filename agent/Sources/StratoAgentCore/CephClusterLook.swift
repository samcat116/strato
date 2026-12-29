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

        /// Whether Ceph takes its daemons away, and starts no more there.
        var isLeaving: Bool { labels.contains("_no_schedule") }
        var isOffline: Bool { status.lowercased() == "offline" }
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
    /// Whether everything in it can be read and written.
    var isDataAvailable = false
    var hosts: [Host] = []
    var osds: [ObservedCephOsd] = []
    /// The OSDs that were made and have not started yet.
    var startingOsds: Set<Int64> = []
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
        look.isDataAvailable = try CephOutput.isDataAvailable(basics[1])
        guard look.hasManager else { return look }
        let details = try await host.read(
            [
                ["ceph", "cephadm", "get-pub-key"], ["ceph", "orch", "host", "ls", "--format", "json"],
                ["ceph", "osd", "df", "--format", "json"], ["ceph", "osd", "metadata", "--format", "json"],
                ["ceph", "df", "--format", "json"], ["ceph", "osd", "dump", "--format", "json"],
            ], fsid: fsid)
        look.orchestratorKey = try CephOutput.orchestratorKey(details[0])
        look.hosts = try CephOutput.hosts(details[1])
        look.startingOsds = try CephOutput.startingOsds(details[5])
        look.osds = try CephOutput.osds(usage: details[2], metadata: details[3], starting: look.startingOsds)
        look.pools = try CephOutput.pools(details[4])
        return look
    }
}

/// What a cluster was told to be like.
struct CephClusterSettings {
    /// From `ceph osd pool ls detail`. The names are Ceph's.
    struct Pool: Decodable {
        let pool_name: String
        let size: Int64
        let application_metadata: [String: [String: String]]?
        /// Empty for one that holds copies.
        let erasure_code_profile: String?

        /// Whether an S3 gateway keeps copies of something in it. It makes most of
        /// its pools by itself.
        var holdsObjectCopies: Bool {
            application_metadata?["rgw"] != nil && erasure_code_profile?.isEmpty != false
        }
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
    /// How many copies a new pool gets, also the one that Ceph makes for itself.
    var defaultReplicaCount: Int64?
    var identities: [String: Identity]
    var work: CephClusterWork

    static func read(on host: any CephClusterHosting, fsid: String) async throws -> CephClusterSettings {
        let output = try await host.read(
            [
                ["ceph", "orch", "ls", "--export", "--format", "json"],
                ["ceph", "config", "get", "mon", "public_network"],
                ["ceph", "osd", "pool", "ls", "detail", "--format", "json"],
                Self.identitiesCommand,
                ["ceph", "config", "get", "mon", "osd_pool_default_size"],
            ] + CephClusterWork.commands, fsid: fsid)
        let networks = String(decoding: output[1], as: UTF8.self).split { $0 == "," || $0.isWhitespace }
        return CephClusterSettings(
            services: try CephOutput.services(output[0]), monitorNetworks: Set(networks.map(String.init)),
            pools: try CephOutput.poolSettings(output[2]),
            defaultReplicaCount: Int64(
                String(decoding: output[4], as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)),
            identities: try CephOutput.identities(output[3]),
            work: try CephClusterWork(output: Array(output[5...])))
    }
}

/// What a cluster's orchestrator runs, and what it is busy with (STR-159).
struct CephClusterWork {
    /// The names are Ceph's.
    struct Daemon: Decodable {
        let daemon_type: String
        let daemon_id: String
        let hostname: String?
        /// When it was last put on its host. A new disk and a new version do that.
        let created: String?
        let service_name: String?
        /// 1 while it runs.
        let status: Int?
        var name: String { "\(daemon_type).\(daemon_id)" }
    }
    /// An OSD that the orchestrator empties, stops, removes and erases.
    struct QueuedRemoval: Equatable {
        /// The placement groups that are still on it.
        let groups: Int64
        /// Whether everything has moved. The orchestrator does the rest by itself.
        let isEmptied: Bool
    }
    /// A crash that Ceph's health still warns about.
    struct Crash: Decodable {
        let crash_id: String
        let timestamp: String
        let entity_name: String?
        /// Set when only a part of a manager crashed.
        let mgr_module: String?
    }
    struct Upgrade: Decodable {
        let progress: String?
        let message: String?
        let is_paused: Bool?
    }

    /// Where the storage controller notes which upgrade it started. The cluster
    /// keeps it, so that another controller finds it too.
    static let upgradeKey = "strato/upgrade"
    /// Where it notes how it set up the S3 gateway, as `CephObjectGatewayPlan.mark`.
    static let objectGatewayKey = "strato/object-gateway"
    static let commands = [
        ["ceph", "orch", "osd", "rm", "status", "--format", "json"], ["ceph", "orch", "ps", "--format", "json"],
        ["ceph", "orch", "upgrade", "status", "--format", "json"], ["ceph", "versions", "--format", "json"],
        ["ceph", "config-key", "dump", "strato/", "--format", "json"],
        ["ceph", "crash", "ls-new", "--format", "json"],
    ]

    /// The OSDs that Ceph takes away.
    var removalQueue: [Int64: QueuedRemoval]
    let daemons: [Daemon]
    /// Nil when Ceph isn't changing its version.
    let upgrade: Upgrade?
    /// More than one during an upgrade.
    let versions: [String]
    let startedUpgrade: String?
    let objectGateway: String?
    let crashes: [Crash]

    /// - Parameter output: What `commands` printed.
    init(output: [Data]) throws {
        removalQueue = try CephOutput.removalQueue(output[0])
        daemons = try CephOutput.daemons(output[1])
        upgrade = try CephOutput.upgrade(output[2])
        versions = try CephOutput.versions(output[3])
        let notes = try CephOutput.configKeys(output[4])
        startedUpgrade = notes[Self.upgradeKey]
        objectGateway = notes[Self.objectGatewayKey]
        crashes = try CephOutput.crashes(output[5])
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
