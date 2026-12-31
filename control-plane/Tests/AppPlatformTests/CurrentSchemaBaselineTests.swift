import AppTestSupport
import Fluent
import Foundation
import SQLKit
import Testing
import Vapor

@testable import App

@Suite("Current schema baseline", .serialized, .postgresFixture)
struct CurrentSchemaBaselineTests {
    private static let expectedCatalogMD5 = "4164eef002a4bb3f9e26e0738d27bc06"
    // #1440 adds vm_fleet_runs (eight columns, primary key/constraint),
    // its queue index, and the VM tag GIN index. The frozen baseline stays fixed.
    private static let expectedPreFleetCatalogMD5 = "f719976e5b1c327d005f411e78e38144"
    private static let expectedFleetCatalogMD5 = "39c7c80bcc0b73465f941a6bd5cdc9a1"
    // Session admission adds two tables; preview retention adds one partial
    // (deadline, id) index; administrative revocation adds one agents column.
    // Compute adds net accounting, class snapshots/ledgers, and one durable admission table.
    // Account identity validation adds three checks after the compute migrations.
    // STR-333 adds four nullable update-verification fields on agents.
    // STR-92 adds four nullable guest intent/evidence/generation columns and a mutation value.
    // The combined catalog was measured from PostgreSQL, not inferred from migration text.
    // Historical catalogs and the frozen baseline remain
    // independently asserted below.
    private static let expectedPreAppleCatalogMD5 = "e5bfa799794134caa550f4ae9dec1884"
    // Apple Virtualization expands only ck_vms_hypervisor_type_enum. Measured
    // on PostgreSQL and independently checked by the migration round trip below.
    private static let expectedPrePoolCleanupCatalogMD5 = "8287eceaa2414b3e58b08809ffb74c9f"

    private static func revertOutsideOIDC(on database: any Database) async throws {
        try await AddSiteNAT64().revert(on: database)
        try await CreateServiceAccountAccessTokens().revert(on: database)
        try await AddOIDCTokenEndpointAuthMethods().revert(on: database)
        try await AddSCIMProfile().revert(on: database)
        try await DropOlderRules().revert(on: database)
        try await DropColumnsOfOlderAccess().revert(on: database)
        try await CreateServiceAccountOIDCTrusts().revert(on: database)
    }

    @Test("A fresh database reaches the reviewed schema from one migration")
    func freshDatabaseMatchesReviewedCatalog() async throws {
        let app = try await Application.makeForBareDatabaseTesting()
        do {
            app.migrations.add(CurrentSchemaBaseline())
            try await app.autoMigrate()

            let logs = try await MigrationLog.query(on: app.db).all()
            #expect(logs.map(\.name) == [CurrentSchemaBaseline().name])
            #expect(try await User.query(on: app.db).count() == 0)
            #expect(try await StoragePool.query(on: app.db).count() == 1)
            #expect(try await StoragePool.defaultPool(on: app.db).name == StoragePool.defaultPoolName)

            let sql = try #require(app.db as? any SQLDatabase)
            let fluentEnumRows = try await sql.raw("SELECT id FROM _fluent_enums").all()
            #expect(fluentEnumRows.count == 12)

            let counts = try await catalogCounts(on: app.db)
            #expect(counts.tables == 70)
            #expect(counts.columns == 916)
            #expect(counts.constraints == 321)
            #expect(counts.indexes == 216)
            #expect(counts.enums == 3)
            #expect(counts.triggers == 3)
            #expect(counts.functions == 2)

            let catalogMD5 = try await catalogMD5(on: app.db)
            #expect(catalogMD5 == Self.expectedCatalogMD5)
        } catch {
            try? await app.shutdownForTesting()
            throw error
        }
        try await app.shutdownForTesting()
    }

    @Test("The frozen baseline plus the complete forward chain reaches the reviewed current schema")
    func completeForwardChainReachesCurrentSchema() async throws {
        let app = try await Application.makeForBareDatabaseTesting()
        do {
            app.migrations.add(CurrentSchemaBaseline())
            try await app.autoMigrate()
            let baselineMD5 = try await catalogMD5(on: app.db)
            let baselineCounts = try await catalogCounts(on: app.db)

            app.registerForwardMigrations()
            try await app.autoMigrate()
            let upgradedMD5 = try await catalogMD5(on: app.db)
            let upgradedCounts = try await catalogCounts(on: app.db)

            #expect(baselineMD5 == Self.expectedCatalogMD5)
            // Keep reviewed historical catalogs independent of later protocol
            // metadata, image storage durability, the STR-378 controller epoch,
            // STR-166 sandbox registrations, the STR-382 credential expiry, the
            // STR-13 live migrations, the STR-424 renewal scope, the STR-426
            // inbound DNS setting, the STR-427 zone serials, the STR-425 uplink
            // addresses, the STR-433 uplink settings, the STR-438 gateway state,
            // the STR-439 uplink switch moves, the STR-447 peering, the STR-448
            // network announcements, the STR-167 guest certificates, the STR-172
            // identity daemon, the STR-457 backend delete rule, the network ports
            // of hosts, the STR-160 Ceph image bases, the STR-12 volume restores
            // and snapshot exports, the STR-413 CPU type, the STR-157 managed Ceph
            // clusters, the STR-158 members of theirs, the STR-159 operations, the
            // sweep predicate indexes, the certificate health of hosts, the size of a
            // sandbox's disk, the STR-460 failure reasons, the STR-463 traces, the
            // site of a host's OVN database and the STR-465 labels.
            try await Self.revertOutsideOIDC(on: app.db)
            try await AddAgentUpdatePreview().revert(on: app.db)
            try await AddAgentDrains().revert(on: app.db)
            try await MakeNetworkIPv4Optional().revert(on: app.db)
            try await AddAgentHostSetup().revert(on: app.db)
            try await BindCLISessionsToKeys().revert(on: app.db)
            try await AddLabelsToPolicies().revert(on: app.db)
            try await AddLabelsToGroups().revert(on: app.db)
            try await MoveSystemAdminsToPolicies().revert(on: app.db)
            try await RecordGroupMemberSource().revert(on: app.db)
            try await CreateGroupMachines().revert(on: app.db)
            try await CreatePolicyUsage().revert(on: app.db)
            try await AddManagedObjectStorageGateways().revert(on: app.db)
            try await AddPrivateObjectStorage().revert(on: app.db)
            try await AddObjectStorageUsage().revert(on: app.db)
            try await CreateObjectStorageRoles().revert(on: app.db)
            try await CreateObjectStorageKeys().revert(on: app.db)
            try await CreateObjectStorageBuckets().revert(on: app.db)
            try await CreateObjectStorageAccounts().revert(on: app.db)
            try await CreateObjectStorageGateways().revert(on: app.db)
            try await CreateLabelKeyLocks().revert(on: app.db)
            try await RecordLabelChanges().revert(on: app.db)
            try await AddLabelsToNetworkResources().revert(on: app.db)
            try await AddLabelsToStorageResources().revert(on: app.db)
            try await CreatePolicies().revert(on: app.db)
            try await AllowMachineGuestSessions().revert(on: app.db)
            try await AddLabelsAndAnnotations().revert(on: app.db)
            try await AddAgentNetworkDatabaseSite().revert(on: app.db)
            try await AddProjectToVMCommandExecutions().revert(on: app.db)
            try await CountSuspendedSandboxesAsConverged().revert(on: app.db)
            try await EnforceQuotaNames().revert(on: app.db)
            try await AddSandboxAssemblyFailure().revert(on: app.db)
            try await PreserveVolumeCreateSource().revert(on: app.db)
            let invitations = AddIdentityOwnershipAndInvitations()
            try await invitations.revert(on: app.db)
            let requestTraces = AddTraceToResourceEvents()
            try await requestTraces.revert(on: app.db)
            let failureReason = AddResourceEventFailureReason()
            try await failureReason.revert(on: app.db)
            let sandboxDisk = AddSandboxDisk()
            try await sandboxDisk.revert(on: app.db)
            let certificateHealth = AddAgentGuestCertificateHealth()
            try await certificateHealth.revert(on: app.db)
            let sweepIndexes = AddSweepPredicateIndexes()
            try await sweepIndexes.revert(on: app.db)
            let cephOperations = AddCephClusterOperations()
            try await cephOperations.revert(on: app.db)
            let cephMembership = AddCephClusterMembership()
            try await cephMembership.revert(on: app.db)
            let managedCeph = AddManagedCephClusters()
            try await managedCeph.revert(on: app.db)
            let cpuType = AddVMCPUType()
            try await cpuType.revert(on: app.db)
            let snapshotExports = CreateVolumeSnapshotExports()
            try await snapshotExports.revert(on: app.db)
            let volumeRestores = AddVolumeRestores()
            try await volumeRestores.revert(on: app.db)
            let imageBases = CreateCephImageBases()
            try await imageBases.revert(on: app.db)
            let networkPorts = AddAgentNetworkPorts()
            try await networkPorts.revert(on: app.db)
            let backendCascade = RemoveBackendsWithTheirInterface()
            try await backendCascade.revert(on: app.db)
            let identityDaemon = AddVMGuestIdentityDaemon()
            try await identityDaemon.revert(on: app.db)
            let guestCertificates = AddGuestCertificateIssuance()
            try await guestCertificates.revert(on: app.db)
            let announcements = AddNetworkAnnouncements()
            try await announcements.revert(on: app.db)
            let peering = AddSiteUplinkPeering()
            try await peering.revert(on: app.db)
            let uplinkSwitchMoves = AddUplinkSwitchMoves()
            try await uplinkSwitchMoves.revert(on: app.db)
            let gatewayState = AddGatewayHostState()
            try await gatewayState.revert(on: app.db)
            let uplinkSettings = AddSiteUplinkSettings()
            try await uplinkSettings.revert(on: app.db)
            let uplinkAddresses = CreateSiteUplinkAddresses()
            try await uplinkAddresses.revert(on: app.db)
            let zoneSerials = CreateDNSZoneSerials()
            try await zoneSerials.revert(on: app.db)
            let inboundDNS = AddInboundToDNSZone()
            try await inboundDNS.revert(on: app.db)
            let renewalScope = AddAgentEnrollmentRenewalScope()
            try await renewalScope.revert(on: app.db)
            let vmMigrations = CreateVMMigrations()
            try await vmMigrations.revert(on: app.db)
            let credentialExpiry = AddSandboxSnapshotGuestCredentialExpiry()
            try await credentialExpiry.revert(on: app.db)
            let sandboxRegistrations = AddSandboxWorkloadRegistrations()
            try await sandboxRegistrations.revert(on: app.db)
            let controllerEpoch = AddSiteNetworkControllerEpoch()
            try await controllerEpoch.revert(on: app.db)
            let imageDurability = AddImageImportLeasesAndObjectDeletions()
            try await imageDurability.revert(on: app.db)
            let protocolSupport = AddAgentProtocolSupport()
            try await protocolSupport.revert(on: app.db)
            let poolCleanup = RemoveReservedStoragePoolConfiguration()
            try await poolCleanup.revert(on: app.db)
            #expect(try await catalogMD5(on: app.db) == Self.expectedPrePoolCleanupCatalogMD5)
            try await poolCleanup.prepare(on: app.db)
            try await protocolSupport.prepare(on: app.db)
            try await imageDurability.prepare(on: app.db)
            try await controllerEpoch.prepare(on: app.db)
            try await sandboxRegistrations.prepare(on: app.db)
            try await credentialExpiry.prepare(on: app.db)
            try await vmMigrations.prepare(on: app.db)
            try await renewalScope.prepare(on: app.db)
            try await inboundDNS.prepare(on: app.db)
            try await zoneSerials.prepare(on: app.db)
            try await uplinkAddresses.prepare(on: app.db)
            try await uplinkSettings.prepare(on: app.db)
            try await gatewayState.prepare(on: app.db)
            try await uplinkSwitchMoves.prepare(on: app.db)
            try await peering.prepare(on: app.db)
            try await announcements.prepare(on: app.db)
            try await guestCertificates.prepare(on: app.db)
            try await identityDaemon.prepare(on: app.db)
            try await backendCascade.prepare(on: app.db)
            try await networkPorts.prepare(on: app.db)
            try await imageBases.prepare(on: app.db)
            try await volumeRestores.prepare(on: app.db)
            try await snapshotExports.prepare(on: app.db)
            try await cpuType.prepare(on: app.db)
            try await managedCeph.prepare(on: app.db)
            try await cephMembership.prepare(on: app.db)
            try await cephOperations.prepare(on: app.db)
            try await sweepIndexes.prepare(on: app.db)
            try await certificateHealth.prepare(on: app.db)
            try await sandboxDisk.prepare(on: app.db)
            try await failureReason.prepare(on: app.db)
            try await requestTraces.prepare(on: app.db)
            try await invitations.prepare(on: app.db)
            try await PreserveVolumeCreateSource().prepare(on: app.db)
            try await AddSandboxAssemblyFailure().prepare(on: app.db)
            try await EnforceQuotaNames().prepare(on: app.db)
            try await CountSuspendedSandboxesAsConverged().prepare(on: app.db)
            try await AddProjectToVMCommandExecutions().prepare(on: app.db)
            try await AddAgentNetworkDatabaseSite().prepare(on: app.db)
            try await AddLabelsAndAnnotations().prepare(on: app.db)
            try await AllowMachineGuestSessions().prepare(on: app.db)
            try await CreatePolicies().prepare(on: app.db)
            try await AddLabelsToStorageResources().prepare(on: app.db)
            try await AddLabelsToNetworkResources().prepare(on: app.db)
            try await RecordLabelChanges().prepare(on: app.db)
            try await CreateLabelKeyLocks().prepare(on: app.db)
            try await LockPoliciesLosingNames().prepare(on: app.db)
            try await CreateObjectStorageGateways().prepare(on: app.db)
            try await CreateObjectStorageAccounts().prepare(on: app.db)
            try await CreateObjectStorageBuckets().prepare(on: app.db)
            try await CreateObjectStorageKeys().prepare(on: app.db)
            try await CreateObjectStorageRoles().prepare(on: app.db)
            try await AddObjectStorageUsage().prepare(on: app.db)
            try await AddPrivateObjectStorage().prepare(on: app.db)
            try await AddManagedObjectStorageGateways().prepare(on: app.db)
            try await CreatePolicyUsage().prepare(on: app.db)
            try await CreateGroupMachines().prepare(on: app.db)
            try await RecordGroupMemberSource().prepare(on: app.db)
            try await MoveSystemAdminsToPolicies().prepare(on: app.db)
            try await AddLabelsToGroups().prepare(on: app.db)
            try await AddLabelsToPolicies().prepare(on: app.db)
            try await BindCLISessionsToKeys().prepare(on: app.db)
            try await AddAgentHostSetup().prepare(on: app.db)
            try await MakeNetworkIPv4Optional().prepare(on: app.db)
            try await AddAgentDrains().prepare(on: app.db)
            try await AddAgentUpdatePreview().prepare(on: app.db)
            try await CreateServiceAccountOIDCTrusts().prepare(on: app.db)
            try await DropColumnsOfOlderAccess().prepare(on: app.db)
            try await DropOlderRules().prepare(on: app.db)
            try await AddSCIMProfile().prepare(on: app.db)
            try await AddOIDCTokenEndpointAuthMethods().prepare(on: app.db)
            try await CreateServiceAccountAccessTokens().prepare(on: app.db)
            try await AddSiteNAT64().prepare(on: app.db)
            #expect(try await catalogMD5(on: app.db) == upgradedMD5)
            // STR-367/369 add one table (nine columns, primary key, key check,
            // due index) and three image_artifacts columns with a partial index.
            // STR-378 adds one sites column with its check, trigger and function.
            // STR-166 adds workload_registrations.sandbox_id with its foreign
            // key, a single-guest check and a partial unique index.
            // STR-382 adds one nullable sandbox_snapshots column.
            // STR-13 adds the vm_migrations table with its primary key, two
            // foreign keys, two checks and four further indexes.
            // STR-424 adds one nullable agent_enrollments column.
            // STR-426 adds one dns_zones column with a partial unique index.
            // STR-427 adds one table (three columns, primary key, serial check).
            // STR-425 adds two sites columns and one table (five columns, primary
            // key, two foreign keys, three unique constraints).
            // STR-433 adds five sites columns with a check.
            // STR-438 adds two agents columns and one logical_networks column.
            // STR-439 adds one sites column and three site_uplink_addresses columns.
            // STR-447 adds one agents column and three sites columns with a check.
            // STR-448 adds one logical_networks column and one
            // site_uplink_addresses column with a unique constraint.
            // STR-167 adds one column and one trigger each to vms and sandboxes
            // with their function, two workload_registrations columns with a
            // unique constraint and a check, and two org_trust_domains columns
            // with a check.
            // STR-172 adds two vms columns.
            // STR-457 changes the delete rule of one load_balancer_backends
            // foreign key and adds nothing.
            // The network ports of hosts add one agents column.
            // STR-160 adds one table (ten columns, primary key, two foreign
            // keys, a unique constraint, a check and an agent index).
            // STR-12 adds two volumes columns with a foreign key and its index.
            // Its exports add a table (eleven columns, primary key, unique, two
            // foreign keys, a check and two indexes), one for their files (six
            // columns, primary key, foreign key), two volume_snapshots columns
            // and two volumes columns with a foreign key and its index.
            // STR-413 adds one vms column.
            // STR-157 adds 13 ceph_clusters columns with a foreign key and a check,
            // and one table (nine columns, primary key, two foreign keys, one
            // unique constraint).
            // STR-158 adds three ceph_clusters columns, two ceph_cluster_hosts
            // columns and one storage_devices column.
            // STR-159 adds one ceph_cluster_hosts and one storage_devices column.
            // The disk size adds one sandboxes column with a check and one
            // sandbox_snapshots column.
            // The sweep predicate indexes add thirteen partial indexes: eight on
            // convergence_deadline, three on snapshot expires_at and two for
            // resting divergence.
            // The certificate health of hosts adds one agents column.
            // STR-460 and STR-463 add one resource_events column each.
            // STR-512 adds the SCIM owner FK and six invitation columns with a primary key,
            // four foreign keys and a unique user/organization pair.
            // STR-510 adds two volume columns with a trigger and function,
            // three sandbox assembly columns and three quota indexes.
            // STR-579 rebuilds one sweep index with another predicate and adds nothing.
            // STR-584 adds one nullable vm_command_executions column.
            // The site of a host's OVN database adds one agents column.
            // STR-465 adds labels to vms, and labels and annotations to
            // organizations, organizational_units and projects, each with an index.
            // #2001 adds the caller's kind, a column and its check, to exec sessions
            // and fleet runs.
            // #2002 adds the policies and their entries, and the policy of a role
            // binding and of a guardrail. Deleting the last binding or entry of a
            // policy deletes it, which takes two triggers and their functions.
            // The history of labels adds one table (12 columns, a key, a check, two
            // indexes), its append-only trigger, two triggers on each of the 19
            // tables with labels (deferred, so each is a constraint too), and three
            // functions.
            // The locks on label keys add one table (six columns, a key, two foreign
            // keys, two unique indexes).
            // #1676 adds one table (14 columns, primary key, three foreign keys, two
            // uniques) and replaces a check. Its accounts add two tables (four columns,
            // a key, a foreign key, two uniques; 13 columns, a key, two foreign
            // keys, two uniques, a check, another index), two columns to the first and
            // two resource_quotas columns. Buckets add a table (23 columns, a key,
            // three foreign keys, a unique, two more indexes, the two deferred triggers
            // for the history of its labels). Access keys add two
            // (14 columns, a key, two foreign keys, a unique, a check, two more
            // indexes; three columns, a key, two foreign keys, a unique, another
            // index) and replace the check on secrets again. VMs' access to buckets adds
            // two (eight columns, a key, two foreign keys, a unique, another index;
            // four columns, a key, two foreign keys, a unique, a check, another index).
            // What is measured on them adds six columns to accounts and three to buckets.
            // Private object storage adds one to networks. Gateways on a site's own
            // cluster add seven columns, a foreign key and a unique, and replace the check
            // on secrets once more.
            // #2039 adds one table (three columns, primary key, foreign key) and
            // one policies column.
            // #2007 adds one table (five columns, primary key, three foreign keys, a
            // check, two unique constraints and two indexes).
            // #2003 adds a user_groups column with a check.
            // #2008 adds a check and an index to policies, and four triggers with two
            // functions that keep the old flag of system admins in step.
            // Labels on groups add two columns, each with an index, and the two
            // triggers of the history.
            // #2010 adds one policies column, and #1961 one agents column.
            // Keys for CLI logins add two columns and a check to each of two tables.
            // Networks without IPv4 add one logical_networks column with a check.
            // #2133 adds five agents columns with a foreign key and two checks, and one
            // table (nine columns, primary key, two foreign keys, a unique, a check and
            // another index). #2136 adds one agents column.
            // #2177 adds one table (ten columns, primary key, a foreign key, a unique and
            // four checks).
            // #2141 drops one column each of users and user_organizations, and the
            // four triggers and two functions of the first.
            // #2011 drops the custom roles, the guardrails and the custom policies.
            // #2197 adds a users column.
            // #2200 adds an oidc_providers column.
            // #2179 adds short-lived tokens tied to one account and trust.
            // NAT64 adds two sites columns and one agents column.
            #expect(upgradedCounts.tables == 108)
            #expect(upgradedCounts.columns == 1455)
            #expect(upgradedCounts.constraints == 563)
            #expect(upgradedCounts.indexes == 389)
            #expect(upgradedCounts.enums == baselineCounts.enums)
            #expect(upgradedCounts.triggers == baselineCounts.triggers + 52)
            #expect(upgradedCounts.functions == baselineCounts.functions + 10)
            let logs = try await MigrationLog.query(on: app.db).sort(\.$batch).all()
            #expect(logs.first?.name == CurrentSchemaBaseline().name)
            #expect(logs.count > 1, "the equivalence check must exercise the forward chain")

        } catch {
            try? await app.shutdownForTesting()
            throw error
        }
        try await app.shutdownForTesting()
    }

    @Test("Upgrading revokes untrusted legacy OIDC sessions without inferring SCIM ownership")
    func identityOwnershipUpgrade() async throws {
        try await withTestApp { app in
            let builder = TestDataBuilder(db: app.db)
            let org = try await builder.createOrganization(name: "Legacy")
            let provider = OIDCProvider(
                organizationID: org.id!, name: "Existing", clientID: "client", clientSecret: "secret")
            try await provider.save(on: app.db)
            for source in UserSource.allCases {
                let user = User(
                    username: source.rawValue, email: "\(source.rawValue)@example.com", displayName: source.rawValue,
                    source: source, oidcProviderID: provider.id, oidcSubject: source.rawValue,
                    scimProvisioned: source == .scim)
                try await user.save(on: app.db)
                try await builder.addUserToOrganization(user: user, organization: org)
            }
            let migration = AddIdentityOwnershipAndInvitations()
            try await DropOlderRules().revert(on: app.db)
            try await migration.revert(on: app.db)
            try await migration.prepare(on: app.db)
            try await DropOlderRules().prepare(on: app.db)

            let users = try await User.query(on: app.db).filter(\.$oidcProvider.$id == provider.id).all()
            #expect(users.count == UserSource.allCases.count)
            for user in users {
                #expect(user.scimOrganizationID == nil)
                #expect(user.sessionEpoch == (user.source == .oidc ? 0 : 1))
                #expect(user.oidcSubject == user.source.rawValue)
            }
        }
    }

    @Test("The Apple backend constraint is the only change from the reviewed pre-Apple catalog")
    func appleBackendCatalogRoundTrip() async throws {
        try await withTestApp { app in
            try await Self.revertOutsideOIDC(on: app.db)
            try await AddAgentUpdatePreview().revert(on: app.db)
            try await AddAgentDrains().revert(on: app.db)
            try await MakeNetworkIPv4Optional().revert(on: app.db)
            try await AddAgentHostSetup().revert(on: app.db)
            try await BindCLISessionsToKeys().revert(on: app.db)
            try await AddLabelsToPolicies().revert(on: app.db)
            try await AddLabelsToGroups().revert(on: app.db)
            try await MoveSystemAdminsToPolicies().revert(on: app.db)
            try await RecordGroupMemberSource().revert(on: app.db)
            try await CreateGroupMachines().revert(on: app.db)
            try await CreatePolicyUsage().revert(on: app.db)
            try await AddManagedObjectStorageGateways().revert(on: app.db)
            try await AddPrivateObjectStorage().revert(on: app.db)
            try await AddObjectStorageUsage().revert(on: app.db)
            try await CreateObjectStorageRoles().revert(on: app.db)
            try await CreateObjectStorageKeys().revert(on: app.db)
            try await CreateObjectStorageBuckets().revert(on: app.db)
            try await CreateObjectStorageAccounts().revert(on: app.db)
            try await CreateObjectStorageGateways().revert(on: app.db)
            try await CreateLabelKeyLocks().revert(on: app.db)
            try await RecordLabelChanges().revert(on: app.db)
            try await AddLabelsToNetworkResources().revert(on: app.db)
            try await AddLabelsToStorageResources().revert(on: app.db)
            try await CreatePolicies().revert(on: app.db)
            try await AllowMachineGuestSessions().revert(on: app.db)
            try await AddLabelsAndAnnotations().revert(on: app.db)
            try await AddAgentNetworkDatabaseSite().revert(on: app.db)
            try await AddProjectToVMCommandExecutions().revert(on: app.db)
            try await CountSuspendedSandboxesAsConverged().revert(on: app.db)
            try await EnforceQuotaNames().revert(on: app.db)
            try await AddSandboxAssemblyFailure().revert(on: app.db)
            try await PreserveVolumeCreateSource().revert(on: app.db)
            try await AddIdentityOwnershipAndInvitations().revert(on: app.db)
            try await AddTraceToResourceEvents().revert(on: app.db)
            try await AddResourceEventFailureReason().revert(on: app.db)
            try await AddSandboxDisk().revert(on: app.db)
            try await AddAgentGuestCertificateHealth().revert(on: app.db)
            try await AddSweepPredicateIndexes().revert(on: app.db)
            try await AddCephClusterOperations().revert(on: app.db)
            try await AddCephClusterMembership().revert(on: app.db)
            try await AddManagedCephClusters().revert(on: app.db)
            try await AddVMCPUType().revert(on: app.db)
            try await CreateVolumeSnapshotExports().revert(on: app.db)
            try await AddVolumeRestores().revert(on: app.db)
            try await CreateCephImageBases().revert(on: app.db)
            try await AddAgentNetworkPorts().revert(on: app.db)
            try await RemoveBackendsWithTheirInterface().revert(on: app.db)
            try await AddVMGuestIdentityDaemon().revert(on: app.db)
            try await AddGuestCertificateIssuance().revert(on: app.db)
            try await AddNetworkAnnouncements().revert(on: app.db)
            try await AddSiteUplinkPeering().revert(on: app.db)
            try await AddUplinkSwitchMoves().revert(on: app.db)
            try await AddGatewayHostState().revert(on: app.db)
            try await AddSiteUplinkSettings().revert(on: app.db)
            try await CreateSiteUplinkAddresses().revert(on: app.db)
            try await CreateDNSZoneSerials().revert(on: app.db)
            try await AddInboundToDNSZone().revert(on: app.db)
            try await AddAgentEnrollmentRenewalScope().revert(on: app.db)
            try await CreateVMMigrations().revert(on: app.db)
            try await AddSandboxSnapshotGuestCredentialExpiry().revert(on: app.db)
            try await AddSandboxWorkloadRegistrations().revert(on: app.db)
            try await AddSiteNetworkControllerEpoch().revert(on: app.db)
            try await AddImageImportLeasesAndObjectDeletions().revert(on: app.db)
            try await AddAgentProtocolSupport().revert(on: app.db)
            try await RemoveReservedStoragePoolConfiguration().revert(on: app.db)
            let migration = AddAppleVirtualizationBackend()
            #expect(try await self.catalogMD5(on: app.db) == Self.expectedPrePoolCleanupCatalogMD5)
            try await migration.revert(on: app.db)
            #expect(try await self.catalogMD5(on: app.db) == Self.expectedPreAppleCatalogMD5)
            try await migration.prepare(on: app.db)
            #expect(try await self.catalogMD5(on: app.db) == Self.expectedPrePoolCleanupCatalogMD5)
        }
    }

    @Test("Update verification migration round trips without rewriting existing assignments")
    func updateHealthMigrationRoundTrip() async throws {
        try await withTestApp { app in
            try await CreateServiceAccountAccessTokens().revert(on: app.db)
            // This historical fixture predates image storage durability, protocol
            // metadata, pool cleanup, and the Apple backend constraint; and the
            // STR-166 sandbox registration, STR-167 certificate and STR-413 CPU type
            // columns, which it never reads; and the STR-457 backend delete rule. It
            // has no STR-160 Ceph image bases or STR-12 volume restores and exports
            // either.
            try await AddVMCPUType().revert(on: app.db)
            try await CreateVolumeSnapshotExports().revert(on: app.db)
            try await AddVolumeRestores().revert(on: app.db)
            try await CreateCephImageBases().revert(on: app.db)
            try await RemoveBackendsWithTheirInterface().revert(on: app.db)
            try await AddGuestCertificateIssuance().revert(on: app.db)
            try await CreateDNSZoneSerials().revert(on: app.db)
            try await AddInboundToDNSZone().revert(on: app.db)
            try await AddAgentEnrollmentRenewalScope().revert(on: app.db)
            try await CreateVMMigrations().revert(on: app.db)
            try await AddSandboxSnapshotGuestCredentialExpiry().revert(on: app.db)
            try await AddSandboxWorkloadRegistrations().revert(on: app.db)
            try await AddImageImportLeasesAndObjectDeletions().revert(on: app.db)
            try await AddAgentProtocolSupport().revert(on: app.db)
            try await RemoveReservedStoragePoolConfiguration().revert(on: app.db)
            try await AddAppleVirtualizationBackend().revert(on: app.db)
            let migration = AddAgentUpdateHealthVerification()
            let builder = TestDataBuilder(db: app.db)
            let org = try await builder.createOrganization(name: "Migration fixture")
            let agent = try await builder.createAgent(
                named: "preserved-assignment",
                organizationScope: .organization(try org.requireID()))
            agent.assignUpdate(version: "next-version", source: .manual, at: .testing(Date()))
            try await agent.save(on: app.db)
            // It also predates the STR-378 controller epoch, the STR-425 uplink
            // range, the STR-433 uplink settings, the STR-438 gateway state and the
            // STR-439 uplink switch moves, the STR-447 peering, the STR-448
            // announcements and the hosts' network ports, reverted only once the fixture rows exist: the Site and
            // Agent models read those columns.
            try await AddSiteNAT64().revert(on: app.db)
            try await AddOIDCTokenEndpointAuthMethods().revert(on: app.db)
            try await AddSCIMProfile().revert(on: app.db)
            try await DropOlderRules().revert(on: app.db)
            try await DropColumnsOfOlderAccess().revert(on: app.db)
            try await CreateServiceAccountOIDCTrusts().revert(on: app.db)
            try await AddAgentUpdatePreview().revert(on: app.db)
            try await AddAgentDrains().revert(on: app.db)
            try await MakeNetworkIPv4Optional().revert(on: app.db)
            try await AddAgentHostSetup().revert(on: app.db)
            try await BindCLISessionsToKeys().revert(on: app.db)
            try await AddLabelsToPolicies().revert(on: app.db)
            try await AddLabelsToGroups().revert(on: app.db)
            try await MoveSystemAdminsToPolicies().revert(on: app.db)
            try await RecordGroupMemberSource().revert(on: app.db)
            try await CreateGroupMachines().revert(on: app.db)
            try await CreatePolicyUsage().revert(on: app.db)
            try await AddManagedObjectStorageGateways().revert(on: app.db)
            try await AddPrivateObjectStorage().revert(on: app.db)
            try await AddObjectStorageUsage().revert(on: app.db)
            try await CreateObjectStorageRoles().revert(on: app.db)
            try await CreateObjectStorageKeys().revert(on: app.db)
            try await CreateObjectStorageBuckets().revert(on: app.db)
            try await CreateObjectStorageAccounts().revert(on: app.db)
            try await CreateObjectStorageGateways().revert(on: app.db)
            try await CreateLabelKeyLocks().revert(on: app.db)
            try await RecordLabelChanges().revert(on: app.db)
            try await AddLabelsToNetworkResources().revert(on: app.db)
            try await AddLabelsToStorageResources().revert(on: app.db)
            try await CreatePolicies().revert(on: app.db)
            try await AllowMachineGuestSessions().revert(on: app.db)
            try await AddLabelsAndAnnotations().revert(on: app.db)
            try await AddAgentNetworkDatabaseSite().revert(on: app.db)
            try await AddProjectToVMCommandExecutions().revert(on: app.db)
            try await CountSuspendedSandboxesAsConverged().revert(on: app.db)
            try await EnforceQuotaNames().revert(on: app.db)
            try await AddSandboxAssemblyFailure().revert(on: app.db)
            try await PreserveVolumeCreateSource().revert(on: app.db)
            try await AddIdentityOwnershipAndInvitations().revert(on: app.db)
            try await AddTraceToResourceEvents().revert(on: app.db)
            try await AddResourceEventFailureReason().revert(on: app.db)
            try await AddSandboxDisk().revert(on: app.db)
            try await AddAgentGuestCertificateHealth().revert(on: app.db)
            try await AddSweepPredicateIndexes().revert(on: app.db)
            try await AddCephClusterOperations().revert(on: app.db)
            try await AddCephClusterMembership().revert(on: app.db)
            try await AddManagedCephClusters().revert(on: app.db)
            try await AddAgentNetworkPorts().revert(on: app.db)
            try await AddVMGuestIdentityDaemon().revert(on: app.db)
            try await AddNetworkAnnouncements().revert(on: app.db)
            try await AddSiteUplinkPeering().revert(on: app.db)
            try await AddUplinkSwitchMoves().revert(on: app.db)
            try await AddGatewayHostState().revert(on: app.db)
            try await AddSiteUplinkSettings().revert(on: app.db)
            try await CreateSiteUplinkAddresses().revert(on: app.db)
            try await AddSiteNetworkControllerEpoch().revert(on: app.db)
            let full = try await self.catalogMD5(on: app.db)
            try await migration.revert(on: app.db)
            let beforeHealth = try await self.catalogMD5(on: app.db)
            #expect(beforeHealth == "ed512c3eb12d42066f6aef2504370df7", "Observed pre-health catalog: \(beforeHealth)")
            let sql = try #require(app.db as? any SQLDatabase)
            // Existing assignments acquire no invented successful baseline.
            try await migration.prepare(on: app.db)
            #expect(try await self.catalogMD5(on: app.db) == full)
            let missing = try await sql.raw(
                "SELECT count(*) AS count FROM agents WHERE update_health_baseline IS NOT NULL"
            )
            .first(decodingColumn: "count", as: Int.self)
            #expect(missing == 0)
            try await AddGatewayHostState().prepare(on: app.db)
            try await AddSiteUplinkSettings().prepare(on: app.db)
            try await AddSiteUplinkPeering().prepare(on: app.db)
            try await AddAgentNetworkPorts().prepare(on: app.db)
            try await AddAgentGuestCertificateHealth().prepare(on: app.db)
            try await AddAgentNetworkDatabaseSite().prepare(on: app.db)
            try await AddLabelsToNetworkResources().prepare(on: app.db)
            try await AddAgentHostSetup().prepare(on: app.db)
            try await AddAgentDrains().prepare(on: app.db)
            try await AddAgentUpdatePreview().prepare(on: app.db)
            try await CreateServiceAccountOIDCTrusts().prepare(on: app.db)
            try await AddSCIMProfile().prepare(on: app.db)
            try await AddOIDCTokenEndpointAuthMethods().prepare(on: app.db)
            try await AddSiteNAT64().prepare(on: app.db)
            let preserved = try await Agent.find(agent.requireID(), on: app.db)
            #expect(preserved?.updateDesiredVersion == "next-version")
            #expect(preserved?.updateAssignmentSource == .manual)
            #expect(preserved?.updateHealthBaseline == nil)
        }
    }

    @Test("Suspension and idle migrations preserve the reviewed current catalog round trip")
    func suspensionAndIdleCatalogRoundTrip() async throws {
        let app = try await Application.makeForBareDatabaseTesting()
        do {
            app.migrations.add(CurrentSchemaBaseline())
            try await app.autoMigrate()
            app.registerForwardMigrations()
            let pending = try await app.migrator.previewPrepareBatch().get()
            for (migration, _) in pending.prefix(while: { $0.0.name != AddVMGuestConfig().name }) {
                try await migration.prepare(on: app.db).get()
            }
            // Keep this historical round trip independent of later additions.
            try await AddAppleVirtualizationBackend().revert(on: app.db)
            try await AddAgentUpdateHealthVerification().revert(on: app.db)
            let full = try await catalogMD5(on: app.db)
            let fences = AddSandboxIdleFences()
            let idle = AddSandboxIdleActivity()
            let suspension = AddSandboxSuspension()
            try await fences.revert(on: app.db)
            let preFence = try await catalogMD5(on: app.db)
            #expect(preFence == "d1918b26c924f4de5c0dd1296f3b1c48", "Observed pre-fence catalog: \(preFence)")
            try await idle.revert(on: app.db)
            let preIdle = try await catalogMD5(on: app.db)
            #expect(preIdle == "ec7d172d5d95506a75ac34ed58ca8d92", "Observed pre-idle catalog: \(preIdle)")
            try await suspension.revert(on: app.db)
            #expect(try await catalogMD5(on: app.db) == "163841899e9673b6aca5ceb50ce96b5a")
            try await suspension.prepare(on: app.db)
            #expect(try await catalogMD5(on: app.db) == preIdle)
            try await idle.prepare(on: app.db)
            #expect(try await catalogMD5(on: app.db) == preFence)
            try await fences.prepare(on: app.db)
            #expect(try await catalogMD5(on: app.db) == full)
        } catch {
            try? await app.shutdownForTesting()
            throw error
        }
        try await app.shutdownForTesting()
    }

    @Test("The fleet migration preserves its reviewed historical catalog round trip")
    func fleetMigrationPreservesReviewedCatalogDelta() async throws {
        let app = try await Application.makeForBareDatabaseTesting()
        do {
            app.migrations.add(CurrentSchemaBaseline())
            try await app.autoMigrate()
            #expect(try await catalogMD5(on: app.db) == Self.expectedCatalogMD5)

            // Use the real registered prefix so later migrations cannot change
            // the historical fleet fixture or require their own rollback here.
            app.registerForwardMigrations()
            let pending = try await app.migrator.previewPrepareBatch().get()
            let fleet = CreateVMFleetRuns()
            let fleetIndex = try #require(pending.firstIndex { $0.0.name == fleet.name })
            for (migration, _) in pending.prefix(fleetIndex) {
                try await migration.prepare(on: app.db).get()
            }
            #expect(try await catalogMD5(on: app.db) == Self.expectedPreFleetCatalogMD5)
            let before = try await catalogCounts(on: app.db)
            #expect(before.tables == 79)
            #expect(before.columns == 1041)
            #expect(before.constraints == 375)
            #expect(before.indexes == 243)

            try await fleet.prepare(on: app.db)
            #expect(try await catalogMD5(on: app.db) == Self.expectedFleetCatalogMD5)
            let after = try await catalogCounts(on: app.db)
            #expect(after.tables == 80)
            #expect(after.columns == 1049)
            #expect(after.constraints == 376)
            #expect(after.indexes == 246)
            try await fleet.revert(on: app.db)
            #expect(try await catalogMD5(on: app.db) == Self.expectedPreFleetCatalogMD5)
            let reverted = try await catalogCounts(on: app.db)
            #expect(reverted.tables == 79)
            #expect(reverted.columns == 1041)
            #expect(reverted.constraints == 375)
            #expect(reverted.indexes == 243)
            try await fleet.prepare(on: app.db)
            #expect(try await catalogMD5(on: app.db) == Self.expectedFleetCatalogMD5)
        } catch {
            try? await app.shutdownForTesting()
            throw error
        }
        try await app.shutdownForTesting()
    }

    @Test("The fleet preview expiry index is idempotent and independently reversible")
    func previewExpiryIndexRoundTrip() async throws {
        let app = try await Application.makeForBareDatabaseTesting()
        do {
            app.migrations.add(CurrentSchemaBaseline())
            try await app.autoMigrate()
            app.registerForwardMigrations()
            try await app.autoMigrate()
            let beforeMD5 = try await catalogMD5(on: app.db)
            let before = try await catalogCounts(on: app.db)
            let index = AddVMFleetPreviewExpiryIndex()
            try await index.revert(on: app.db)
            let reverted = try await catalogCounts(on: app.db)
            #expect(reverted.tables == before.tables)
            #expect(reverted.columns == before.columns)
            #expect(reverted.constraints == before.constraints)
            #expect(reverted.indexes == before.indexes - 1)
            try await index.prepare(on: app.db)
            try await index.prepare(on: app.db)
            #expect(try await catalogMD5(on: app.db) == beforeMD5)
        } catch {
            try? await app.shutdownForTesting()
            throw error
        }
        try await app.shutdownForTesting()
    }

    @Test("The guest-agent upgrade leaves a fresh schema unchanged")
    func guestAgentUpgradeIsIdempotentOnFreshSchema() async throws {
        let app = try await Application.makeForBareDatabaseTesting()
        do {
            try await CurrentSchemaBaseline().prepare(on: app.db)
            let catalogBeforeUpgrade = try await catalogMD5(on: app.db)

            let migration = AddGuestAgentEnabledToVM()
            try await migration.prepare(on: app.db)
            try await migration.prepare(on: app.db)

            #expect(try await catalogMD5(on: app.db) == catalogBeforeUpgrade)
        } catch {
            try? await app.shutdownForTesting()
            throw error
        }
        try await app.shutdownForTesting()
    }

    @Test("The resource-event run upgrade leaves a fresh schema unchanged")
    func resourceEventRunUpgradeIsIdempotentOnFreshSchema() async throws {
        let app = try await Application.makeForBareDatabaseTesting()
        do {
            try await CurrentSchemaBaseline().prepare(on: app.db)
            let catalogBeforeUpgrade = try await catalogMD5(on: app.db)

            let migration = AddRunResourceEventMutation()
            try await migration.prepare(on: app.db)
            try await migration.prepare(on: app.db)

            #expect(try await catalogMD5(on: app.db) == catalogBeforeUpgrade)
        } catch {
            try? await app.shutdownForTesting()
            throw error
        }
        try await app.shutdownForTesting()
    }

    @Test("The webhook claim-lease upgrade is idempotent and restores its queue index")
    func webhookClaimLeaseUpgradeIsIdempotentOnFreshSchema() async throws {
        let app = try await Application.makeForBareDatabaseTesting()
        do {
            try await CurrentSchemaBaseline().prepare(on: app.db)
            let sql = try #require(app.db as? any SQLDatabase)
            let catalogBeforeUpgrade = try await catalogMD5(on: app.db)

            let migration = AddWebhookDeliveryClaimLease()
            try await migration.prepare(on: app.db)
            try await migration.prepare(on: app.db)
            #expect(try await catalogMD5(on: app.db) == catalogBeforeUpgrade)

            try await sql.raw(
                """
                UPDATE pg_index
                SET indisvalid = false
                WHERE indexrelid =
                    'idx_webhook_deliveries_pending_subscription_due'::regclass
                """
            ).run()
            let invalid = try await sql.raw(
                """
                SELECT indisvalid
                FROM pg_index
                WHERE indexrelid =
                    'idx_webhook_deliveries_pending_subscription_due'::regclass
                """
            ).first(decodingColumn: "indisvalid", as: Bool.self)
            #expect(invalid == false)

            try await migration.prepare(on: app.db)
            let repaired = try await sql.raw(
                """
                SELECT indisvalid
                FROM pg_index
                WHERE indexrelid =
                    'idx_webhook_deliveries_pending_subscription_due'::regclass
                """
            ).first(decodingColumn: "indisvalid", as: Bool.self)
            #expect(repaired == true)
            #expect(try await catalogMD5(on: app.db) == catalogBeforeUpgrade)

            try await sql.raw(
                "DROP INDEX idx_webhook_deliveries_pending_subscription_due"
            ).run()
            #expect(try await catalogMD5(on: app.db) != catalogBeforeUpgrade)

            try await migration.prepare(on: app.db)
            try await migration.prepare(on: app.db)
            #expect(try await catalogMD5(on: app.db) == catalogBeforeUpgrade)

            try await sql.raw(
                "ALTER TABLE webhook_deliveries DROP COLUMN enqueued_at"
            ).run()
            #expect(try await catalogMD5(on: app.db) != catalogBeforeUpgrade)

            try await migration.prepare(on: app.db)
            try await migration.prepare(on: app.db)
            #expect(try await catalogMD5(on: app.db) == catalogBeforeUpgrade)
        } catch {
            try? await app.shutdownForTesting()
            throw error
        }
        try await app.shutdownForTesting()
    }

    @Test("The MAC ledger upgrade leaves a fresh schema unchanged")
    func macLedgerUpgradeIsIdempotentOnFreshSchema() async throws {
        let app = try await Application.makeForBareDatabaseTesting()
        do {
            try await CurrentSchemaBaseline().prepare(on: app.db)
            let catalogBeforeUpgrade = try await catalogMD5(on: app.db)

            let migration = CreateMACAddressLedger()
            try await migration.prepare(on: app.db)
            try await migration.prepare(on: app.db)
            #expect(try await catalogMD5(on: app.db) == catalogBeforeUpgrade)
        } catch {
            try? await app.shutdownForTesting()
            throw error
        }
        try await app.shutdownForTesting()
    }

    @Test("The administrative text-bound upgrade is idempotent and restores missing checks")
    func administrativeTextUpgradeIsIdempotentOnFreshSchema() async throws {
        let app = try await Application.makeForBareDatabaseTesting()
        do {
            try await CurrentSchemaBaseline().prepare(on: app.db)
            let sql = try #require(app.db as? any SQLDatabase)
            let catalogBeforeUpgrade = try await catalogMD5(on: app.db)

            let migration = AddAdministrativeTextLengthConstraints()
            try await migration.prepare(on: app.db)
            #expect(try await catalogMD5(on: app.db) == catalogBeforeUpgrade)

            for statement in [
                "ALTER TABLE iam_guardrails DROP CONSTRAINT ck_iam_guardrails_name_length",
                "ALTER TABLE iam_guardrails DROP CONSTRAINT ck_iam_guardrails_description_length",
                "ALTER TABLE iam_policies DROP CONSTRAINT ck_iam_policies_name_length",
                "ALTER TABLE iam_policies DROP CONSTRAINT ck_iam_policies_description_length",
                "ALTER TABLE iam_roles DROP CONSTRAINT ck_iam_roles_name_length",
                "ALTER TABLE iam_roles DROP CONSTRAINT ck_iam_roles_description_length",
            ] {
                try await sql.raw("\(unsafeRaw: statement)").run()
            }

            #expect(try await catalogMD5(on: app.db) != catalogBeforeUpgrade)
            try await migration.prepare(on: app.db)
            try await migration.prepare(on: app.db)

            #expect(catalogBeforeUpgrade == Self.expectedCatalogMD5)
            #expect(try await catalogMD5(on: app.db) == catalogBeforeUpgrade)
        } catch {
            try? await app.shutdownForTesting()
            throw error
        }
        try await app.shutdownForTesting()
    }

    @Test("The administrative text-bound upgrade reports incompatible existing rows")
    func administrativeTextUpgradeRejectsOversizedExistingRows() async throws {
        let app = try await Application.makeForBareDatabaseTesting()
        do {
            try await CurrentSchemaBaseline().prepare(on: app.db)
            let sql = try #require(app.db as? any SQLDatabase)
            try await sql.raw(
                "ALTER TABLE iam_policies DROP CONSTRAINT ck_iam_policies_name_length"
            ).run()
            try await sql.raw(
                """
                INSERT INTO iam_policies (
                    id, name, owner_type, owner_id, cedar_text, effect, enabled
                ) VALUES (
                    \(bind: UUID()), \(bind: String(repeating: "n", count: Validate.nameLength + 1)),
                    'organization', \(bind: UUID()), 'forbid(principal, action, resource);',
                    'forbid', true
                )
                """
            ).run()

            var thrown: (any Error)?
            do {
                try await AddAdministrativeTextLengthConstraints().prepare(on: app.db)
            } catch {
                thrown = error
            }
            let error = try #require(thrown)
            #expect(String(describing: error).contains("iam_policies"))
            #expect(String(describing: error).contains("existing rows exceed"))
        } catch {
            try? await app.shutdownForTesting()
            throw error
        }
        try await app.shutdownForTesting()
    }

    @Test("An existing schema is rejected without changing its data")
    func existingDatabaseRequiresExplicitRebuild() async throws {
        let app = try await Application.makeForBareDatabaseTesting()
        do {
            let sql = try #require(app.db as? any SQLDatabase)
            try await sql.raw(
                "CREATE TABLE operator_data (id integer PRIMARY KEY, value text NOT NULL)"
            ).run()
            try await sql.raw("INSERT INTO operator_data (id, value) VALUES (7, 'retain me')").run()

            var thrown: (any Error)?
            do {
                try await configure(app)
            } catch {
                thrown = error
            }

            let error = try #require(thrown as? SchemaMigrationError)
            #expect(error.description.contains(CurrentSchemaBaseline().name))
            #expect(error.description.contains("requires a fresh database"))
            #expect(error.description.contains("operator_data"))

            let retained = try await sql.raw(
                "SELECT value FROM operator_data WHERE id = 7"
            ).first(decodingColumn: "value", as: String.self)
            #expect(retained == "retain me")

            let recorded = try await MigrationLog.query(on: app.db)
                .filter(\.$name == CurrentSchemaBaseline().name)
                .count()
            #expect(recorded == 0)
        } catch {
            try? await app.shutdownForTesting()
            throw error
        }
        try await app.shutdownForTesting()
    }

    @Test("A custom search path cannot hide existing public data")
    func customSearchPathStillChecksPublicSchema() async throws {
        let app = try await Application.makeForBareDatabaseTesting()
        do {
            let sql = try #require(app.db as? any SQLDatabase)
            try await sql.raw("CREATE SCHEMA baseline_shadow").run()
            try await sql.raw(
                "CREATE TABLE public.operator_data (id integer PRIMARY KEY, value text NOT NULL)"
            ).run()
            try await sql.raw(
                "INSERT INTO public.operator_data (id, value) VALUES (7, 'retain me')"
            ).run()

            try await app.db.transaction { database in
                let transactionSQL = try #require(database as? any SQLDatabase)
                try await transactionSQL.raw(
                    "SET LOCAL search_path TO baseline_shadow, public"
                ).run()

                let currentSchema = try await transactionSQL.raw(
                    "SELECT current_schema() AS schema"
                ).first(decodingColumn: "schema", as: String.self)
                #expect(currentSchema == "baseline_shadow")

                do {
                    try await CurrentSchemaBaseline().prepare(on: database)
                    Issue.record("Expected the baseline to reject the populated public schema")
                } catch let error as CurrentSchemaBaselineError {
                    #expect(error.description.contains("public schema"))
                    #expect(error.description.contains("operator_data"))
                }
            }

            let retained = try await sql.raw(
                "SELECT value FROM public.operator_data WHERE id = 7"
            ).first(decodingColumn: "value", as: String.self)
            #expect(retained == "retain me")
        } catch {
            try? await app.shutdownForTesting()
            throw error
        }
        try await app.shutdownForTesting()
    }

    private func catalogCounts(on database: any Database) async throws -> CatalogCounts {
        let sql = try #require(database as? any SQLDatabase)
        return try #require(
            try await sql.raw(
                """
                SELECT
                  (SELECT count(*) FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
                    WHERE n.nspname = 'public' AND c.relkind = 'r'
                      AND c.relname <> '_fluent_migrations')::int AS tables,
                  (SELECT count(*) FROM pg_attribute a JOIN pg_class c ON c.oid = a.attrelid
                    JOIN pg_namespace n ON n.oid = c.relnamespace
                    WHERE n.nspname = 'public' AND c.relkind = 'r'
                      AND c.relname <> '_fluent_migrations' AND a.attnum > 0
                      AND NOT a.attisdropped)::int AS columns,
                  (SELECT count(*) FROM pg_constraint con JOIN pg_class c ON c.oid = con.conrelid
                    JOIN pg_namespace n ON n.oid = c.relnamespace
                    WHERE n.nspname = 'public'
                      AND c.relname <> '_fluent_migrations')::int AS constraints,
                  (SELECT count(*) FROM pg_index x JOIN pg_class c ON c.oid = x.indrelid
                    JOIN pg_namespace n ON n.oid = c.relnamespace
                    WHERE n.nspname = 'public'
                      AND c.relname <> '_fluent_migrations')::int AS indexes,
                  (SELECT count(DISTINCT t.oid) FROM pg_type t
                    JOIN pg_namespace n ON n.oid = t.typnamespace
                    JOIN pg_enum e ON e.enumtypid = t.oid
                    WHERE n.nspname = 'public')::int AS enums,
                  (SELECT count(*) FROM pg_trigger t JOIN pg_class c ON c.oid = t.tgrelid
                    JOIN pg_namespace n ON n.oid = c.relnamespace
                    WHERE n.nspname = 'public' AND NOT t.tgisinternal)::int AS triggers,
                  (SELECT count(*) FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
                    WHERE n.nspname = 'public')::int AS functions
                """
            ).first(decoding: CatalogCounts.self)
        )
    }

    private func catalogMD5(on database: any Database) async throws -> String {
        let sql = try #require(database as? any SQLDatabase)
        return try #require(
            try await sql.raw(
                """
                WITH objects AS (
                  SELECT 'enum' AS kind, n.nspname || '.' || t.typname AS identity,
                    string_agg(e.enumlabel, ',' ORDER BY e.enumsortorder) AS definition
                  FROM pg_type t JOIN pg_namespace n ON n.oid = t.typnamespace
                    JOIN pg_enum e ON e.enumtypid = t.oid
                  WHERE n.nspname = 'public' GROUP BY n.nspname, t.typname
                  UNION ALL
                  SELECT 'column', n.nspname || '.' || c.relname || '.' || a.attname,
                    format_type(a.atttypid, a.atttypmod) || '|' || a.attnotnull::text || '|'
                      || coalesce(pg_get_expr(ad.adbin, ad.adrelid), '')
                  FROM pg_attribute a JOIN pg_class c ON c.oid = a.attrelid
                    JOIN pg_namespace n ON n.oid = c.relnamespace
                    LEFT JOIN pg_attrdef ad ON ad.adrelid = a.attrelid AND ad.adnum = a.attnum
                  WHERE n.nspname = 'public' AND c.relkind = 'r'
                    AND c.relname <> '_fluent_migrations' AND a.attnum > 0 AND NOT a.attisdropped
                  UNION ALL
                  SELECT 'constraint', n.nspname || '.' || c.relname || '.' || con.conname,
                    pg_get_constraintdef(con.oid, true)
                  FROM pg_constraint con JOIN pg_class c ON c.oid = con.conrelid
                    JOIN pg_namespace n ON n.oid = c.relnamespace
                  WHERE n.nspname = 'public' AND c.relname <> '_fluent_migrations'
                  UNION ALL
                  SELECT 'index', n.nspname || '.' || c.relname || '.' || i.relname,
                    pg_get_indexdef(i.oid)
                  FROM pg_index x JOIN pg_class c ON c.oid = x.indrelid
                    JOIN pg_class i ON i.oid = x.indexrelid
                    JOIN pg_namespace n ON n.oid = c.relnamespace
                  WHERE n.nspname = 'public' AND c.relname <> '_fluent_migrations'
                  UNION ALL
                  SELECT 'trigger', n.nspname || '.' || c.relname || '.' || t.tgname,
                    pg_get_triggerdef(t.oid, true)
                  FROM pg_trigger t JOIN pg_class c ON c.oid = t.tgrelid
                    JOIN pg_namespace n ON n.oid = c.relnamespace
                  WHERE n.nspname = 'public' AND NOT t.tgisinternal
                  UNION ALL
                  SELECT 'function', n.nspname || '.' || p.proname || '('
                      || pg_get_function_identity_arguments(p.oid) || ')',
                    pg_get_functiondef(p.oid)
                  FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
                  WHERE n.nspname = 'public'
                )
                SELECT md5(string_agg(
                  kind || chr(9) || identity || chr(9) || replace(definition, chr(10), ' '),
                  chr(10) ORDER BY kind, identity
                )) AS digest
                FROM objects
                """
            ).first(decodingColumn: "digest", as: String.self)
        )
    }
}

private struct CatalogCounts: Decodable, Equatable {
    let tables: Int
    let columns: Int
    let constraints: Int
    let indexes: Int
    let enums: Int
    let triggers: Int
    let functions: Int
}
