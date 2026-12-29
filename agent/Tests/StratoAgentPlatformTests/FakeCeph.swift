import Foundation

@testable import StratoAgentCore

/// Printed by Ceph 20.2.6, shortened.
enum CephSamples {
    static let status = Data(
        """
        {"fsid":"x","health":{"status":"HEALTH_WARN","checks":{
        "OSD_DOWN":{"severity":"HEALTH_ERR","summary":{"message":"1 osds down","count":1},"muted":false},
        "MUTED":{"severity":"HEALTH_WARN","summary":{"message":"quiet","count":1},"muted":true},
        "OSD_NEARFULL":{"severity":"HEALTH_WARN","summary":{"message":"1 nearfull osd(s)","count":1},"muted":true}},
        "mutes":[{"code":"MUTED","sticky":true,"summary":"","count":0}]},
        "quorum":[0],"quorum_names":["node-1"],"monmap":{"epoch":1,"num_mons":3},
        "osdmap":{"epoch":5,"num_osds":4,"num_up_osds":3,"num_in_osds":2,"num_remapped_pgs":0},
        "mgrmap":{"available":true,"num_standbys":0,"modules":["iostat"],"services":{}},
        "pgmap":{"pgs_by_state":[{"state_name":"active+undersized+degraded","count":1}],"num_pgs":1,"data_bytes":5,
        "bytes_used":100,"bytes_avail":900,"bytes_total":1000,"degraded_objects":8,"degraded_total":24,
        "degraded_ratio":0.33,"recovering_bytes_per_sec":2048}}
        """.utf8)
    static let osdUsage = Data(
        """
        {"nodes":[{"id":1,"device_class":"hdd","name":"osd.1","type":"osd","crush_weight":0.01,"reweight":0,"kb":0,
        "kb_used":0,"utilization":0,"pgs":0,"status":"down"},{"id":0,"device_class":"hdd","name":"osd.0","type":"osd",
        "crush_weight":0.0116,"reweight":1,"kb":12582912,"kb_used":27012,"utilization":0.21,"pgs":1,"status":"up"}],
        "stray":[],"summary":{"total_kb":12582912}}
        """.utf8)
    static let osdMetadata = Data(
        """
        [{"id":0,"hostname":"node-1","devices":"vdb","device_ids":"vdb=QEMU_HARDDISK_disk-1","rotational":"1"},
        {"id":1}]
        """.utf8)
}

/// A cluster that remembers what it is told and reports it in Ceph's words. A
/// disk's daemon starts at once, unless its host is `slow`.
final class FakeCeph {
    struct OSD {
        let id: Int
        let host: String
        let path: String
        var isUp = true
        var isDestroyed = false
        /// Set while the orchestrator takes it away.
        var isQueued = false
        var isEmptied = false
        var keepsID = false
        /// Set until its daemon runs for the first time.
        var isNew = false
        var created = "2026-12-25T01:00:00.000000Z"
    }

    static let key = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIP ceph-cluster"

    var hosts: [(name: String, address: String, labels: [String])] = [("node-1", "10.0.0.1", ["_admin"])]
    var monitors = ["node-1"]
    var networks = "10.0.0.0/24"
    var disks: [String: [String]] = [:]
    var unmanaged: Set<String> = []
    var pools: [String: Bool] = [:]
    var sizes: [String: Int] = [:]
    /// How many copies there really are. As many as there should be when nil.
    var copies: Int?
    var defaultSize = 3
    var namespaces: [String] = []
    var identities: [String: (key: String, caps: [String: String])] = ["client.admin": ("secret", ["mon": "allow *"])]
    var ciphers = ["aes256k"]
    var mutes: [String] = []
    var warnings: [String] = []
    var hasManager = true
    var slow: Set<String> = []
    /// Whether the daemons of new OSDs take a while to start.
    var startsLater = false
    /// The time of each crash that nobody archived, and the daemon.
    var crashes: [(timestamp: String, daemon: String)] = []
    var unreachable: Set<String> = []
    var offline: Set<String> = []
    var osds: [OSD] = []
    /// The hosts that still have daemons other than OSDs.
    var busy: Set<String> = []
    var groupState = "active+clean"
    var configKeys: [String: String] = [:]
    var versions = ["20.2.6"]
    var upgrade: [String: Any]?
    var outdatedDaemons: [String] = []
    /// The hosts of each part of the S3 gateway, by service.
    var gatewayServices: [String: [String]] = [:]
    /// What each of them was last told, by the name of the setting.
    var gatewaySettings: [String: [String: Any]] = [:]
    /// What the gateways read when they start.
    var gatewayOptions: [String: String] = [:]
    /// Whether its daemons take a while to start.
    var gatewayStartsLater = false
    var applications: [String: [String]] = [:]
    var profiles: [String: String] = [:]
    /// What came with the last change of a kind, by the change.
    var inputs: [String: String] = [:]
    /// What changed it, without the program's name.
    var changes: [String] = []

    func output(of command: [String]) throws -> Data {
        let json: Any
        guard command != CephClusterSettings.identitiesCommand else {
            return try JSONSerialization.data(
                withJSONObject: identities.filter { $0.key.hasPrefix("client.strato-") }.map {
                    ["entity": $0, "keyDigest": CephClusterConfigurator.digest($1.key), "caps": $1.caps]
                })
        }
        switch command.prefix(4).filter({ $0 != "--format" && $0 != "json" }).dropFirst().joined(separator: " ") {
        case "cephadm get-pub-key": return Data((Self.key + "\n").utf8)
        case "config get mon":
            return Data(((command.last == "osd_pool_default_size" ? "\(defaultSize)" : networks) + "\n").utf8)
        case "mon dump":
            json = [
                "mons": [["name": "node-1", "public_addrs": ["addrvec": [["type": "v2", "addr": "10.0.0.1:3300"]]]]],
                "auth_allowed_ciphers": ciphers.map { ["name": $0, "value": 1] },
            ]
        case "status":
            let checks = warnings.map { code in
                (
                    code,
                    [
                        "severity": "HEALTH_WARN", "summary": ["message": code, "count": 1],
                        "muted": mutes.contains(code),
                    ]
                )
            }
            json = [
                "health": [
                    "status": "HEALTH_WARN", "checks": Dictionary(uniqueKeysWithValues: checks),
                    "mutes": mutes.map { ["code": $0] },
                ],
                "quorum": Array(monitors.indices), "monmap": ["num_mons": monitors.count],
                "osdmap": ["num_osds": osds.count, "num_up_osds": osds.count, "num_in_osds": osds.count],
                "pgmap": ["pgs_by_state": [["state_name": groupState]], "bytes_total": 1000, "bytes_used": 100],
                "mgrmap": ["available": hasManager],
            ]
        case "orch host ls":
            json = hosts.map {
                [
                    "hostname": $0.name, "addr": $0.address, "labels": $0.labels,
                    "status": offline.contains($0.name) ? "Offline" : "",
                ]
            }
        case "osd df":
            startDisks()
            json = [
                "nodes": osds.map {
                    [
                        "id": $0.id, "status": $0.isDestroyed ? "destroyed" : $0.isUp ? "up" : "down",
                        "reweight": $0.isDestroyed ? 0 : 1, "kb": 8, "kb_used": 2,
                    ]
                }
            ]
        case "osd metadata": json = osds.map { ["id": $0.id, "hostname": $0.host, "devices": "vdb"] }
        case "osd dump":
            json = [
                "osds": osds.map { ["osd": $0.id, "state": ["exists", $0.isNew ? "new" : $0.isUp ? "up" : "down"]] }
            ]
        case "crash ls-new":
            json = crashes.map {
                ["crash_id": $0.timestamp + "_x", "timestamp": $0.timestamp, "entity_name": $0.daemon]
            }
        case "orch osd rm":
            let queue = osds.filter(\.isQueued)
            guard !queue.isEmpty else { return Data("\nNo OSD remove/replace operations reported".utf8) }
            json = queue.map {
                $0.isEmptied
                    ? ["osd_id": $0.id, "pg_count": "0", "drain_done_at": "2026-12-25T05:40:01.123456Z"]
                    : ["osd_id": $0.id, "pg_count": "12"]
            }
        case "orch ps":
            json =
                osds.filter { !$0.isDestroyed }.map {
                    ["daemon_type": "osd", "daemon_id": "\($0.id)", "hostname": $0.host, "created": $0.created]
                } + busy.map { ["daemon_type": "crash", "daemon_id": $0, "hostname": $0] }
                + gatewayServices.flatMap { service, hosts in
                    hosts.flatMap { host in
                        (service.hasPrefix("rgw") ? ["rgw"] : ["haproxy", "keepalived"]).map {
                            [
                                "daemon_type": $0, "daemon_id": "strato.\(host).abc", "hostname": host,
                                "service_name": service, "status": gatewayStartsLater || offline.contains(host) ? 0 : 1,
                            ]
                        }
                    }
                }
        case "orch upgrade status":
            guard let upgrade else { return Data("\nThere are no upgrades in progress currently.".utf8) }
            json = upgrade
        case "orch upgrade check":
            json = ["needs_update": Dictionary(uniqueKeysWithValues: outdatedDaemons.map { ($0, ["current_id": "1"]) })]
        case "versions":
            json = [
                "overall": Dictionary(uniqueKeysWithValues: versions.map { ("ceph version \($0) (9303) stable", 1) })
            ]
        case "config-key dump strato/": json = configKeys
        case "df": json = ["pools": pools.keys.map { ["name": $0, "stats": ["stored": 5, "max_avail": 90]] }]
        case "orch ls --export":
            json =
                [["service_type": "mon", "service_name": "mon", "placement": ["hosts": monitors]]]
                + disks.map { host, paths in
                    [
                        "service_type": "osd", "service_id": "strato-\(host)", "service_name": "osd.strato-\(host)",
                        "placement": ["hosts": [host]], "unmanaged": unmanaged.contains(host),
                        "spec": ["data_devices": ["paths": paths], "objectstore": "bluestore"],
                    ]
                }
                + gatewayServices.map { service, hosts in
                    [
                        "service_type": service.components(separatedBy: ".")[0], "service_id": "strato",
                        "service_name": service, "placement": ["hosts": hosts], "spec": gatewaySettings[service] ?? [:],
                    ]
                }
        case "osd pool ls":
            json = pools.map { name, isInitialized in
                [
                    "pool_name": name, "size": sizes[name] ?? 3, "erasure_code_profile": profiles[name] ?? "",
                    "application_metadata": Dictionary(
                        uniqueKeysWithValues: ((isInitialized ? ["rbd"] : []) + (applications[name] ?? [])).map {
                            ($0, [String: String]())
                        }),
                ]
            }
        case let groups where groups.hasPrefix("pg ls-by-pool"):
            let count = copies ?? sizes[command[3]] ?? 3
            json = ["pg_ready": true, "pg_stats": [["pgid": "2.0", "state": groupState, "acting": Array(0..<count)]]]
        case "namespace ls --pool": json = namespaces.map { ["name": $0] }
        default: throw CephClusterError.commandFailed("no output for \(command)")
        }
        // It really prints an empty line first.
        return try Data("\n".utf8) + JSONSerialization.data(withJSONObject: json) + Data("\n".utf8)
    }

    /// Gives every disk in a service an OSD, with the number of a destroyed one of
    /// the same host if there is any.
    private func startDisks() {
        for (host, paths) in disks.sorted(by: { $0.key < $1.key })
        where !slow.contains(host) && !unmanaged.contains(host) {
            for path in paths where !osds.contains(where: { $0.path == path && $0.host == host && !$0.isDestroyed }) {
                let reused = osds.firstIndex { $0.host == host && $0.isDestroyed }
                let id = reused.map { osds.remove(at: $0).id } ?? (osds.map(\.id).max() ?? -1) + 1
                osds.append(
                    OSD(
                        id: id, host: host, path: path, isUp: !startsLater, isNew: startsLater,
                        created: "2026-12-25T0\(reused == nil ? 1 : 3):00:00.000000Z"))
            }
        }
        osds.sort { $0.id < $1.id }
    }

    /// The orchestrator is done with what it was to take away.
    func finishRemovals() {
        osds.removeAll { $0.isQueued && !$0.keepsID }
        for index in osds.indices where osds[index].isQueued {
            osds[index].isQueued = false
            osds[index].isDestroyed = true
        }
    }

    private func change(_ osd: String, _ body: (inout OSD) -> Void) throws {
        guard let index = osds.firstIndex(where: { "\($0.id)" == osd }) else {
            throw CephClusterError.commandFailed("no OSD \(osd)")
        }
        body(&osds[index])
    }

    func apply(_ command: [String], input: String?) throws {
        let words = Array(command.dropFirst())
        guard command != CephObjectGatewayPlan.administratorCommand else {
            inputs["administrator"] = input
            return changes.append("radosgw-admin user")
        }
        if command.first == "sh" {
            // Removes options, and then takes those that the cluster doesn't have, as Ceph does.
            let script = command[2]
            let removed = script.firstMatch(of: /for option in (.*); do\n.*config rm client\.rgw\.strato \$option/)!.1
            for name in removed.split(separator: " ") { gatewayOptions[String(name)] = nil }
            precondition(script.hasSuffix("config assimilate-conf -i /mnt/input"))
            for line in input!.split(separator: "\n").dropFirst() {
                let parts = line.components(separatedBy: " = ")
                gatewayOptions[parts[0]] = gatewayOptions[parts[0]] ?? parts[1]
            }
            inputs["configuration"] = input
            return changes.append("config assimilate-conf")
        }
        if words.starts(with: ["orch", "host", "drain", "stop"]) {
            hosts = hosts.map { ($0.name, $0.address, $0.name == words[4] ? ["_admin"] : $0.labels) }
            for index in osds.indices where osds[index].host == words[4] { osds[index].isQueued = false }
        } else if words.starts(with: ["orch", "host", "drain"]) {
            hosts = hosts.map { ($0.name, $0.address, $0.name == words[3] ? ["_no_schedule"] : $0.labels) }
            for index in osds.indices where osds[index].host == words[3] { osds[index].isQueued = true }
        } else if words.starts(with: ["orch", "host", "rm"]) {
            hosts.removeAll { $0.name == words[3] }
            if words.contains("--offline") { osds.removeAll { $0.host == words[3] } }
        } else if words.starts(with: ["orch", "rm"]), gatewayServices[words[2]] != nil {
            gatewayServices[words[2]] = nil
        } else if words.starts(with: ["orch", "rm"]) {
            disks[String(words[2].dropFirst("osd.strato-".count))] = nil
        } else if words.starts(with: ["orch", "osd", "rm", "stop"]) {
            try change(words[4]) { $0.isQueued = false }
        } else if words.starts(with: ["orch", "osd", "rm"]) {
            try change(words[3]) { ($0.isQueued, $0.keepsID) = (true, words.contains("--replace")) }
        } else if words.starts(with: ["orch", "daemon", "rm"]) {
            // The daemon goes, and what it kept stays.
        } else if words.starts(with: ["osd", "destroy"]) {
            try change(words[2]) { $0.isDestroyed = true }
        } else if words.starts(with: ["crash", "archive"]) {
            crashes.removeAll { $0.timestamp + "_x" == words[2] }
        } else if words.starts(with: ["osd", "purge"]) {
            osds.removeAll { "\($0.id)" == words[2] }
        } else if words == ["mgr", "fail"] {
            // Another one takes over.
        } else if words.starts(with: ["orch", "upgrade", "start"]) {
            upgrade = ["progress": "0/9 daemons upgraded", "message": "", "is_paused": false]
        } else if words == ["orch", "upgrade", "resume"] {
            guard upgrade != nil else { throw CephClusterError.commandFailed("No upgrade in progress") }
            upgrade?["message"] = ""
            upgrade?["is_paused"] = false
        } else if words.starts(with: ["orch", "upgrade", "stop"]) {
            upgrade = nil
        } else if words.starts(with: ["config-key", "set"]) {
            configKeys[words[2]] = words[3]
        } else if words.starts(with: ["config-key", "rm"]) {
            configKeys[words[2]] = nil
        } else if words.starts(with: ["orch", "host", "add"]) {
            guard !unreachable.contains(words[3]) else {
                throw CephClusterError.commandFailed("ceph orch host add failed: can't log in")
            }
            hosts.removeAll { $0.name == words[3] }
            hosts.append((words[3], words[4], words.contains("--labels") ? ["_admin"] : []))
        } else if words.starts(with: ["orch", "apply"]) {
            for text in input!.components(separatedBy: "\n---\n") {
                let spec = try JSONDecoder().decode(CephServiceSpec.self, from: Data(text.utf8))
                let hosts = spec.placement!.hosts!
                if ["rgw", "ingress"].contains(spec.service_type) {
                    let name = "\(spec.service_type).\(spec.service_id!)"
                    let whole = try JSONSerialization.jsonObject(with: Data(text.utf8)) as! [String: Any]
                    gatewayServices[name] = hosts
                    gatewaySettings[name] = whole["spec"] as? [String: Any]
                    changes.append("\(name) on \(hosts.joined(separator: ","))")
                    continue
                }
                changes.append("\(spec.service_type) on \(hosts.joined(separator: ","))")
                if spec.service_type == "mon" {
                    monitors = hosts
                } else {
                    disks[hosts[0]] = spec.spec!.data_devices!.paths!
                    unmanaged.remove(hosts[0])
                }
            }
            return
        } else if words.starts(with: ["orch", "set-unmanaged"]) {
            unmanaged.insert(String(words[2].dropFirst("osd.strato-".count)))
        } else if words.starts(with: ["config", "set", "global", "osd_pool_default_size"]) {
            defaultSize = Int(words[4])!
        } else if words.starts(with: ["config", "set"]) {
            networks = words[4]
        } else if words.starts(with: ["osd", "pool", "create"]) {
            pools[words[3]] = false
            if words[4] == "erasure" { profiles[words[3]] = words[5] } else { sizes[words[3]] = Int(words.last!) }
        } else if words.starts(with: ["osd", "pool", "application", "enable"]) {
            applications[words[4], default: []].append(words[5])
        } else if words.starts(with: ["osd", "erasure-code-profile", "set"]) {
            // Nothing else shows it.
        } else if words.starts(with: ["orch", "restart"]) {
            guard gatewayServices[words[2]] != nil else {
                throw CephClusterError.commandFailed("No daemons exist under service name")
            }
        } else if words.starts(with: ["osd", "pool", "set"]) {
            sizes[words[3]] = Int(words[5])
        } else if words.starts(with: ["pool", "init"]) {
            pools[words[2]] = true
        } else if words.starts(with: ["namespace", "create"]) {
            namespaces.append(words.last!)
        } else if words.starts(with: ["mon", "set", "auth_allowed_ciphers"]) {
            ciphers = words[3].components(separatedBy: ",")
        } else if words.starts(with: ["health", "mute"]) {
            mutes.append(words[2])
        } else if words.starts(with: ["health", "unmute"]) {
            mutes.removeAll { $0 == words[2] }
        } else if words.starts(with: ["auth", "rm"]) {
            identities[words[2]] = nil
        } else if words.starts(with: ["auth", "import"]) {
            guard ciphers.contains("aes") else { throw CephClusterError.commandFailed("auth import: insecure key") }
            let lines = input!.components(separatedBy: "\n")
            let fields = Dictionary(
                uniqueKeysWithValues: lines.dropFirst().compactMap { line -> (String, String)? in
                    let parts = line.trimmingCharacters(in: .whitespaces).split(separator: "=", maxSplits: 1)
                    guard parts.count == 2 else { return nil }
                    return (
                        parts[0].trimmingCharacters(in: .whitespaces),
                        parts[1].trimmingCharacters(in: CharacterSet(charactersIn: " \""))
                    )
                })
            identities[String(lines[0].dropFirst().dropLast())] = (
                fields["key"]!, ["mon", "mgr", "osd"].reduce(into: [:]) { $0[$1] = fields["caps \($1)"] }
            )
        } else {
            throw CephClusterError.commandFailed("unknown: \(command)")
        }
        changes.append(words.joined(separator: " "))
    }
}
