import Crypto
import Fluent
import Foundation
import SQLKit
import StratoShared

/// The observations of one agent that changed nothing the last time, so that the
/// next report can leave those resources alone.
///
/// Most of a report repeats the one before. Applying an entry takes a
/// transaction with a row lock and several reads, for a result that is known in
/// advance: an observation that was applied to a settled row changes nothing when
/// it is applied to that same row again.
///
/// Never the source of truth. An entry counts only for the exact row versions
/// that PostgreSQL returned for this report, so any write to the resource, or to
/// a row that its observation is judged by, sends it through the ordinary path
/// again. Losing an entry costs one ordinary apply.
struct SettledObservations: Sendable {
    struct Key: Hashable, Sendable {
        let kind: WorkloadKind
        let id: UUID
    }

    struct Entry: Sendable {
        var version: InventoryVersions.Version
        let digest: Data
        /// Nil for everything but VMs.
        var telemetry: VMTelemetry?
    }

    private(set) var entries: [Key: Entry] = [:]

    mutating func settle(_ key: Key, _ entry: Entry?) { entries[key] = entry }

    mutating func keep(only versions: InventoryVersions) {
        entries = entries.filter { versions.rows[$0.key] != nil }
    }

    // MARK: - What an observation says

    /// Everything about a VM that its convergence is judged by. The telemetry is
    /// left out, except for whether there is any: a stopped guest without it
    /// loses what it reported before.
    ///
    /// The boot volume only counts for a report that lists volumes.
    static func digest(of observed: ObservedVMState, withVolumes: Bool) throws -> Data {
        var facts = observed
        facts.clearResourceTelemetry()
        facts.clearAccountedCpuMicroUnits()
        facts.clearAccountedMemoryBytes()
        facts.clearBucketCredentialsProblem()
        if facts.hasMemoryStats { facts.memoryStats = VMMemoryStats() }
        if facts.hasGuestAgentObservation { facts.guestAgentObservation = GuestAgentObservation() }
        if facts.hasGuestIdentityObservation { facts.guestIdentityObservation = GuestIdentityObservation() }
        return Data(SHA256.hash(data: try facts.serializedData() + [withVolumes ? 1 : 0]))
    }

    static func digest(of observed: ObservedVolumeState) throws -> Data {
        var facts = observed
        facts.clearIoObservedRate()
        facts.clearAccountedDiskBytes()
        return Data(SHA256.hash(data: try facts.serializedData()))
    }

    static func digest(of observed: ObservedSnapshotState) throws -> Data {
        Data(SHA256.hash(data: try observed.serializedData()))
    }

    // MARK: - Which rows are settled

    /// Called after the observation was applied, in the same transaction. Only a
    /// row with nothing outstanding qualifies: everything that has a deadline, an
    /// error or a next step keeps being judged on every report.
    static func settles(_ vm: VM, _ observed: ObservedVMState) -> Bool {
        isSettled(vm) && vm.guestConfig?.isEmpty != false
            && !observed.hasConvergencePhase && !observed.hasLastError
            && observed.observedGeneration == vm.generation && observed.status == vm.status
    }

    static func settles(_ volume: Volume, _ observed: ObservedVolumeState) -> Bool {
        isSettled(volume) && volume.restoreSnapshotID == nil && volume.sourceExportID == nil
            && observed.present && !observed.hasConvergencePhase && !observed.hasLastError
            && observed.observedGeneration == volume.generation
    }

    static func settles<A: SnapshotArtifactResource>(_ artifact: A, _ observed: ObservedSnapshotState) -> Bool {
        isSettled(artifact) && observed.present && !observed.hasConvergencePhase && !observed.hasLastError
            && observed.observedGeneration == artifact.generation
    }

    private static func isSettled<R: FinalizableResource>(_ resource: R) -> Bool {
        resource.isConverged && !resource.isTerminating && resource.convergenceDeadline == nil
            && resource.convergencePhase == nil && resource.lastError == nil
    }
}

// MARK: - Row versions

/// Which row versions PostgreSQL holds for everything that is placed on an agent,
/// read in one statement at the start of a report.
struct InventoryVersions: Sendable {
    /// `xmin` names the transaction that wrote a row version, so it differs after
    /// every write. It can't be compared for order, only for equality.
    struct Version: Equatable, Sendable {
        var row: String
        /// Everything else that the observation is judged by: a VM's NICs, guest
        /// addresses and boot volume, a volume's replicas and pool.
        let dependencies: String
    }

    struct Row: Sendable {
        let version: Version
        /// The VM that a volume is attached to.
        let vmID: UUID?
    }

    let rows: [SettledObservations.Key: Row]

    func ids(_ kind: WorkloadKind) -> Set<UUID> {
        Set(rows.keys.lazy.filter { $0.kind == kind }.map(\.id))
    }

    private struct Record: Decodable {
        let kind: String
        let id: UUID
        let version: String
        let dependencies: String
        let vm_id: UUID?
    }

    static let kinds: [String: WorkloadKind] = [
        "vm": .vm, "sandbox": .sandbox, "volume": .volume, "volume_snapshot": .volumeSnapshot,
        "vm_snapshot": .vmCheckpoint, "sandbox_snapshot": .sandboxSnapshot,
    ]

    /// The Ceph columns are compared by value. A cluster's row also holds its
    /// usage, which is written all the time.
    static func read(onAgent agentID: String, on db: any Database) async throws -> InventoryVersions {
        let records = try await db.requireSQL().raw(
            """
            SELECT 'vm' AS kind, v.id, v.xmin::text AS version, concat_ws('/',
                    COALESCE((SELECT string_agg(n.id::text || ':' || n.xmin::text, ',' ORDER BY n.id)
                        FROM vm_network_interfaces n WHERE n.vm_id = v.id), ''),
                    COALESCE((SELECT string_agg(a.id::text || ':' || a.xmin::text, ',' ORDER BY a.id)
                        FROM vm_network_interfaces n JOIN vm_interface_observed_addresses a ON a.interface_id = n.id
                        WHERE n.vm_id = v.id), ''),
                    COALESCE((SELECT string_agg(b.id::text || ':' || b.xmin::text, ',' ORDER BY b.id)
                        FROM volumes b WHERE b.vm_id = v.id AND b.type = 'boot'), '')) AS dependencies,
                NULL::uuid AS vm_id
            FROM vms v WHERE v.hypervisor_id = \(bind: agentID)
            UNION ALL
            SELECT 'sandbox', s.id, s.xmin::text, '', NULL FROM sandboxes s WHERE s.hypervisor_id = \(bind: agentID)
            UNION ALL
            SELECT 'volume', d.id, d.xmin::text, concat_ws('/',
                    COALESCE((SELECT string_agg(r.id::text || ':' || r.xmin::text, ',' ORDER BY r.id)
                        FROM volume_replicas r WHERE r.volume_id = d.id), ''),
                    COALESCE((SELECT row(p.id, p.mode, p.ceph_pool_name, p.ceph_namespace, c.id, c.mon_endpoints,
                            a.id, a.client_name, a.cluster_id, a.keyring_secret_ref)::text
                        FROM storage_pools p LEFT JOIN ceph_clusters c ON c.id = p.ceph_cluster_id
                        LEFT JOIN ceph_project_accesses a ON a.id = p.ceph_project_access_id
                        WHERE p.id = d.pool_id), '')),
                d.vm_id
            FROM volumes d
            WHERE d.id IN (SELECT volume_id FROM volume_replicas WHERE agent_id = \(bind: agentID))
                OR d.reconciler_agent_id = \(bind: agentID)
            UNION ALL
            SELECT 'volume_snapshot', s.id, s.xmin::text, '', NULL
            FROM volume_snapshots s WHERE s.agent_id = \(bind: agentID)
            UNION ALL
            SELECT 'vm_snapshot', s.id, s.xmin::text, '', NULL
            FROM vm_snapshots s WHERE s.agent_id = \(bind: agentID)
            UNION ALL
            SELECT 'sandbox_snapshot', s.id, s.xmin::text, '', NULL
            FROM sandbox_snapshots s WHERE s.agent_id = \(bind: agentID)
            """
        ).all(decoding: Record.self)
        return InventoryVersions(
            rows: Dictionary(
                records.compactMap { record in
                    kinds[record.kind].map {
                        (
                            SettledObservations.Key(kind: $0, id: record.id),
                            Row(
                                version: Version(row: record.version, dependencies: record.dependencies),
                                vmID: record.vm_id)
                        )
                    }
                }, uniquingKeysWith: { first, _ in first }))
    }

    /// The version that the caller's own transaction leaves behind. Exact only
    /// while that transaction holds the row's lock.
    static func current<R: Model>(of resource: R, on tx: any Database) async throws -> String?
    where R.IDValue == UUID {
        try await tx.requireSQL().raw(
            "SELECT xmin::text AS version FROM \(ident: R.schema) WHERE id = \(bind: try resource.requireID())"
        ).first(decoding: RowVersion.self)?.version
    }

    private struct RowVersion: Decodable { let version: String }
}

// MARK: - Telemetry of settled VMs

/// The part of a VM's row that changes on nearly every report without meaning
/// anything for its convergence, as the row holds it.
struct VMTelemetry: Sendable {
    private var resources: WorkloadResourceTelemetry?
    private var memory: VMMemoryStats?
    private var guestAgent: GuestAgentObservation?
    private var guestIdentity: GuestIdentityObservation?
    private let guestAgentEnabled: Bool
    private let guestIdentityEnabled: Bool

    init(_ vm: VM) {
        resources = vm.resourceTelemetry
        guestAgent = vm.guestAgentObservation
        guestIdentity = vm.guestIdentityObservation
        guestAgentEnabled = vm.guestAgentEnabled
        guestIdentityEnabled = vm.guestIdentityEnabled
        guard
            vm.guestMemoryTotalBytes != nil || vm.guestMemoryAvailableBytes != nil
                || vm.guestMemoryBalloonActualBytes != nil
        else { return }
        var stats = VMMemoryStats()
        stats.optionalTotalBytes = vm.guestMemoryTotalBytes
        stats.optionalAvailableBytes = vm.guestMemoryAvailableBytes
        stats.optionalBalloonActualBytes = vm.guestMemoryBalloonActualBytes
        memory = stats
    }

    /// One VM's new telemetry. What is nil stays as it is in the row.
    struct Change: Encodable, Sendable {
        let id: UUID
        let version: String
        var resources: WorkloadResourceTelemetry?
        var memory: Memory?
        var guestAgent: GuestAgentObservation?
        var guestIdentity: GuestIdentityObservation?

        struct Memory: Encodable, Sendable {
            let total: Int64?
            let available: Int64?
            let balloon: Int64?
        }

        var isEmpty: Bool { resources == nil && memory == nil && guestAgent == nil && guestIdentity == nil }
    }

    /// Takes in a settled VM's observation by the rules of `applyObservedVMState`
    /// and returns what has to be written. Nil when the row says it all already.
    mutating func adopt(_ observed: ObservedVMState, id: UUID, version: String) -> Change? {
        var change = Change(id: id, version: version)
        if let new = observed.optionalResourceTelemetry, new != resources {
            resources = new
            change.resources = new
        }
        if let new = observed.optionalMemoryStats,
            new.optionalTotalBytes != memory?.optionalTotalBytes
                || new.optionalAvailableBytes != memory?.optionalAvailableBytes
                || new.optionalBalloonActualBytes != memory?.optionalBalloonActualBytes
        {
            memory = new
            change.memory = .init(
                total: new.optionalTotalBytes, available: new.optionalAvailableBytes,
                balloon: new.optionalBalloonActualBytes)
        }
        if guestAgentEnabled, observed.status == .running, let new = observed.optionalGuestAgentObservation,
            new.checkedAt.date > (guestAgent?.checkedAt.date ?? .distantPast)
        {
            guestAgent = new
            change.guestAgent = new
        }
        if guestIdentityEnabled, observed.status == .running, let new = observed.optionalGuestIdentityObservation,
            ObservedStateApplier.replaces(guestIdentity, with: new)
        {
            guestIdentity = new
            change.guestIdentity = new
        }
        return change.isEmpty ? nil : change
    }

    private static let batchSize = 200

    /// Writes the telemetry of many VMs with one statement per batch. Returns the
    /// new row version of each VM that it reached.
    ///
    /// A VM whose row has another version by now is left out, as is one that
    /// another transaction has locked. Not waiting for a lock also means that the
    /// rows locked here can't be part of a deadlock.
    static func write(
        _ changes: [Change], at instant: ClusterInstant, on db: any Database
    ) async throws -> [UUID: String] {
        struct Written: Decodable {
            let id: UUID
            let version: String
        }
        let sql = try db.requireSQL()
        var versions: [UUID: String] = [:]
        for start in stride(from: 0, to: changes.count, by: batchSize) {
            let batch = try JSONEncoder().encode(Array(changes[start..<min(start + batchSize, changes.count)]))
            let written = try await sql.raw(
                """
                WITH new AS MATERIALIZED (
                    SELECT (value->>'id')::uuid AS id, value->>'version' AS version, value->'resources' AS resources,
                        value->'memory' AS memory, value->'guestAgent' AS guest_agent,
                        value->'guestIdentity' AS guest_identity
                    FROM jsonb_array_elements(\(bind: String(decoding: batch, as: UTF8.self))::jsonb)
                ), free AS MATERIALIZED (
                    SELECT vms.id FROM vms JOIN new ON new.id = vms.id AND new.version = vms.xmin::text
                    FOR NO KEY UPDATE OF vms SKIP LOCKED
                )
                UPDATE vms SET
                    resource_telemetry = COALESCE(new.resources, vms.resource_telemetry),
                    resource_telemetry_received_at = CASE WHEN new.resources IS NULL
                        THEN vms.resource_telemetry_received_at ELSE \(bind: instant.date) END,
                    guest_memory_total_bytes = CASE WHEN new.memory IS NULL
                        THEN vms.guest_memory_total_bytes ELSE (new.memory->>'total')::bigint END,
                    guest_memory_available_bytes = CASE WHEN new.memory IS NULL
                        THEN vms.guest_memory_available_bytes ELSE (new.memory->>'available')::bigint END,
                    guest_memory_balloon_actual_bytes = CASE WHEN new.memory IS NULL
                        THEN vms.guest_memory_balloon_actual_bytes ELSE (new.memory->>'balloon')::bigint END,
                    guest_memory_stats_at = CASE WHEN new.memory IS NULL
                        THEN vms.guest_memory_stats_at ELSE \(bind: instant.date) END,
                    guest_agent_observation = COALESCE(new.guest_agent, vms.guest_agent_observation),
                    guest_identity_observation = COALESCE(new.guest_identity, vms.guest_identity_observation)
                FROM new JOIN free ON free.id = new.id
                WHERE vms.id = new.id
                RETURNING vms.id, vms.xmin::text AS version
                """
            ).all(decoding: Written.self)
            for row in written { versions[row.id] = row.version }
        }
        return versions
    }
}
