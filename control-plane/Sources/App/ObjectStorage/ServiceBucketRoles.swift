import Fluent
import Foundation
import SQLKit
import StratoShared
import Vapor

enum ServiceBucketRoles {
    static let upgradeRequired =
        "Upgrade and reconnect the gateway agent for service bucket roles. Changes, including revocations, may not have reached the gateway."

    /// An offer alone is insufficient when an older replica accepted this session.
    static func supported(manager: UUID?, site: UUID, on db: any Database) async throws -> Bool {
        guard let manager else { return false }
        let required = [AgentProtocolCompatibility.objectStorage, AgentProtocolCompatibility.serviceBucketRoles]
        let row = try await db.requireSQL().raw(
            """
            SELECT id FROM agents WHERE id = \(bind: manager) AND site_id = \(bind: site)
              AND protocol_session_id = inventory_session_id AND administratively_offline = FALSE
              AND protocol_capabilities::jsonb @> to_jsonb(\(bind: required)::text[])
              AND protocol_agreed_capabilities::jsonb @> to_jsonb(\(bind: required)::text[])
            """
        ).first()
        return row != nil
    }

    /// Keep the tombstone until a capable gateway confirms policy cleanup.
    static func requireDrained(owner: UUID? = nil, account: UUID? = nil, on db: any Database) async throws {
        let pending = try await db.requireSQL().raw(
            """
            SELECT id FROM service_bucket_roles
            WHERE service_account_id = \(bind: owner)::uuid OR account_id = \(bind: account)::uuid LIMIT 1
            """
        ).first()
        guard pending == nil else {
            throw Abort(.conflict, reason: "Remove service bucket grants and wait for gateway cleanup first")
        }
    }

    /// Policies address buckets by name. After a revoke, the old name must
    /// not be reusable until the gateway confirms the new policy. Rotations
    /// discard the previous list of names, so wait for this account to settle.
    static func requireReleased(_ bucket: ObjectStorageBucket, on db: any Database) async throws {
        let pending = try await db.requireSQL().raw(
            """
            SELECT id FROM service_bucket_roles WHERE account_id = \(bind: bucket.$account.id)
              AND (generation <> observed_generation OR last_error IS NOT NULL OR id IN
                  (SELECT role_id FROM service_bucket_grants WHERE bucket_id = \(bind: bucket.requireID())))
            LIMIT 1
            """
        ).first()
        guard pending == nil else {
            throw Abort(.conflict, reason: "Remove service grants for this bucket and wait for gateway cleanup first")
        }
    }

    /// One statement reads grants and identities together. A registration
    /// removal must never pair an old subject with its replacement role ID.
    struct Row: Decodable {
        let id: UUID
        let account: UUID
        let site: UUID
        let manager: UUID?
        let number: String
        let endpoint: String
        let issuer: String
        let domain: String
        let generation: Int64
        let observed: Int64
        let problem: String?
        let subjects: [String]
        let bucket: UUID?
        let name: String?
        let access: ObjectStorageKeyAccess?

        func identities(issuer current: String?, domain local: String) -> [String] {
            guard issuer == current, domain == local, DesiredObjectRole.supportsIssuer(issuer),
                endpoint.hasPrefix("https://")
            else { return [] }
            return subjects.filter {
                $0.hasPrefix("spiffe://\(local)/") && DesiredObjectRole.supportsSubject($0)
            }
        }
    }

    static func rows(
        gateway: UUID? = nil, owner: UUID? = nil, on db: any Database
    ) async throws -> [[Row]] {
        let rows = try await db.requireSQL().raw(
            """
            SELECT r.id, r.account_id AS account, g.site_id AS site, g.managing_agent_id AS manager, a.account_id AS number,
                   g.endpoint, r.issuer, r.trust_domain AS domain, r.generation,
                   r.observed_generation AS observed, r.last_error AS problem,
                   ARRAY(SELECT w.spiffe_id FROM workload_registrations w
                         WHERE w.service_account_id = r.service_account_id AND w.kind = 'service_account'
                         ORDER BY w.spiffe_id) AS subjects,
                   b.id AS bucket, b.name, x.access
            FROM service_bucket_roles r
            JOIN object_storage_accounts a ON a.id = r.account_id
            JOIN object_storage_gateways g ON g.id = a.gateway_id
            JOIN service_accounts s ON s.id = r.service_account_id AND s.project_id = a.project_id
            LEFT JOIN service_bucket_grants x ON x.role_id = r.id
            LEFT JOIN object_storage_buckets b ON b.id = x.bucket_id AND b.account_id = a.id
                AND b.project_id = s.project_id AND b.gateway_id = g.id
            WHERE (\(bind: gateway)::uuid IS NULL OR g.id = \(bind: gateway))
              AND (\(bind: owner)::uuid IS NULL OR s.id = \(bind: owner))
            ORDER BY r.id, b.name
            """
        ).all(decoding: Row.self)
        return Dictionary(grouping: rows, by: \.id).sorted { $0.key.uuidString < $1.key.uuidString }.map(\.value)
    }

    static func desired(
        gateway: UUID, issuer: String?, domain: String, on db: any Database
    ) async throws -> [UUID: [DesiredObjectRole]] {
        var result: [UUID: [DesiredObjectRole]] = [:]
        for group in try await rows(gateway: gateway, on: db) {
            guard let row = group.first else { continue }
            var role = DesiredObjectRole(
                roleId: row.id, generation: row.generation, spiffeId: nil,
                reads: group.filter { $0.access == .read }.compactMap(\.name),
                writes: group.filter { $0.access == .readWrite }.compactMap(\.name))
            role.serviceAccountSubjects.values = row.identities(issuer: issuer, domain: domain)
            result[row.account, default: []].append(role)
        }
        return result
    }

    /// Both VM and service grants hold the gateway account row while counting.
    static func requireCapacity(_ account: UUID, on db: any Database) async throws {
        let row = try await db.requireSQL().raw(
            """
            SELECT (SELECT count(*) FROM object_storage_roles WHERE account_id = \(bind: account))
                 + (SELECT count(*) FROM service_bucket_roles WHERE account_id = \(bind: account)) AS total
            """
        ).first()
        guard let row, try row.decode(column: "total", as: Int.self) < ObjectStorageRole.maxPerAccount else {
            throw Abort(.conflict, reason: "The project has reached the site's limit of 1,000 bucket roles")
        }
    }

    /// The caller locks the service account first. Never use an API trust's
    /// issuer, audience, subject or additional conditions as a storage grant.
    static func set(
        _ access: ObjectStorageKeyAccess?, owner: ServiceAccount, bucketID: UUID,
        issuer: String?, domain: String, on db: any Database
    ) async throws -> Bool {
        let ownerID = try owner.requireID()
        guard let bucket = try await ObjectStorageBucket.find(bucketID, on: db),
            bucket.$project.id == owner.$project.id,
            try await ObjectStorageAccount.lockRow(bucket.$account.id, on: db),
            let account = try await ObjectStorageAccount.find(bucket.$account.id, on: db),
            account.$project.id == owner.$project.id, account.$gateway.id == bucket.$gateway.id
        else { throw Abort(.notFound, reason: "Bucket not found") }
        let accountID = try account.requireID()
        let locked = try await ObjectStorageBuckets.locked(bucketID, in: db)
        guard locked.$account.id == accountID, locked.$project.id == owner.$project.id else {
            throw Abort(.notFound, reason: "Bucket not found")
        }
        let sql = try db.requireSQL()
        let existing = try await sql.raw(
            """
            SELECT id, issuer, trust_domain FROM service_bucket_roles
            WHERE service_account_id = \(bind: ownerID) AND account_id = \(bind: accountID) FOR UPDATE
            """
        ).first()
        let roleID = try existing?.decode(column: "id", as: UUID.self) ?? UUID()
        if let access {
            try ObjectStorageBuckets.requireStaying(locked)
            guard let issuer, DesiredObjectRole.supportsIssuer(issuer), account.deletionRequestedAt == nil,
                let gateway = try await ObjectStorageGateway.find(account.$gateway.id, on: db),
                gateway.endpoint.hasPrefix("https://"), let manager = gateway.$managingAgent.id,
                try await supported(manager: manager, site: gateway.$site.id, on: db)
            else {
                throw Abort(.conflict, reason: "A service-role capable gateway and HTTPS SPIFFE issuer are required")
            }
            let count = try await subjectCount(ownerID, domain: domain, on: db)
            guard (1...DesiredObjectRole.maxServiceSubjects).contains(count) else {
                throw Abort(.conflict, reason: "Register between 1 and 20 supported local SPIFFE identities first")
            }
            if let existing {
                guard try existing.decode(column: "issuer", as: String.self) == issuer,
                    try existing.decode(column: "trust_domain", as: String.self) == domain
                else { throw Abort(.conflict, reason: "Issuer changed. Remove the old grants first") }
            } else {
                try await requireCapacity(accountID, on: db)
                try await sql.raw(
                    """
                    INSERT INTO service_bucket_roles (id, service_account_id, account_id, issuer, trust_domain)
                    VALUES (\(bind: roleID), \(bind: ownerID), \(bind: accountID), \(bind: issuer), \(bind: domain))
                    """
                ).run()
            }
            guard
                try await sql.raw(
                    """
                    INSERT INTO service_bucket_grants (role_id, bucket_id, access)
                    VALUES (\(bind: roleID), \(bind: bucketID), \(bind: access.rawValue))
                    ON CONFLICT (role_id, bucket_id) DO UPDATE SET access = EXCLUDED.access
                    WHERE service_bucket_grants.access <> EXCLUDED.access RETURNING role_id
                    """
                ).first() != nil
            else { return false }
            let bucketCount = try await sql.raw(
                "SELECT count(*) AS total FROM service_bucket_grants WHERE role_id = \(bind: roleID)"
            ).first()
            guard let bucketCount,
                try bucketCount.decode(column: "total", as: Int.self) <= ObjectStorageKey.maxBuckets
            else {
                throw Abort(.conflict, reason: "Too many buckets for one role")
            }
        } else {
            guard existing != nil,
                try await sql.raw(
                    """
                    DELETE FROM service_bucket_grants WHERE role_id = \(bind: roleID)
                        AND bucket_id = \(bind: bucketID) RETURNING role_id
                    """
                ).first() != nil
            else { return false }
        }
        if existing != nil {
            try await sql.raw(
                """
                UPDATE service_bucket_roles SET generation = generation + 1, last_error = NULL,
                    id = CASE WHEN \(bind: access == nil) THEN gen_random_uuid() ELSE id END
                WHERE id = \(bind: roleID)
                """
            ).run()
        }
        return true
    }

    static func managers(_ owner: UUID, on db: any Database) async throws -> [UUID] {
        let rows = try await db.requireSQL().raw(
            """
            SELECT DISTINCT g.managing_agent_id AS agent FROM service_bucket_roles r
            JOIN object_storage_accounts a ON a.id = r.account_id
            JOIN object_storage_gateways g ON g.id = a.gateway_id
            WHERE r.service_account_id = \(bind: owner) AND g.managing_agent_id IS NOT NULL
            """
        ).all()
        return try rows.map { try $0.decode(column: "agent", as: UUID.self) }
    }

    static func notify(_ owner: UUID, _ req: Request) async {
        for agent in (try? await managers(owner, on: req.db)) ?? [] {
            await req.agentService.ringDesiredStateDoorbell(agentId: agent.uuidString)
        }
    }

    private static func subjectCount(_ owner: UUID, domain: String, on db: any Database) async throws -> Int {
        try await WorkloadRegistration.query(on: db).filter(\.$serviceAccount.$id == owner)
            .filter(\.$kind == .serviceAccount).all(\.$spiffeID)
            .filter { $0.hasPrefix("spiffe://\(domain)/") && DesiredObjectRole.supportsSubject($0) }.count
    }

    /// The service account is locked by change.confirm. Check the inserted row
    /// before rotating roles, so a rejected addition rolls back atomically.
    static func identityAdded(_ subject: String, to owner: UUID, on db: any Database) async throws {
        guard DesiredObjectRole.supportsSubject(subject) else { return }
        let rows = try await db.requireSQL().raw(
            """
            SELECT DISTINCT r.trust_domain FROM service_bucket_roles r
            JOIN service_bucket_grants x ON x.role_id = r.id
            WHERE r.service_account_id = \(bind: owner)
            """
        ).all()
        for row in rows {
            let domain = try row.decode(column: "trust_domain", as: String.self)
            guard subject.hasPrefix("spiffe://\(domain)/") else { continue }
            guard try await subjectCount(owner, domain: domain, on: db) <= DesiredObjectRole.maxServiceSubjects else {
                throw Abort(.conflict, reason: "An account with bucket access can have at most 20 local SPIFFE IDs")
            }
            try await identityChanged(subject, for: owner, on: db)
            return
        }
    }

    /// Rotate only roles whose trust statements can include this subject.
    /// A foreign or unsupported registration does not change local SDK configuration.
    static func identityChanged(_ subject: String, for owner: UUID, on db: any Database) async throws {
        guard DesiredObjectRole.supportsSubject(subject) else { return }
        try await db.requireSQL().raw(
            """
            UPDATE service_bucket_roles SET id = gen_random_uuid(), generation = generation + 1,
                last_error = NULL WHERE service_account_id = \(bind: owner)
                AND starts_with(\(bind: subject), 'spiffe://' || trust_domain || '/')
            """
        ).run()
    }

    static func close(_ ids: [UUID], on db: any Database) async throws {
        try await db.requireSQL().raw(
            """
            UPDATE service_bucket_roles SET id = gen_random_uuid(), generation = generation + 1, last_error = NULL
            WHERE id IN (SELECT role_id FROM service_bucket_grants WHERE bucket_id = ANY(\(bind: ids)))
            """
        ).run()
    }

    static func record(_ reports: [ObservedObjectRole], account: UUID, on db: any Database) async throws {
        guard !reports.isEmpty else { return }
        let sql = try db.requireSQL()
        let rows = try await sql.raw(
            "SELECT id FROM service_bucket_roles WHERE account_id = \(bind: account)"
        ).all()
        let serviceIDs = Set(try rows.map { try $0.decode(column: "id", as: UUID.self) })
        for report in reports {
            guard let id = UUID(uuidString: report.roleID), serviceIDs.contains(id) else { continue }
            if !report.hasLastError {
                try await sql.raw(
                    """
                    DELETE FROM service_bucket_roles WHERE id = \(bind: id) AND account_id = \(bind: account)
                        AND generation = \(bind: report.generation)
                        AND NOT EXISTS (SELECT 1 FROM service_bucket_grants WHERE role_id = \(bind: id))
                    """
                ).run()
            }
            try await sql.raw(
                """
                UPDATE service_bucket_roles SET last_error = \(bind: report.optionalLastError),
                    observed_generation = CASE WHEN \(bind: report.hasLastError) THEN observed_generation
                        ELSE generation END
                WHERE id = \(bind: id) AND account_id = \(bind: account) AND generation = \(bind: report.generation)
                    AND (last_error IS DISTINCT FROM \(bind: report.optionalLastError)
                         OR (NOT \(bind: report.hasLastError) AND observed_generation <> generation))
                """
            ).run()
        }
    }
}
