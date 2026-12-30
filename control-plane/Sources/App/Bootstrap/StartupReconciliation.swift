import Fluent
import Vapor

extension Application {
    /// Reconciles code-owned registries and durable derived state after schema
    /// migration and before the process becomes ready.
    func reconcileStartupState() async throws {
        // The migration makes new collisions structurally impossible. Keep the
        // audit on every boot as defense against a manually damaged/mis-recorded
        // schema and as an explicit zero-valued health metric.
        try await MACAddressAudit.warnAboutDuplicates(on: db, logger: logger)

        // STR-186 prevents new tenant IPv6 subnets from overlapping the ULA space
        // used by metadata and per-network resolvers. Existing rows cannot be
        // renumbered safely in place, so name every collision at each startup until
        // its operator remediates it.
        try await NetworkServiceSpaceAudit.warnAboutCollidingNetworks(on: db, logger: logger)

        // Every role binding belongs to a policy (#2002). Tests that need it call
        // it themselves.
        if environment != .testing {
            try await PolicyLinker.linkBindings(on: db, logger: logger)
        }

        try await reconcileCedarPolicySet()

        // Audit all recoverable stored secrets and seal plaintext/previous-key rows
        // to the primary. The pass is an every-boot convergence boundary, not a
        // one-shot migration: it validates already-primary ciphertext too, records
        // unknown rows for readiness/metrics, and refuses ciphertext-without-key.
        try await secretsEncryption.encryptStoredSecrets(on: db, logger: logger)

        // Initialize the WebAuthn decoy credential key (generates if not exists),
        // so the first login begin doesn't pay the generate-and-store round trip.
        _ = try await DecoyKeyService.getKey(from: self)
    }

    private func reconcileCedarPolicySet() async throws {
        // IAM phase 2: track the policy-set version, before anything can change
        // policy. Under `.testing` the periodic
        // re-read would outlive the test's application, and the tests that care
        // drive the cache directly.
        //
        // IAM phase 3 (#480): the compiled Cedar policy set hangs off the version
        // watch, level-triggered so a failed rebuild retries on the periodic
        // re-read. The listener registers first so the watch's initial refresh
        // performs the boot-time build.
        //
        // Since cutover (#482) the compiled set is the authoritative decision
        // path, so `.testing` needs it too. Register the refresh listener and
        // drive its initial refresh without starting the background watch:
        // endpoint tests then exercise the same synchronous local rebuild that
        // policy writes announce in production, while no periodic task outlives
        // the test application.
        if environment != .testing {
            await startCedarPolicySetCache()
            await startPolicySetVersionWatch()
        } else {
            await startCedarPolicySetCache()
            await policySetVersion.refresh(on: db)
        }
    }
}
