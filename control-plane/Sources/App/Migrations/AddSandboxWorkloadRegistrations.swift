import Fluent
import Foundation
import SQLKit
import Vapor

/// Makes every sandbox an IAM principal, the twin of STR-55's VM work
/// (STR-166): links a `workload_registrations` row to the sandbox whose
/// instance identity it is, and gives every sandbox that predates this
/// migration the registration a sandbox created today gets in its own create
/// transaction.
///
/// One migration rather than the VM pair's two, because the column and the
/// backfill only make sense together and revert together.
///
/// `ON DELETE CASCADE`, not `SET NULL`, for the VM column's reason: the
/// registration exists *because* the sandbox does, and a row outliving it
/// would keep a same-id sandbox out of its own identity.
struct AddSandboxWorkloadRegistrations: AsyncMigration {
    /// The backfill's platform trust domain: `SPIRE_TRUST_DOMAIN` when the
    /// application has loaded its configuration, else the model default.
    let platformTrustDomain: String
    /// `SPIRE_ORG_TRUST_DOMAINS_ENABLED`, off when no configuration is loaded.
    let orgTrustDomainsEnabled: Bool

    init(platformTrustDomain: String? = nil, orgTrustDomainsEnabled: Bool? = nil) {
        self.platformTrustDomain = platformTrustDomain ?? PlatformTrustDomain.current
        self.orgTrustDomainsEnabled = orgTrustDomainsEnabled ?? false
    }

    /// One partial **unique** index: one registration per sandbox, and only
    /// sandbox-owned rows indexed (`AddVMToWorkloadRegistration` explains both
    /// halves). Declared here so tests can read it back off the schema.
    static let indexes: [(name: String, definition: String)] = [
        (
            "idx_workload_registrations_sandbox_id",
            "workload_registrations (sandbox_id) WHERE sandbox_id IS NOT NULL"
        )
    ]

    /// One row names at most one guest. Without it a row carrying both ids
    /// would be one principal for two guests, and whichever was deleted first
    /// would cascade the other's identity away with it.
    static let singleGuestConstraint = "ck_workload_registrations_single_guest"

    func prepare(on database: Database) async throws {
        guard let sql = database as? SQLDatabase else { return }

        try await sql.raw(
            """
            ALTER TABLE workload_registrations
            ADD COLUMN sandbox_id uuid REFERENCES sandboxes(id) ON DELETE CASCADE,
            ADD CONSTRAINT \(unsafeRaw: Self.singleGuestConstraint)
                CHECK (vm_id IS NULL OR sandbox_id IS NULL)
            """
        ).run()
        // Plain (non-concurrent) creates: Fluent runs migrations inside a
        // transaction, which `CREATE INDEX CONCURRENTLY` cannot join.
        for index in Self.indexes {
            try await sql.raw(
                "CREATE UNIQUE INDEX IF NOT EXISTS \(unsafeRaw: index.name) ON \(unsafeRaw: index.definition)"
            ).run()
        }

        try await backfill(sql: sql, logger: database.logger)
    }

    /// The VM backfill's statement with `sandboxes` in place of `vms`: the
    /// trust domain follows `GuestIdentity.trustDomain`'s runtime rule, read
    /// from the loaded configuration, and the SPIFFE path is
    /// `GuestIdentity.path(forSandbox:)` spelled in SQL (`lower(s.id::text)`).
    private func backfill(sql: any SQLDatabase, logger: Logger) async throws {
        let orgDomainsEnabled = orgTrustDomainsEnabled

        var uri: SQLQueryString = "'spiffe://' || "
        if orgDomainsEnabled {
            uri += "COALESCE(otd.trust_domain, \(bind: platformTrustDomain))"
        } else {
            uri += "\(bind: platformTrustDomain)"
        }
        uri += " || '/sandbox/' || lower(s.id::text)"

        var walk: SQLQueryString = """
            FROM sandboxes s
            LEFT JOIN projects p ON p.id = s.project_id
            LEFT JOIN organizational_units ou ON ou.id = p.organizational_unit_id
            LEFT JOIN organizations org
                   ON org.id = COALESCE(p.organization_id, ou.organization_id)
            """
        if orgDomainsEnabled {
            walk += """

                LEFT JOIN org_trust_domains otd
                       ON otd.organization_id = org.id
                      AND otd.phase = 'active'::org_trust_domain_phase
                      AND otd.org_bundle_pem IS NOT NULL
                """
        }

        let missing: SQLQueryString = """
            WHERE NOT EXISTS (
                      SELECT 1 FROM workload_registrations wr WHERE wr.sandbox_id = s.id)
            """

        // `ON CONFLICT DO NOTHING` skips a squatted `spiffe_id` rather than
        // failing the migration; a migration cannot redraw a sandbox's id the
        // way the create path's retry can, so the diagnostic below makes the
        // skip visible.
        var insert: SQLQueryString = """
            INSERT INTO workload_registrations
                (id, spiffe_id, kind, organization_id, sandbox_id, display_name, created_at)
            SELECT gen_random_uuid(),
                  \u{20}
            """
        insert += uri
        insert += """
            ,
                   'workload'::workload_registration_kind,
                   org.id,
                   s.id,
                   NULL,
                   now()

            """
        insert += walk
        insert += "\n"
        insert += missing
        insert += "\nON CONFLICT DO NOTHING"
        try await sql.raw(insert).run()

        var stragglers: SQLQueryString = "SELECT count(*) OVER () AS stranded, "
        stragglers += uri
        stragglers += " AS spiffe_id\n"
        stragglers += walk
        stragglers += "\n"
        stragglers += missing
        stragglers += "\nLIMIT 10"

        let strandedRows = try await sql.raw(stragglers).all()
        if let first = strandedRows.first {
            let stranded = try first.decode(column: "stranded", as: Int.self)
            let sample = try strandedRows.map { try $0.decode(column: "spiffe_id", as: String.self) }
            logger.warning(
                """
                Some sandboxes could not be given an instance identity: their SPIFFE ID is already \
                registered to another principal. Look each up with \
                GET /api/workload-registrations?spiffeId=<id>, remove the squatting rows, then \
                re-run this migration.
                """,
                metadata: [
                    "sandboxes_without_identity": .stringConvertible(stranded),
                    "sample_spiffe_ids": .array(sample.map { .string($0) }),
                ]
            )
        }
    }

    func revert(on database: Database) async throws {
        guard let sql = database as? SQLDatabase else { return }

        // Delete rather than orphan, for the VM backfill's reason: a row that
        // lost `sandbox_id` but kept its `spiffe_id` would lock that sandbox
        // out of its identity on re-apply. Bindings first, so no grant is left
        // pointing at a principal nothing can resolve (STR-112).
        try await sql.raw(
            """
            DELETE FROM role_bindings
            WHERE principal_type = 'workload'
              AND principal_id IN (SELECT id FROM workload_registrations WHERE sandbox_id IS NOT NULL)
            """
        ).run()
        try await sql.raw("DELETE FROM workload_registrations WHERE sandbox_id IS NOT NULL").run()

        for index in Self.indexes {
            try await sql.raw("DROP INDEX IF EXISTS \(unsafeRaw: index.name)").run()
        }
        try await sql.raw(
            """
            ALTER TABLE workload_registrations
            DROP CONSTRAINT IF EXISTS \(unsafeRaw: Self.singleGuestConstraint),
            DROP COLUMN IF EXISTS sandbox_id
            """
        ).run()
    }
}
