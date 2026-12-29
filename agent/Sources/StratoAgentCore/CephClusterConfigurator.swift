import Crypto
import Foundation
import Logging
import StratoShared

/// Gives a Ceph cluster the hosts, monitors, disks, pool and project identities
/// that the control plane wants (STR-158).
///
/// Ceph keeps all of this itself, so each pass reads what is there and changes
/// only what differs. A host or a disk that the control plane merely doesn't
/// mention stays. One goes only when it is told to (STR-159).
struct CephClusterConfigurator {
    /// What a pass came to.
    struct Outcome {
        var look: CephClusterLook
        /// What Ceph is still busy with. Empty when everything is in place.
        var waits: [String] = []
        /// What couldn't be done, without keeping the rest from being done.
        var problems: [String] = []
        /// Why a host couldn't be added, by its name.
        var hostIssues: [String: String] = [:]
        /// The project identities that work, and those that are still to go, by
        /// name. Nil when that wasn't looked at.
        var clients: [String]?
        /// Nil when that wasn't looked at.
        var work: CephClusterWork?
        var upgrade: ObservedCephUpgrade?
        /// Nil without a gateway, and when that wasn't looked at.
        var objectGateway: ObservedCephObjectGateway?
    }

    /// Health warnings about the older kind of key that project identities use.
    static let expectedWarnings = [
        "AUTH_INSECURE_KEYS_ALLOWED", "AUTH_INSECURE_KEYS_CREATABLE", "AUTH_INSECURE_CLIENT_KEY_TYPE",
    ]
    /// What Ceph warns about when a pool keeps one copy.
    static let singleCopyWarning = "POOL_NO_REDUNDANCY"
    /// The pool that Ceph makes for its manager with the first disk.
    static let managerPool = ".mgr"
    private static let monitorNetworkOption = "public_network"

    let host: any CephClusterHosting
    let fsid: String
    let desired: DesiredCephController
    let logger: Logger

    /// Fails only when the cluster doesn't answer. Whatever else goes wrong is in
    /// the outcome.
    func run() async throws -> Outcome {
        var outcome = Outcome(look: try await look())
        // Nothing can be changed without one.
        guard outcome.look.hasManager else { return outcome }
        var poolIsReady = false
        do {
            let settings = try await CephClusterSettings.read(on: host, fsid: fsid)
            outcome.work = settings.work
            // Also those that are to go, until they have.
            let retired = settings.identities.keys.filter { name in
                name.hasPrefix(DesiredCephClient.namePrefix) && !desired.clients.values.contains { $0.name == name }
            }
            outcome.clients = desired.clients.values.filter { isReady($0, settings) }.map(\.name) + retired
            if try await enrollHosts(&outcome) { outcome.look = try await look() }
            if let pool = desired.optionalPool { try await setDefaultReplicaCount(pool, settings) }
            let placed = try await placeDaemons(settings, on: outcome.look)
            let removed = await removeWhatIsToGo(settings, &outcome)
            await forgetSettledCrashes(settings.work, &outcome)
            await upgrade(settings.work, &outcome)
            guard outcome.look.hasManager else { return outcome }
            if let pool = desired.optionalPool, try await ensurePool(pool, settings, outcome.look) {
                poolIsReady = true
                try await raiseReplicaCount(pool, settings, &outcome)
                try await ensureClients(of: pool, settings, &outcome)
            }
            await keepObjectGateway(settings, poolIsReady: poolIsReady, &outcome)
            if placed || removed || poolIsReady { outcome.look = try await look() }
        } catch {
            outcome.problems.append(Self.describe(error))
        }
        if let wait = waiting(outcome.look, poolIsReady: poolIsReady) { outcome.waits.append(wait) }
        return outcome
    }

    func look() async throws -> CephClusterLook { try await CephClusterLook.take(on: host, fsid: fsid) }

    // MARK: Hosts

    /// Adds the hosts that are missing. Returns whether there were any.
    private func enrollHosts(_ outcome: inout Outcome) async throws -> Bool {
        let known = Dictionary(uniqueKeysWithValues: outcome.look.hosts.map { ($0.hostname, $0) })
        var changed = false
        for wanted in desired.hosts.values {
            let current = known[wanted.hostname]
            // Its monitor's key opens the whole cluster anyway. With the admin
            // keyring, the host can also take over as storage controller.
            let lacksLabel = wanted.runsMonitor && current?.labels.contains("_admin") != true
            let isLeaving = current?.isLeaving == true
            guard current?.addr != wanted.address || lacksLabel || isLeaving else { continue }
            do {
                // It was to leave, and then not anymore.
                if isLeaving {
                    try await host.change(
                        ["ceph", "orch", "host", "drain", "stop", wanted.hostname], input: nil, fsid: fsid)
                }
                try await host.change(
                    ["ceph", "orch", "host", "add", wanted.hostname, wanted.address]
                        + (wanted.runsMonitor ? ["--labels", "_admin"] : []), input: nil, fsid: fsid)
                logger.notice("Added a host to the site's Ceph cluster", metadata: ["host": "\(wanted.hostname)"])
                changed = true
            } catch {
                let reason = Self.describe(error)
                outcome.hostIssues[wanted.hostname] = reason
                outcome.problems.append("\(wanted.hostname) couldn't join: \(reason)")
            }
        }
        return changed
    }

    // MARK: Daemons

    /// Says which hosts run monitors and which disks belong to Ceph. Returns
    /// whether that was news to it.
    private func placeDaemons(_ settings: CephClusterSettings, on look: CephClusterLook) async throws -> Bool {
        let enrolled = Set(look.hosts.map(\.hostname))
        var specs: [CephServiceSpec] = []

        // cephadm starts a monitor only on a host with an address in one of these.
        let networks = Set(desired.hosts.values.map(\.network)).union(settings.monitorNetworks)
        if networks != settings.monitorNetworks {
            try await host.change(
                ["ceph", "config", "set", "mon", Self.monitorNetworkOption, networks.sorted().joined(separator: ",")],
                input: nil, fsid: fsid)
        }

        let monitors = desired.hosts.values.filter(\.runsMonitor).map(\.hostname).sorted()
        // All or none: two monitors are worse than one, because both are needed.
        if !monitors.isEmpty, enrolled.isSuperset(of: monitors),
            settings.services["mon"]?.placement?.hosts?.sorted() != monitors
        {
            specs.append(.monitors(on: monitors))
        }

        for wanted in desired.hosts.values where enrolled.contains(wanted.hostname) {
            let current = settings.services[CephServiceSpec.disksName(on: wanted.hostname)]
            let paths = wanted.devicePaths.values.sorted()
            if paths.isEmpty {
                // Ceph takes no spec without disks. This only keeps it from
                // claiming the old ones again.
                if let current, current.unmanaged != true {
                    try await host.change(
                        ["ceph", "orch", "set-unmanaged", CephServiceSpec.disksName(on: wanted.hostname)],
                        input: nil, fsid: fsid)
                }
            } else if current?.spec?.data_devices?.paths?.sorted() != paths || current?.unmanaged == true {
                specs.append(.disks(paths, on: wanted.hostname))
            }
        }

        guard !specs.isEmpty else { return false }
        let text = try specs.map { String(decoding: try JSONEncoder().encode($0), as: UTF8.self) }
            .joined(separator: "\n---\n")
        try await host.change(
            ["ceph", "orch", "apply", "-i", CephClusterHost.inputPath], input: text + "\n", fsid: fsid)
        return true
    }

    // MARK: Pool

    /// Whether the pool is there to be used.
    private func ensurePool(
        _ pool: DesiredCephPool, _ settings: CephClusterSettings, _ look: CephClusterLook
    ) async throws -> Bool {
        let current = settings.pools[pool.name]
        if current == nil {
            // Every copy goes to another host, so without enough of them the pool
            // would take no writes, and whoever tries one would hang.
            guard look.hostsWithDisks.count >= pool.replicaCount else { return false }
            try await host.change(
                ["ceph", "osd", "pool", "create", pool.name, "--bulk", "--size", "\(pool.replicaCount)"], input: nil,
                fsid: fsid)
            logger.notice("Created the pool for volumes", metadata: ["pool": "\(pool.name)"])
        }
        if current?.application_metadata?["rbd"] == nil {
            try await host.change(["rbd", "pool", "init", pool.name], input: nil, fsid: fsid)
        }
        if pool.replicaCount == 1, !look.mutedChecks.contains(Self.singleCopyWarning) {
            // The operator chose that, and Strato says it. Otherwise the cluster
            // would never be healthy.
            try await host.change(
                ["ceph", "health", "mute", Self.singleCopyWarning, "--sticky"], input: nil, fsid: fsid)
        }
        return true
    }

    /// Before the first disk is there: with it Ceph makes a pool for its manager,
    /// and one host can't hold three copies of that either. When more copies are to
    /// be made, `raiseReplicaCount` sets it at the end.
    private func setDefaultReplicaCount(_ pool: DesiredCephPool, _ settings: CephClusterSettings) async throws {
        let current = settings.defaultReplicaCount ?? 0
        guard current != pool.replicaCount, current > pool.replicaCount || settings.pools[pool.name] == nil else {
            return
        }
        try await setDefaultReplicaCount(pool.replicaCount)
    }

    private func setDefaultReplicaCount(_ count: Int64) async throws {
        try await host.change(
            ["ceph", "config", "set", "global", "osd_pool_default_size", "\(count)"], input: nil, fsid: fsid)
    }

    /// Has Ceph make more copies of what is there. Never fewer. The default stays
    /// behind until all of them are made, which tells that from a cluster that lost
    /// copies later.
    ///
    /// One at a time, because Ceph wants more than half of the copies for a write.
    /// It would take none to a group that has one of three, for as long as it takes
    /// to copy all of it. With one of two it does.
    private func raiseReplicaCount(
        _ pool: DesiredCephPool, _ settings: CephClusterSettings, _ outcome: inout Outcome
    ) async throws {
        let pools =
            [pool.name, Self.managerPool].compactMap { settings.pools[$0] }
            + settings.pools.values.filter(\.holdsObjectCopies).sorted { $0.pool_name < $1.pool_name }
        let isDefaultBehind =
            settings.pools[pool.name] != nil && (settings.defaultReplicaCount ?? 0) < pool.replicaCount
        guard isDefaultBehind || pools.contains(where: { $0.size < pool.replicaCount }) else { return }
        guard outcome.look.hostsWithDisks.count >= pool.replicaCount else {
            outcome.waits.append("waiting for disks on \(pool.replicaCount) hosts")
            return
        }
        // First, so that an interruption leaves the warning and not the silence.
        if outcome.look.mutedChecks.contains(Self.singleCopyWarning) {
            try await host.change(["ceph", "health", "unmute", Self.singleCopyWarning], input: nil, fsid: fsid)
        }
        var isDone = true
        for current in pools {
            var hasAll = true
            if current.size > 1 {
                let groups = try await host.read(
                    [["ceph", "pg", "ls-by-pool", current.pool_name, "--format", "json"]], fsid: fsid)
                hasAll = try CephOutput.hasAllCopies(groups[0], count: current.size)
            }
            if hasAll, current.size >= pool.replicaCount { continue }
            isDone = false
            guard hasAll else { continue }
            let next = "\(current.size + 1)"
            try await host.change(
                ["ceph", "osd", "pool", "set", current.pool_name, "size", next], input: nil, fsid: fsid)
            logger.notice(
                "Ceph makes another copy of everything",
                metadata: ["pool": "\(current.pool_name)", "copies": "\(next)"])
        }
        guard isDone else {
            outcome.waits.append("making \(pool.replicaCount) copies of everything")
            return
        }
        if isDefaultBehind { try await setDefaultReplicaCount(pool.replicaCount) }
    }

    // MARK: Projects

    /// Whether Ceph knows the identity as it should be.
    private func isReady(_ client: DesiredCephClient, _ settings: CephClusterSettings) -> Bool {
        guard let pool = desired.optionalPool, let current = settings.identities[client.name] else { return false }
        return current.keyDigest == Self.digest(client.key)
            && current.caps == DesiredCephClient.capabilities(pool: pool.name, namespace: client.namespace)
    }

    private func ensureClients(
        of pool: DesiredCephPool, _ settings: CephClusterSettings, _ outcome: inout Outcome
    ) async throws {
        let clients = desired.clients.values
        for name in settings.identities.keys.sorted()
        where name.hasPrefix(DesiredCephClient.namePrefix) && !clients.contains(where: { $0.name == name }) {
            try await host.change(["ceph", "auth", "rm", name], input: nil, fsid: fsid)
            outcome.clients?.removeAll { $0 == name }
            logger.notice("Took a project's access to the Ceph cluster away", metadata: ["client": "\(name)"])
        }

        if clients.contains(where: { Self.usesOlderCipher($0.key) }) {
            try await allowOlderCipher(outcome.look)
        }
        let missing = clients.filter { !isReady($0, settings) }
        guard !missing.isEmpty else { return }
        let namespaces = try CephOutput.rbdNamespaces(
            await host.read([["rbd", "namespace", "ls", "--pool", pool.name, "--format", "json"]], fsid: fsid)[0])
        for client in missing {
            if !namespaces.contains(client.namespace) {
                try await host.change(
                    ["rbd", "namespace", "create", "--pool", pool.name, "--namespace", client.namespace], input: nil,
                    fsid: fsid)
            }
            try await host.change(
                ["ceph", "auth", "import", "-i", CephClusterHost.inputPath],
                input: DesiredCephClient.keyring(
                    name: client.name, key: client.key, pool: pool.name, namespace: client.namespace), fsid: fsid)
            outcome.clients?.append(client.name)
            logger.notice("Gave a project access to the Ceph cluster", metadata: ["client": "\(client.name)"])
        }
    }

    static func digest(_ key: String) -> String {
        SHA256.hash(data: Data(key.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    /// Whether a cephx key is one for AES-128, which starts with its type.
    static func usesOlderCipher(_ key: String) -> Bool {
        Data(base64Encoded: key)?.prefix(2) == Data([1, 0])
    }

    /// Whether Ceph warns again about the project identities' keys, or about a
    /// single copy that is wanted.
    func shouldSilence(_ look: CephClusterLook) -> Bool {
        var expected: [String] = []
        if desired.clients.values.contains(where: { Self.usesOlderCipher($0.key) }) {
            expected += Self.expectedWarnings
        }
        if desired.optionalPool?.replicaCount == 1 { expected.append(Self.singleCopyWarning) }
        return look.status.checks.values.contains { expected.contains($0.code) }
    }

    /// Since 20.2.6 a new cluster refuses AES-128 keys (CVE-2025-30156). The
    /// Ceph libraries of the hosts' distribution can't read any other kind yet.
    /// Ceph's own daemons keep their newer keys.
    private func allowOlderCipher(_ look: CephClusterLook) async throws {
        // An older version, which has no other kind, doesn't print the list.
        guard let ciphers = look.allowedCiphers else { return }
        if !ciphers.contains("aes") {
            try await host.change(
                ["ceph", "mon", "set", "auth_allowed_ciphers", (["aes"] + ciphers).joined(separator: ",")], input: nil,
                fsid: fsid)
        }
        // Otherwise the cluster would never be healthy again, and nobody would
        // see when something is really wrong.
        for warning in Self.expectedWarnings where !look.mutedChecks.contains(warning) {
            try await host.change(["ceph", "health", "mute", warning, "--sticky"], input: nil, fsid: fsid)
        }
    }

    // MARK: Progress

    private func waiting(_ look: CephClusterLook, poolIsReady: Bool) -> String? {
        let monitors = desired.hosts.values.count(where: \.runsMonitor)
        if look.status.monQuorumCount < monitors { return "starting monitors" }
        for wanted in desired.hosts.values {
            let present = look.osds.count {
                !$0.isDestroyed && !look.startingOsds.contains($0.id) && $0.optionalHostname == wanted.hostname
            }
            if present < wanted.devicePaths.values.count { return "preparing disks on \(wanted.hostname)" }
        }
        guard let pool = desired.optionalPool, !poolIsReady else { return nil }
        return look.hostsWithDisks.count < pool.replicaCount
            ? "waiting for disks on \(pool.replicaCount) hosts" : "creating the pool"
    }

    static func describe(_ error: any Error) -> String {
        (error as? CephClusterError)?.description ?? error.localizedDescription
    }
}
