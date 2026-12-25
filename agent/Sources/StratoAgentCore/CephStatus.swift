import Foundation
import StratoShared

/// Reads the JSON that Ceph's command line prints.
enum CephOutput {
    /// `ceph status`.
    static func status(_ json: Data) throws -> ObservedCephStatus {
        let output = try decode(Status.self, from: json)
        var status = ObservedCephStatus()
        status.health = health(output.health.status)
        status.checks.values = output.health.checks.sorted { $0.key < $1.key }.filter { $0.value.muted != true }.map {
            CephHealthCheck(code: $0.key, severity: health($0.value.severity), summary: $0.value.summary.message)
        }
        status.monCount = Int64(output.monmap.num_mons)
        status.monQuorumCount = Int64(output.quorum.count)
        status.osdCount = Int64(output.osdmap.num_osds)
        status.osdUpCount = Int64(output.osdmap.num_up_osds)
        status.osdInCount = Int64(output.osdmap.num_in_osds)
        status.capacityBytes = output.pgmap.bytes_total
        status.usedBytes = output.pgmap.bytes_used
        return status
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

    /// `ceph cephadm get-pub-key`, as one line of an `authorized_keys` file.
    static func orchestratorKey(_ text: Data) throws -> String {
        let key = String(decoding: text, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        guard OrchestratorKeyFile.isKey(key) else {
            throw CephClusterError.unexpectedOutput("Ceph didn't print the orchestrator's SSH key")
        }
        return key
    }

    private static func decode<Value: Decodable>(_ type: Value.Type, from json: Data) throws -> Value {
        do {
            return try JSONDecoder().decode(type, from: json)
        } catch {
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
    private struct Status: Decodable {
        struct Health: Decodable {
            struct Check: Decodable {
                struct Summary: Decodable { let message: String }
                let severity: String
                let summary: Summary
                let muted: Bool?
            }
            let status: String
            let checks: [String: Check]
        }
        struct MonMap: Decodable { let num_mons: Int }
        struct OSDMap: Decodable {
            let num_osds: Int
            let num_up_osds: Int
            let num_in_osds: Int
        }
        struct PGMap: Decodable {
            let bytes_total: Int64
            let bytes_used: Int64
        }
        let health: Health
        let quorum: [Int]
        let monmap: MonMap
        let osdmap: OSDMap
        let pgmap: PGMap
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
        let mons: [Mon]
    }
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
