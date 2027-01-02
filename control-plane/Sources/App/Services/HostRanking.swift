import Fluent
import Foundation
import SQLKit
import StratoShared

/// Reads the hosts for a workload in the order a strategy prefers them, a few
/// at a time, so that a placement doesn't load every host (#2270).
///
/// It only decides which hosts are read, and when. The conditions here are ones
/// that `SchedulerService.filterEligibleAgents` asks too, so they leave out only
/// hosts that it would refuse; whether a host is right is still its decision.
struct HostRanking: Sendable {
    enum Order: Sendable {
        case leastLoaded
        case random

        /// Nil for a strategy that has to see every host. Best fit looks for the
        /// fullest host, and a reservation can make any host the fullest. Round
        /// robin counts through the hosts that fit.
        init?(_ strategy: SchedulingStrategy) {
            switch strategy {
            case .leastLoaded: self = .leastLoaded
            case .random: self = .random
            case .bestFit, .roundRobin: return nil
            }
        }
    }

    struct Host: Decodable, Sendable {
        let id: UUID
        /// `SchedulableAgent.overallUtilization`, before reservations.
        let utilization: Double
    }

    let order: Order
    let requirements: VMPlacementRequirements
    /// The owners whose hosts serve the workload's project.
    let scopes: Set<OrganizationScope>
    /// The only hosts that have the workload's storage. Nil for any.
    let storageHosts: [UUID]?

    /// The next hosts, without those in `read`.
    func next(_ count: Int, after read: [UUID], on db: any Database) async throws -> [Host] {
        let position: SQLQueryString = order == .random ? "random()" : "utilization, id"
        return try await db.requireSQL().raw(
            """
            WITH hosts AS (
                SELECT agents.*,
                    agents.manifest_inventory_complete IS NOT FALSE
                        AND (admission.state->>'inventoryComplete')::boolean IS NOT FALSE AS counted,
                    CASE WHEN jsonb_typeof(admission.state->'resources') = 'object'
                        THEN admission.state->'resources' END AS reported,
                    COALESCE(pending.cpu, 0) AS pending_cpu, COALESCE(pending.memory, 0) AS pending_memory,
                    COALESCE(pending.disk, 0) AS pending_disk
                FROM agents
                LEFT JOIN agent_resource_admissions admission ON admission.id = agents.id
                LEFT JOIN LATERAL (
                    SELECT sum((claim->>'cpuMicroUnits')::numeric) AS cpu,
                        sum(COALESCE(claim->>'memoryBytes', claim->>'memory')::numeric) AS memory,
                        sum((claim->>'disk')::numeric) AS disk
                    FROM (
                        SELECT value AS claim FROM jsonb_array_elements(admission.state->'pending')
                        UNION ALL
                        SELECT value->'uncovered' FROM jsonb_array_elements(admission.state->'placements')
                    ) charges
                ) pending ON true
                WHERE \(conditions(read: read))
            ), free AS (
                SELECT id, total_cpu, total_memory, total_disk,
                    CASE WHEN counted THEN GREATEST(0, CASE WHEN reported IS NULL
                        THEN COALESCE(available_cpu_micro_units, available_cpu * 1000000)
                        ELSE COALESCE(
                            (reported->>'availableCPUMicroUnits')::bigint,
                            (reported->>'availableCPU')::bigint * 1000000) END - pending_cpu) ELSE 0 END AS cpu,
                    CASE WHEN counted THEN GREATEST(0, CASE WHEN reported IS NULL
                        THEN available_memory
                        ELSE (reported->>'availableMemory')::bigint END - pending_memory) ELSE 0 END AS memory,
                    CASE WHEN counted THEN GREATEST(0, CASE WHEN reported IS NULL
                        THEN available_disk
                        ELSE (reported->>'availableDisk')::bigint END - pending_disk) ELSE 0 END AS disk
                FROM hosts
            )
            SELECT id,
                CASE WHEN total_cpu > 0
                    THEN (total_cpu - floor(cpu / 1000000.0))::float8 / total_cpu * 0.4 ELSE 0 END
                + CASE WHEN total_memory > 0 THEN (total_memory - memory)::float8 / total_memory * 0.4 ELSE 0 END
                + CASE WHEN total_disk > 0 THEN (total_disk - disk)::float8 / total_disk * 0.2 ELSE 0 END
                    AS utilization
            FROM free
            WHERE cpu >= \(bind: requirements.effectiveCPU)
                AND memory >= \(bind: requirements.minimumMemory)
                AND disk >= \(bind: requirements.disk)
            ORDER BY \(position)
            LIMIT \(bind: count)
            """
        ).all(decoding: Host.self)
    }

    private func conditions(read: [UUID]) -> SQLQueryString {
        var conditions: [SQLQueryString] = [
            "agents.status = \(bind: AgentStatus.online.rawValue)::agent_status",
            "NOT agents.cordoned",
            """
            (agents.organization_id = ANY(\(bind: scopes.compactMap(\.organizationID)))
                OR agents.organizational_unit_id = ANY(\(bind: scopes.compactMap(\.organizationalUnitID))))
            """,
        ]
        if !read.isEmpty { conditions.append("agents.id <> ALL(\(bind: read))") }
        if let storageHosts { conditions.append("agents.id = ANY(\(bind: storageHosts))") }
        if let siteID = requirements.siteID ?? requirements.resourceClass.flatMap({ UUID(uuidString: $0.siteID) }) {
            conditions.append("agents.site_id = \(bind: siteID)")
        }
        if let architecture = requirements.architecture {
            conditions.append("agents.architecture = \(bind: architecture.protocolValue)")
        }
        if requirements.requiresInterVMNetworking
            || (requirements.siteID != nil && requirements.hypervisorType != .appleVirtualization)
        {
            conditions.append("agents.network_capability = \(bind: NetworkCapability.overlay.protocolValue)")
        }
        if requirements.requiresMetadataService { conditions.append("agents.metadata_service_capable") }
        if requirements.requiresSandboxRuntime { conditions.append("agents.sandbox_capable") }
        if requirements.requiresSandboxNetworking { conditions.append("agents.sandbox_networking_capable") }
        if requirements.requiresVTPM { conditions.append("agents.tpm_capable") }
        conditions.append(
            """
            EXISTS (SELECT 1 FROM unnest(agents.hypervisors) hypervisor
                WHERE hypervisor->>'type' = \(bind: requirements.hypervisorType.protocolValue)
                    AND (hypervisor->>'available')::boolean)
            """)
        return conditions.dropFirst().reduce(conditions[0]) { "\($0) AND \($1)" }
    }
}
