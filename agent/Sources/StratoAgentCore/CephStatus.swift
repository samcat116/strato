import Foundation
import StratoShared

/// Reads the JSON that Ceph's command line prints.
enum CephOutput {
    /// They stop new volumes, so the control plane needs them even if somebody
    /// silenced them.
    private static let capacityChecks: Set = ["OSD_NEARFULL", "OSD_BACKFILLFULL", "OSD_FULL"]

    /// `ceph status`.
    static func status(_ json: Data) throws -> ObservedCephStatus {
        let output = try decode(Status.self, from: json)
        var status = ObservedCephStatus()
        status.health = health(output.health.status)
        status.checks.values = output.health.checks.sorted { $0.key < $1.key }
            .filter { $0.value.muted != true || capacityChecks.contains($0.key) }
            .map {
                CephHealthCheck(
                    code: $0.key, severity: health($0.value.severity), summary: $0.value.summary.message)
            }
        status.monCount = Int64(output.monmap.num_mons)
        status.monQuorumCount = Int64(output.quorum.count)
        status.osdCount = Int64(output.osdmap.num_osds)
        status.osdUpCount = Int64(output.osdmap.num_up_osds)
        status.osdInCount = Int64(output.osdmap.num_in_osds)
        status.capacityBytes = output.pgmap.bytes_total
        status.usedBytes = output.pgmap.bytes_used
        let pgmap = output.pgmap
        if let total = pgmap.degraded_total ?? pgmap.misplaced_total {
            status.recovery = ObservedCephRecovery(
                totalCopies: total, missingCopies: pgmap.degraded_objects ?? 0,
                misplacedCopies: pgmap.misplaced_objects ?? 0, bytesPerSecond: pgmap.recovering_bytes_per_sec ?? 0)
        }
        return status
    }

    /// Whether `ceph status` shows that everything can be read and written, so
    /// that no disk that is gone holds the last copy of something.
    static func isDataAvailable(_ json: Data) throws -> Bool {
        let pgmap = try decode(Status.self, from: json).pgmap
        return (pgmap.unfound_objects ?? 0) == 0
            && pgmap.pgs_by_state.allSatisfy { state in
                let words = state.state_name.split(separator: "+")
                // A stale one was active when an OSD last spoke of it.
                return words.contains("active") && !words.contains("stale")
            }
    }

    /// `ceph mon dump`: the monitors' messenger v2 addresses, as `v2:host:port`.
    static func monEndpoints(_ json: Data) throws -> [String] {
        let endpoints = try decode(MonMap.self, from: json).mons.flatMap(\.public_addrs.addrvec)
            .filter { $0.type == "v2" }.map { "v2:\($0.addr)" }
        guard !endpoints.isEmpty else {
            throw CephClusterError.unexpectedOutput("Ceph lists no monitor with a messenger v2 address")
        }
        return endpoints.sorted()
    }

    /// The kinds of key that `ceph mon dump` lists as allowed.
    static func allowedCiphers(_ json: Data) throws -> [String]? {
        try decode(MonMap.self, from: json).auth_allowed_ciphers?.map(\.name)
    }

    /// The silenced checks in `ceph status`.
    static func mutedChecks(_ json: Data) throws -> Set<String> {
        Set(try decode(Status.self, from: json).health.mutes.map(\.code))
    }

    /// Whether `ceph status` shows a manager at work.
    static func hasManager(_ json: Data) throws -> Bool { try decode(Status.self, from: json).mgrmap.available }

    /// `ceph orch host ls`.
    static func hosts(_ json: Data) throws -> [CephClusterLook.Host] {
        try decode([CephClusterLook.Host].self, from: json)
    }

    /// The OSDs in `ceph osd dump` that never started. One that got the number of a
    /// destroyed one counts as new again.
    static func startingOsds(_ json: Data) throws -> Set<Int64> {
        Set(
            try decode(OSDMap.self, from: json).osds.filter { $0.state.contains("new") && !$0.state.contains("up") }
                .map(\.osd))
    }

    /// `ceph osd df` and `ceph osd metadata`.
    static func osds(usage: Data, metadata: Data, starting: Set<Int64>) throws -> [ObservedCephOsd] {
        let details = Dictionary(
            try decode([OSDMetadata].self, from: metadata).map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return try decode(OSDUsage.self, from: usage).nodes.map { osd in
            let detail = details[osd.id]
            // One OSD uses one disk here. Ceph lists more for a separate journal. Until
            // it starts, the details are of the disk that had its number before.
            let device = starting.contains(osd.id) ? nil : detail?.devices?.split(separator: ",").first.map(String.init)
            // "vdb=QEMU_HARDDISK_1234,vdc=…"
            let deviceID = device.flatMap { device in
                detail?.device_ids?.split(separator: ",").first { $0.hasPrefix(device + "=") }
                    .map { String($0.dropFirst(device.count + 1)) }
            }
            return ObservedCephOsd(
                id: osd.id, hostname: detail?.hostname, devicePath: device.map { "/dev/" + $0 },
                deviceId: deviceID.flatMap { $0.isEmpty ? nil : $0 }, isUp: osd.status == "up", isIn: osd.reweight > 0,
                capacityBytes: osd.kb * 1024, usedBytes: osd.kb_used * 1024, isDestroyed: osd.status == "destroyed")
        }.sorted { $0.id < $1.id }
    }

    /// `ceph df`.
    static func pools(_ json: Data) throws -> [ObservedCephPool] {
        try decode(Usage.self, from: json).pools.map {
            ObservedCephPool(name: $0.name, storedBytes: $0.stats.stored, availableBytes: $0.stats.max_avail)
        }
    }

    /// `ceph orch ls --export`, by service name.
    static func services(_ json: Data) throws -> [String: CephServiceSpec] {
        let specs = try decode([CephServiceSpec].self, from: json)
        return Dictionary(specs.compactMap { spec in spec.service_name.map { ($0, spec) } }) { first, _ in first }
    }

    /// `ceph osd pool ls detail`, by pool name.
    static func poolSettings(_ json: Data) throws -> [String: CephClusterSettings.Pool] {
        Dictionary(try decode([CephClusterSettings.Pool].self, from: json).map { ($0.pool_name, $0) }) { first, _ in
            first
        }
    }

    /// `ceph pg ls-by-pool`: whether every placement group is on as many disks as it
    /// should be. Counts the disks, because for a moment after the number of copies
    /// was raised, Ceph still calls the groups clean.
    static func hasAllCopies(_ json: Data, count: Int64) throws -> Bool {
        let groups = try decode(PlacementGroups.self, from: json).pg_stats
        return !groups.isEmpty
            && groups.allSatisfy {
                let words = $0.state.split(separator: "+")
                return words.contains("active") && words.contains("clean") && !words.contains("stale")
                    && $0.acting.count >= count
            }
    }

    /// `CephClusterSettings.identitiesCommand`, by name.
    static func identities(_ json: Data) throws -> [String: CephClusterSettings.Identity] {
        Dictionary(try decode([CephClusterSettings.Identity].self, from: json).map { ($0.entity, $0) }) { first, _ in
            first
        }
    }

    /// `rbd namespace ls`.
    static func rbdNamespaces(_ json: Data) throws -> Set<String> {
        Set(try decode([RBDNamespace].self, from: json).map(\.name))
    }

    /// `ceph orch osd rm status`.
    static func removalQueue(_ json: Data) throws -> [Int64: CephClusterWork.QueuedRemoval] {
        // It says so in words when the queue is empty.
        guard starts(json, with: "[") else { return [:] }
        return Dictionary(
            try decode([Removal].self, from: json).map {
                (
                    $0.osd_id,
                    CephClusterWork.QueuedRemoval(groups: Int64($0.pg_count) ?? 0, isEmptied: $0.drain_done_at != nil)
                )
            }
        ) { first, _ in first }
    }

    /// `ceph orch ps`.
    static func daemons(_ json: Data) throws -> [CephClusterWork.Daemon] {
        try decode([CephClusterWork.Daemon].self, from: json)
    }

    /// `ceph orch upgrade status`. Nil when there is none.
    static func upgrade(_ json: Data) throws -> CephClusterWork.Upgrade? {
        guard starts(json, with: "{") else { return nil }
        return try decode(CephClusterWork.Upgrade.self, from: json)
    }

    /// `ceph orch upgrade check`: the daemons that don't run the image yet.
    static func outdatedDaemons(_ json: Data) throws -> [String] {
        // It says in words why an image won't do.
        guard starts(json, with: "{") else {
            throw CephClusterError.commandFailed(
                String(decoding: json, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines))
        }
        return try decode(UpgradeCheck.self, from: json).needs_update.keys.sorted()
    }

    /// `ceph versions`: the versions that daemons run, like `20.2.6`.
    static func versions(_ json: Data) throws -> [String] {
        // "ceph version 20.2.6 (9303…) tentacle (stable)", with how many run it.
        let names = try decode([String: [String: Int]].self, from: json)["overall"]?.keys.compactMap { name in
            name.split(separator: " ").dropFirst(2).first.map(String.init)
        }
        return Set(names ?? []).sorted()
    }

    /// `ceph config-key dump`.
    static func configKeys(_ json: Data) throws -> [String: String] { try decode([String: String].self, from: json) }

    /// `ceph crash ls-new`.
    static func crashes(_ json: Data) throws -> [CephClusterWork.Crash] {
        try decode([CephClusterWork.Crash].self, from: json)
    }

    /// `ceph cephadm get-pub-key`, as one line of an `authorized_keys` file.
    static func orchestratorKey(_ text: Data) throws -> String {
        let key = String(decoding: text, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        guard OrchestratorKeyFile.isKey(key) else {
            throw CephClusterError.unexpectedOutput("Ceph didn't print the orchestrator's SSH key")
        }
        return key
    }

    /// Whether it is a JSON value of the kind that starts like this, and not words.
    private static func starts(_ output: Data, with character: Unicode.Scalar) -> Bool {
        // Ceph prints an empty line first.
        output.first { !" \t\r\n".utf8.contains($0) } == UInt8(ascii: character)
    }

    private static func decode<Value: Decodable>(_ type: Value.Type, from json: Data) throws -> Value {
        do {
            return try JSONDecoder().decode(type, from: json)
        } catch {
            // Without what Ceph printed, which can be keys.
            throw CephClusterError.unexpectedOutput("Ceph printed something that isn't the expected JSON: \(error)")
        }
    }

    private static func health(_ name: String) -> CephHealthStatus {
        switch name {
        case "HEALTH_OK": .ok
        case "HEALTH_WARN": .warning
        // Whatever a later version may add is not a reason to call it healthy.
        default: .error
        }
    }

    // The names are Ceph's.
    private struct PlacementGroups: Decodable {
        struct Group: Decodable {
            let state: String
            /// The OSDs that serve it.
            let acting: [Int]
        }
        let pg_stats: [Group]
    }

    private struct Status: Decodable {
        struct Health: Decodable {
            struct Check: Decodable {
                struct Summary: Decodable { let message: String }
                let severity: String
                let summary: Summary
                let muted: Bool?
            }
            struct Mute: Decodable { let code: String }
            let status: String
            let checks: [String: Check]
            let mutes: [Mute]
        }
        struct MgrMap: Decodable { let available: Bool }
        struct MonMap: Decodable { let num_mons: Int }
        struct OSDMap: Decodable {
            let num_osds: Int
            let num_up_osds: Int
            let num_in_osds: Int
        }
        struct PGMap: Decodable {
            struct State: Decodable { let state_name: String }
            let pgs_by_state: [State]
            let bytes_total: Int64
            let bytes_used: Int64
            // Only there while they aren't zero.
            let degraded_objects: Int64?
            let degraded_total: Int64?
            let misplaced_objects: Int64?
            let misplaced_total: Int64?
            let recovering_bytes_per_sec: Int64?
            let unfound_objects: Int64?
        }
        let health: Health
        let quorum: [Int]
        let monmap: MonMap
        let osdmap: OSDMap
        let pgmap: PGMap
        let mgrmap: MgrMap
    }

    private struct MonMap: Decodable {
        struct Mon: Decodable {
            struct Addresses: Decodable {
                struct Address: Decodable {
                    let type: String
                    let addr: String
                }
                let addrvec: [Address]
            }
            let public_addrs: Addresses
        }
        struct Cipher: Decodable { let name: String }
        let mons: [Mon]
        let auth_allowed_ciphers: [Cipher]?
    }

    private struct OSDUsage: Decodable {
        struct OSD: Decodable {
            let id: Int64
            let status: String
            let reweight: Double
            let kb: Int64
            let kb_used: Int64
        }
        let nodes: [OSD]
    }

    private struct OSDMap: Decodable {
        struct OSD: Decodable {
            let osd: Int64
            let state: [String]
        }
        let osds: [OSD]
    }

    private struct OSDMetadata: Decodable {
        let id: Int64
        let hostname: String?
        let devices: String?
        let device_ids: String?
    }

    private struct Usage: Decodable {
        struct Pool: Decodable {
            struct Stats: Decodable {
                let stored: Int64
                let max_avail: Int64
            }
            let name: String
            let stats: Stats
        }
        let pools: [Pool]
    }

    private struct Removal: Decodable {
        let osd_id: Int64
        /// `n/a` when Ceph can't tell.
        let pg_count: String
        let drain_done_at: String?
    }

    private struct UpgradeCheck: Decodable {
        struct Daemon: Decodable {}
        let needs_update: [String: Daemon]
    }
    private struct RBDNamespace: Decodable { let name: String }
}

/// The part of root's `authorized_keys` that belongs to the agent.
enum OrchestratorKeyFile {
    static let begin = "# BEGIN strato-agent: the orchestrator of this site's Ceph cluster"
    static let end = "# END strato-agent"

    /// One key of a type that OpenSSH and cephadm know, without options: a line
    /// break or an option would let the control plane add more than a key.
    static func isKey(_ line: String) -> Bool {
        line.wholeMatch(of: /(ssh-(rsa|ed25519)|ecdsa-sha2-nistp(256|384|521)) [A-Za-z0-9+\/]+={0,2}( [\w.@:\-]+)?/)
            != nil
    }

    /// The key that the file gives the orchestrator.
    static func key(in text: String) -> String? {
        let lines = lines(of: text)
        guard let block = block(in: lines) else { return nil }
        return lines[block].first(where: isKey)
    }

    /// The file with `key` as the orchestrator's only key. Everything else in it
    /// stays as it is.
    static func setting(_ key: String, in text: String) -> String {
        var lines = lines(of: text)
        let wanted = [begin, key, end]
        if let block = block(in: lines) {
            lines.replaceSubrange(block, with: wanted)
        } else {
            lines += wanted
        }
        return lines.joined(separator: "\n") + "\n"
    }

    /// The file without the orchestrator's key.
    static func removingKey(from text: String) -> String {
        var lines = lines(of: text)
        guard let block = block(in: lines) else { return text }
        lines.removeSubrange(block)
        return lines.map { $0 + "\n" }.joined()
    }

    private static func lines(of text: String) -> [String] {
        var lines = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        if lines.last == "" { lines.removeLast() }
        return lines
    }

    private static func block(in lines: [String]) -> ClosedRange<Int>? {
        guard let first = lines.firstIndex(of: begin) else { return nil }
        // Without its end, the block is the marker and the key after it.
        let last = lines[first...].firstIndex(of: end)
        let key = first + 1 < lines.count && isKey(lines[first + 1]) ? first + 1 : first
        return first...(last ?? key)
    }
}
