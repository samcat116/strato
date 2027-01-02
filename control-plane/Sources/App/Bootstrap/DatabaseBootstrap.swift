import Fluent
import FluentPostgresDriver
import NIOSSL
import Vapor

extension Application {
    /// Configures PostgreSQL, registers the ordered schema history, and runs it
    /// through the control plane's serialized migration runner.
    func bootstrapDatabase() async throws {
        let databaseStatementTimeouts = try configureDatabaseDriver()
        // Fluent attaches model middleware to an existing configuration. Test
        // fixtures already register .psql, but normal startup must do so first.
        databases.middleware.use(UserIdentityMiddleware(), on: .psql)
        registerMigrations()
        try await waitForDatabase()

        // Not `app.autoMigrate()` (STR-183). Fluent's migrator takes no lock and
        // wraps no transaction around a migration and the `_fluent_migrations` row
        // that records it, so concurrent replica boots race the same migration and a
        // crash mid-migration leaves a half-state no later boot can get past.
        // `SchemaMigrator` serializes the phase on a Postgres advisory lock and
        // commits each migration with its log row.
        var schemaMigrationOptions = SchemaMigrator.Options.fromConfiguration(controlPlaneConfiguration)
        schemaMigrationOptions.statementTimeouts = databaseStatementTimeouts
        do {
            try await SchemaMigrator.run(on: self, options: schemaMigrationOptions)
        } catch {
            // In particular, let a legacy MAC collision name every affected NIC
            // before the ledger migration refuses to install only half its safety
            // constraints. Schemas too old to have both interface tables simply
            // make this best-effort diagnostic unavailable.
            try? await MACAddressAudit.warnAboutDuplicates(on: db, logger: logger)
            throw error
        }
    }

    /// Connects to a database that an older version may still be using, and
    /// leaves its schema alone.
    func bootstrapDatabaseWithoutMigrating() async throws {
        _ = try configureDatabaseDriver()
        registerMigrations()
        try await waitForDatabase()
    }

    private func configureDatabaseDriver() throws -> SchemaMigrator.StatementTimeouts? {
        guard environment != .testing else {
            // Testing is already configured with a per-test Postgres database
            // clone in test setup, so do not replace its driver here.
            return nil
        }

        // TLS mode is configurable via DATABASE_TLS (disable|prefer|require) and
        // defaults to `require` outside development, so credentials and data are
        // encrypted whenever Postgres is remote. See issue #56.
        let databaseTLS = try makeDatabaseTLS(
            configuration: controlPlaneConfiguration, logger: logger)
        let statementTimeout = try DatabaseStatementTimeout(
            milliseconds: controlPlaneConfiguration.int(.databaseStatementTimeoutMS))
        let migrationStatementTimeout = try DatabaseStatementTimeout(
            milliseconds: controlPlaneConfiguration.int(.databaseMigrationStatementTimeoutMS))
        let sessionTimeouts = try DatabaseSessionTimeouts(
            lockMilliseconds: controlPlaneConfiguration.int(.databaseLockTimeoutMS),
            idleInTransactionMilliseconds: controlPlaneConfiguration.int(.databaseIdleInTransactionTimeoutMS))
        let statementTimeouts = SchemaMigrator.StatementTimeouts(
            normal: statementTimeout,
            migration: migrationStatementTimeout,
            session: sessionTimeouts
        )
        let databaseConfiguration = SQLPostgresConfiguration(
            hostname: controlPlaneConfiguration.requiredString(.databaseHost),
            port: controlPlaneConfiguration.int(.databasePort),
            username: controlPlaneConfiguration.requiredString(.databaseUsername),
            password: controlPlaneConfiguration.requiredString(.databasePassword),
            database: controlPlaneConfiguration.requiredString(.databaseName),
            tls: databaseTLS
        )
        let eventLoopCount = eventLoopGroup.makeIterator().reduce(into: 0) { count, _ in count += 1 }
        let poolSizing = DatabasePoolSizing(
            poolSize: controlPlaneConfiguration.int(.databasePoolSize), eventLoopCount: eventLoopCount)
        logger.info(
            "Database connection pool configured",
            metadata: [
                "requestedPoolSize": .stringConvertible(poolSizing.poolSize),
                "eventLoops": .stringConvertible(poolSizing.eventLoopCount),
                "connectionsPerEventLoop": .stringConvertible(poolSizing.connectionsPerEventLoop),
                "maximumConnections": .stringConvertible(poolSizing.maximumConnections),
            ]
        )
        logger.info(
            "Database timeouts configured",
            metadata: [
                "servingMilliseconds": .stringConvertible(statementTimeout.milliseconds),
                "migrationMilliseconds": .stringConvertible(migrationStatementTimeout.milliseconds),
                "lockMilliseconds": .stringConvertible(sessionTimeouts.lockMilliseconds),
                "idleInTransactionMilliseconds": .stringConvertible(sessionTimeouts.idleInTransactionMilliseconds),
            ]
        )
        databases.use(
            statementTimeout.applying(
                to: DatabaseConfigurationFactory.postgres(
                    configuration: databaseConfiguration,
                    maxConnectionsPerEventLoop: poolSizing.connectionsPerEventLoop
                ), sessionTimeouts: sessionTimeouts
            ), as: .psql)
        return statementTimeouts
    }

    /// Registers the frozen fresh-install baseline followed by every upgrade
    /// migration. Internal so the baseline policy test can prove the full chain
    /// reaches the reviewed current catalog.
    func registerMigrations() {
        // STR-234 replaces the executable historical chain with the reviewed
        // current-schema baseline. This migration intentionally accepts only a
        // fresh database; see ADR 0009 for the cutover decision.
        migrations.add(CurrentSchemaBaseline())

        registerForwardMigrations()
    }

    /// Registers upgrades that follow the current-schema snapshot. Kept
    /// separate so the schema test can compare the baseline and upgrade paths
    /// in one database without registering the baseline twice.
    func registerForwardMigrations() {

        // STR-28: project-scoped native OVN load balancers, incremental listener
        // and backend membership, external Floating IP attachment, and quota.
        migrations.add(CreateLoadBalancer())
        migrations.add(CreateLoadBalancerListener())
        migrations.add(CreateLoadBalancerBackend())
        migrations.add(AddLoadBalancerCountToResourceQuota())

        // STR-237: fresh, feature-scoped dependency health becomes the authority
        // for new placement while existing workloads remain untouched.
        migrations.add(AddAgentDependencyObservations())

        // STR-64: choose full seed ISO or IMDS-backed NoCloud per VM. Existing
        // rows stay on the full ISO explicitly; this phase does not cut them over.
        migrations.add(AddMetadataSourceToVM())

        // STR-64: an OVN agent may still disable its metadata listener. Persist
        // the explicit registration capability and fail closed until it reports.
        migrations.add(AddAgentMetadataServiceCapability())

        // STR-66: mutable VM tags and plural authorized keys. Existing single-key
        // rows are backfilled without changing what their guests receive.
        migrations.add(AddMutableMetadataToVM())

        // STR-246: the guest-agent opt-in was added to the fresh-schema baseline
        // without an upgrade migration. Repair preserved databases before any VM
        // query can select the required field.
        migrations.add(AddGuestAgentEnabledToVM())
        migrations.add(AddGuestAgentObservationToVM())

        // STR-256: reject oversized IAM names before their unique btree indexes
        // turn caller input into PostgreSQL 54000 and an API 500.
        migrations.add(AddAdministrativeTextLengthConstraints())

        // STR-79: durable captured VM command state with cold output payloads.
        migrations.add(CreateVMCommandExecutions())

        // STR-260: failed recorded commands may expose bounded partial output
        // without inventing a guest exit code.
        migrations.add(AllowPartialVMCommandResults())

        // STR-84: append-only guest command and interactive execution facts.
        migrations.add(AddVMGuestExecutionAudit())

        // STR-154: preserve the attachment case and its coordinates instead of
        // interpreting every agent-owned storage reference as a host path.
        migrations.add(ReplaceVolumeReplicaDatasetPath())

        // STR-156: durable agent-reported physical disk inventory and operator OSD
        // eligibility intent. Missing disks remain rows until their agent is removed.
        migrations.add(CreateStorageDevices())

        // STR-300: Fluent binds `[StorageDeviceUse]` as `text[]`; repair the
        // original `jsonb[]` column so non-empty agent inventories can persist.
        migrations.add(FixStorageDeviceUsesArrayType())

        // STR-288: one fleet-wide ledger owns VM and sandbox NIC MAC uniqueness.
        // Existing addresses are retained exactly; incompatible legacy rows make
        // this migration fail closed with their interface ids.
        migrations.add(CreateMACAddressLedger())

        // STR-33: optional one-per-network stateless ACLs with ordered ingress and
        // egress rules. Existing logical networks intentionally keep no ACL row.
        migrations.add(CreateNetworkACLs())

        // STR-287: keep a per-VM assembly failure visible even though the agent's
        // heartbeat still reports convergence for its last successfully received
        // sync and owns the ordinary convergence-error columns.
        migrations.add(AddDesiredStateAssemblyFailureToVM())

        // STR-289: caller-scoped, expiring replay claims for HTTP mutations. The
        // durable audit event remains permanent; only this deduplication window is
        // swept.
        migrations.add(CreateIdempotencyKeys())

        // Agent enrollment now hands the host one opaque bearer and derives every
        // identity/network value server-side when it is redeemed. Existing rows
        // stay on their issued bootstrap commands; no secret can be backfilled.
        migrations.add(AddAgentEnrollmentBootstrapTokens())

        // STR-155: external Ceph clusters, per-project cephx identities, RBD
        // pools, and a permanent credential-revocation ledger. Local pools and
        // local-volume replica placement are unchanged.
        migrations.add(AddExternalCephStorage())
        migrations.add(AddCephCredentialRevocations())

        // STR-264: distinguish active claims from retry backoff, preserve the
        // enqueue time across mixed-version drop retention, and add the partial
        // queue index used by fair claims and per-subscription shedding.
        migrations.add(AddWebhookDeliveryClaimLease())

        // STR-297: creator references are attribution, not ownership. Deleting a
        // user must never cascade their volumes, snapshots or images away — nor
        // be blocked by an unhandled constraint on the tables that declared no
        // rule.
        migrations.add(MakeCreatorReferencesNullable())

        // VM command execution records a `run` resource event. The Swift enum
        // gained that case before the database check constraint did, so repair
        // both preserved databases and the current-schema baseline.
        migrations.add(AddRunResourceEventMutation())

        // The exact-match registration handshake makes a persisted wire version
        // redundant. Fresh baselines omit it; preserved databases drop it here.
        migrations.add(DropAgentWireProtocolVersion())

        // STR-269: opt-in cache policy plus the agent's exact applied/fallback
        // report. Existing volumes remain conservative.
        migrations.add(AddVolumeBlockPolicy())

        // STR-294: close the desired/observed loop for network topology,
        // security-group ACLs, and per-port membership.
        migrations.add(AddNetworkFabricObservations())

        // STR-266: explicit host PSI/reclaim/swap and per-workload cgroup
        // contention snapshots, sampled outside the heartbeat path.
        migrations.add(AddResourceContentionTelemetry())

        // STR-278: preserve both committed disk availability and the physical
        // filesystem headroom sparse volumes can consume later.
        migrations.add(AddAgentPhysicalFreeDisk())

        // STR-278: placement and quota admission need the guest-visible size
        // encoded by sparse image artifacts, not their stored object bytes.
        migrations.add(AddImageArtifactVirtualSize())

        // STR-292: timestamps written by pre-cluster-clock replicas can be in
        // PostgreSQL's future. Fail them closed until a current report arrives.
        migrations.add(NormalizeLegacyAgentClockTimestamps())

        // Legacy convergence and snapshot-retention deadlines cannot reveal
        // the replica offset that stamped them. Restart their safe runway from
        // PostgreSQL time before database-clock sweeps judge them.
        migrations.add(RebaseLegacyClusterClockDeadlines())

        migrations.add(AddAgentInventorySession())
        migrations.add(CreateVMFleetRuns())
        migrations.add(AddVMFleetPreviewExpiryIndex())
        migrations.add(CreateGuestExecSessionLimits())
        migrations.add(AddAgentAdministrativeOffline())

        // Compute density additions follow the reviewed historical migration prefix.
        migrations.add(AddAgentMemoryAccounting())
        migrations.add(AddWorkloadResourceClasses())
        migrations.add(AddDurableResourceAdmissions())

        // STR-324: bound account identities without rewriting historic values.
        migrations.add(AddUserIdentityLengthConstraints())
        migrations.add(AddSandboxSuspension())
        migrations.add(AddSandboxIdleActivity())
        migrations.add(AddSandboxIdleFences())
        migrations.add(AddAgentUpdateHealthVerification())
        migrations.add(AddVMGuestConfig())
        migrations.add(AddVMGuestConfigEvidence())
        migrations.add(AddAppleVirtualizationBackend())
        migrations.add(RemoveReservedStoragePoolConfiguration())
        migrations.add(AddAgentProtocolSupport())

        // STR-367/368/369: URL imports carry a renewable lease so abandoned
        // work is reclaimed, and object-store cleanup outlives the rows it
        // follows.
        migrations.add(AddImageImportLeasesAndObjectDeletions())

        // STR-378: a fencing token per network-controller tenure, advanced by
        // the database whenever the designation changes.
        migrations.add(AddSiteNetworkControllerEpoch())

        // STR-166: every sandbox is an IAM principal, as every VM is. The
        // backfill uses the configured trust domain, as `GuestIdentity.register`
        // does.
        migrations.add(
            AddSandboxWorkloadRegistrations(
                platformTrustDomain: loadedControlPlaneConfiguration?.requiredString(.spireTrustDomain)))

        // STR-382: how long a checkpoint's memory may hold a live credential.
        migrations.add(AddSandboxSnapshotGuestCredentialExpiry())

        // STR-13: live migrations between agents.
        migrations.add(CreateVMMigrations())

        // STR-424: what an outstanding credential renewal was authorized for.
        migrations.add(AddAgentEnrollmentRenewalScope())

        // STR-426: a system administrator may publish a zone to clients
        // outside the overlay. Existing zones stay private.
        migrations.add(AddInboundToDNSZone())
        // STR-427: serials for the exported zone files.
        migrations.add(CreateDNSZoneSerials())
        // STR-425: an uplink address for each project router at a site.
        migrations.add(CreateSiteUplinkAddresses())
        // STR-433: the uplink settings that a site's hosts share.
        migrations.add(AddSiteUplinkSettings())
        // STR-438: which hosts can be a project's gateway, and which one is.
        migrations.add(AddGatewayHostState())
        // STR-439: moving those routers to the site's shared uplink switch.
        migrations.add(AddUplinkSwitchMoves())
        // STR-447: hosts that exchange routes with each other.
        migrations.add(AddSiteUplinkPeering())
        // STR-448: announcing a network's private subnets at a BGP site.
        migrations.add(AddNetworkAnnouncements())
        // STR-167: guest certificates, the organization roots they chain to, and
        // the placement count that fences them.
        migrations.add(AddGuestCertificateIssuance())
        // STR-172: VMs with Strato's identity daemon.
        migrations.add(AddVMGuestIdentityDaemon())
        // STR-457: a load balancer backend goes away with its VM interface.
        migrations.add(RemoveBackendsWithTheirInterface())
        migrations.add(AddAgentNetworkPorts())
        // STR-160: the images that Ceph pools hold, which new volumes clone.
        migrations.add(CreateCephImageBases())
        // STR-12: putting a volume back to one of its snapshots.
        migrations.add(AddVolumeRestores())
        migrations.add(CreateVolumeSnapshotExports())
        // STR-413: the CPU type of a VM.
        migrations.add(AddVMCPUType())
        // STR-157: Ceph clusters that Strato creates and runs.
        migrations.add(AddManagedCephClusters())
        migrations.add(AddCephClusterMembership())
        migrations.add(AddCephClusterOperations())

        // Partial indexes for the convergence, snapshot-expiry and divergence
        // predicates the maintenance loop evaluates every tick on every
        // replica. Built concurrently; adds no columns.
        migrations.add(AddSweepPredicateIndexes())
        migrations.add(AddAgentGuestCertificateHealth())
        migrations.add(AddSandboxDisk())
        // STR-460: why a mutation failed, kept after its resource settles.
        migrations.add(AddResourceEventFailureReason())
        migrations.add(AddTraceToResourceEvents())
        migrations.add(AddIdentityOwnershipAndInvitations())
        migrations.add(PreserveVolumeCreateSource())
        migrations.add(AddSandboxAssemblyFailure())
        migrations.add(EnforceQuotaNames())
        // STR-579: a suspended sandbox is where it should be.
        migrations.add(CountSuspendedSandboxesAsConverged())
        // STR-584: which project a VM command ran in.
        migrations.add(AddProjectToVMCommandExecutions())
        migrations.add(AddAgentNetworkDatabaseSite())
        // STR-465: labels for access decisions, annotations for everything else.
        migrations.add(AddLabelsAndAnnotations())
        // #2001: machines run commands in VMs too.
        migrations.add(AllowMachineGuestSessions())
        // #2002: policies, which role bindings become part of.
        migrations.add(CreatePolicies())
        migrations.add(AddLabelsToStorageResources())
        // #1913: ranges and addresses that were stored as typed.
        migrations.add(NormalizeStoredNetworkRanges())
        migrations.add(AddLabelsToNetworkResources())
        migrations.add(RecordLabelChanges())
        migrations.add(CreateLabelKeyLocks())
        migrations.add(LockPoliciesLosingNames())
        // #1676: the S3 gateways of sites.
        migrations.add(CreateObjectStorageGateways())
        migrations.add(CreateObjectStorageAccounts())
        migrations.add(CreateObjectStorageBuckets())
        migrations.add(CreateObjectStorageKeys())
        migrations.add(CreateObjectStorageRoles())
        migrations.add(AddObjectStorageUsage())
        migrations.add(AddPrivateObjectStorage())
        migrations.add(AddManagedObjectStorageGateways())
        // #2039: when each policy was last used.
        migrations.add(CreatePolicyUsage())
        // #2009: sign-in takes back only what it gave.
        migrations.add(MarkSignInPolicies())
        // #2007: machines in groups.
        migrations.add(CreateGroupMachines())
        migrations.add(RecordGroupMemberSource())
        migrations.add(MoveSystemAdminsToPolicies())
        // After the history that it adds to.
        migrations.add(AddLabelsToGroups())
        migrations.add(AddLabelsToPolicies())
        migrations.add(BindCLISessionsToKeys())
        // #1961: what setting a host up again would change.
        migrations.add(AddAgentHostSetup())
        migrations.add(MakeNetworkIPv4Optional())
        // #2133: hosts that take no new work, and emptying them.
        migrations.add(AddAgentDrains())
        // #2136: what an update would do to a host.
        migrations.add(AddAgentUpdatePreview())
        migrations.add(CreateServiceAccountOIDCTrusts())
        // #2141: what servers from before policies read.
        migrations.add(DropColumnsOfOlderAccess())
        // #2011: custom roles, guardrails and custom policies.
        migrations.add(DropOlderRules())
        // #2197: names as SCIM sent them.
        migrations.add(AddSCIMProfile())
        // #2200: how a provider takes the client secret.
        migrations.add(AddOIDCTokenEndpointAuthMethods())
        migrations.add(CreateServiceAccountAccessTokens())
        migrations.add(AddSiteNAT64())
        // #2264: whether a host can run the DNS resolver, kept with the host.
        migrations.add(AddAgentResolverReadiness())
        migrations.add(IndexAgentListOrder())
        // #2249: why a VM has no credentials for its buckets.
        migrations.add(AddBucketCredentialsProblem())
        // #2222: when each address of a network was given back.
        migrations.add(RecordReleasedAddresses())
        migrations.add(AddGatewayHandoff())
        // #2274: which agents have proven a version.
        migrations.add(AddAgentVerifiedVersion())
        migrations.add(AddDecisionLogItemCount())
    }
}
