import Fluent
import Foundation
import SQLKit
import StratoShared
import Vapor

/// The object storage part of what agents are told and what they report.
enum ObjectStorageSync {
    /// The gateway that `agent` manages. Nil for every other agent of its site,
    /// because the message carries the administrator's key.
    static func desired(
        for agent: Agent, secrets: SecretsEncryptionService, issuer: String?, domain: String, on db: any Database
    ) async throws -> DesiredObjectStorage? {
        let agentID = try agent.requireID()
        guard
            let gateway = try await ObjectStorageGateway.query(on: db).filter(\.$managingAgent.$id == agentID)
                .filter(\.$site.$id == agent.$site.id).with(\.$secretKey).first(),
            try await StorageControllerAuthority.agents(
                siteID: agent.$site.id, supporting: AgentProtocolCompatibility.objectStorage, on: db
            ).contains(agentID)
        else { return nil }
        // The cluster is still about to start it.
        guard !gateway.managed || gateway.deployedAt != nil else { return nil }
        let gatewayID = try gateway.requireID()
        let accounts = try await ObjectStorageAccount.query(on: db).filter(\.$gateway.$id == gatewayID)
            .sort(\.$accountID).all()
        let buckets = Dictionary(
            grouping: try await ObjectStorageBucket.query(on: db).filter(\.$gateway.$id == gatewayID)
                .sort(\.$name).all(), by: \.$account.id)
        let keys = Dictionary(
            grouping: try await ObjectStorageKey.query(on: db)
                .filter(\.$account.$id ~~ accounts.compactMap(\.id)).with(\.$buckets).with(\.$secret)
                .sort(\.$id).all(), by: \.$account.id)
        let roles = Dictionary(
            grouping: try await ObjectStorageRole.query(on: db)
                .filter(\.$account.$id ~~ accounts.compactMap(\.id)).with(\.$grants, { $0.with(\.$bucket) })
                .sort(\.$id).all(), by: \.$account.id)
        let capable = try await ServiceBucketRoles.supported(manager: agentID, site: agent.$site.id, on: db)
        let serviceRoles =
            capable
            ? try await ServiceBucketRoles.desired(gateway: gatewayID, issuer: issuer, domain: domain, on: db) : [:]
        let identities = try await GuestIdentity.registrations(
            forVMs: roles.values.flatMap { $0.map(\.$vm.id) }, on: db)
        var desired = DesiredObjectStorage(
            gatewayId: gatewayID, generation: gateway.generation, endpoint: gateway.endpoint,
            adminEndpoint: gateway.adminEndpoint,
            caCertificates: gateway.caCertificates, accessKey: gateway.accessKey,
            secretKey: try secrets.decrypt(gateway.secretKey.encryptedValue), clusterId: gateway.clusterID,
            accounts: try accounts.map {
                DesiredObjectAccount(
                    accountId: $0.accountID, tenant: $0.tenant,
                    // Names are unique within a tenant, and a gateway may serve two sites.
                    name: "strato-\($0.$project.id.uuidString.lowercased())-\($0.accountID.suffix(6))",
                    generation: $0.generation, maxBytes: $0.reservedBytes,
                    isDeleted: $0.deletionRequestedAt != nil,
                    buckets: try buckets[$0.requireID(), default: []].map { try $0.desired },
                    keys: try keys[$0.requireID(), default: []].map { try $0.desired(secrets) },
                    roles: try roles[$0.requireID(), default: []].map {
                        try $0.desired(spiffeID: identities[$0.$vm.id]?.spiffeID)
                    } + serviceRoles[$0.requireID(), default: []])
            }, identityIssuer: issuer)
        if !serviceRoles.isEmpty { desired.managesServiceRoles = true }
        return desired
    }

    /// Returns the agents that have to hear of it at once. `agent` makes no accounts
    /// before the gateway's cluster is known, and a VM's host gets no credentials
    /// for the VM before the gateway has its role (#2248).
    static func record(
        _ report: ObservedObjectStorage, from agent: Agent, at instant: ClusterInstant, on db: any Database
    ) async throws -> Set<String> {
        guard let id = UUID(uuidString: report.gatewayID) else { return [] }
        let (settled, isNewCluster): (Settled, Bool) = try await db.transaction { db in
            guard let gateway = try await ObjectStorageAuthority.locked(id, on: db),
                gateway.$managingAgent.id == agent.id, gateway.generation == report.generation
            else { return (Settled(), false) }
            if let release = report.optionalRelease { gateway.release = release }
            gateway.lastError = report.optionalLastError
            gateway.observedAt = instant.date
            let isNewCluster = gateway.clusterID == nil && report.hasClusterID
            if isNewCluster { gateway.clusterID = report.clusterID }
            try await gateway.save(on: db)
            let capable = try await ServiceBucketRoles.supported(
                manager: agent.id, site: gateway.$site.id, on: db)
            return (
                try await record(report.accounts.values, on: id, serviceRoles: capable, at: instant, in: db),
                isNewCluster
            )
        }
        // These start with the project's lock, which comes before the gateway's row.
        for account in settled.gone {
            try await DatabaseTransactionRetry.run(on: db) { db in
                try await ObjectStorageAccounts.forget(account.requireID(), projectID: account.$project.id, in: db)
            }
        }
        for account in settled.shrunk {
            try await DatabaseTransactionRetry.run(on: db) { db in
                try await ObjectStorageAccounts.releaseShrunk(
                    account.requireID(), projectID: account.$project.id, in: db)
            }
        }
        var agents = Set<String>()
        if isNewCluster { agents.insert(try agent.requireID().uuidString) }
        if !settled.newRoles.isEmpty {
            agents.formUnion(
                try await VM.query(on: db).filter(\.$id ~~ settled.newRoles).all(\.$hypervisorId).compactMap { $0 })
        }
        return agents
    }

    private struct Settled {
        /// The accounts that the gateway no longer has, as wanted.
        var gone: [ObjectStorageAccount] = []
        /// Those that the gateway now holds to less than before.
        var shrunk: [ObjectStorageAccount] = []
        /// The VMs whose role the gateway didn't have before.
        var newRoles: [UUID] = []
    }

    private static func record(
        _ reports: [ObservedObjectAccount], on gatewayID: UUID, serviceRoles: Bool, at instant: ClusterInstant,
        in db: any Database
    ) async throws -> Settled {
        var settled = Settled()
        let reports = Dictionary(reports.map { ($0.accountID, $0) }) { $1 }
        guard !reports.isEmpty else { return settled }
        let sql = try db.requireSQL()
        try await sql.raw(
            "SELECT id FROM object_storage_accounts WHERE gateway_id = \(bind: gatewayID) ORDER BY id FOR UPDATE"
        ).run()
        for account in try await ObjectStorageAccount.query(on: db).filter(\.$gateway.$id == gatewayID).all() {
            guard let report = reports[account.accountID] else { continue }
            try await ObjectStorageBuckets.record(report.buckets.values, of: account.requireID(), in: db)
            try await ObjectStorageKeys.record(report.keys.values, of: account.requireID(), in: db)
            if serviceRoles {
                try await ServiceBucketRoles.record(report.roles.values, account: account.requireID(), on: db)
            }
            settled.newRoles += try await ObjectStorageRoles.record(
                report.roles.values, of: account.requireID(), in: db)
            try await ObjectStorageUsage.record(report, of: account, at: instant, in: db)
            // One about an earlier wish says nothing about this one.
            guard report.generation == account.generation else { continue }
            let problem = report.optionalLastError
            if problem == nil, account.deletionRequestedAt != nil {
                settled.gone.append(account)
                continue
            }
            if account.lastError != problem || account.observedGeneration != report.generation {
                account.lastError = problem
                if problem == nil { account.observedGeneration = report.generation }
                if account.hasChanges { try await account.save(on: db) }
            }
            if problem == nil, account.allowedBytes > account.reservedBytes { settled.shrunk.append(account) }
        }
        return settled
    }
}

extension Model {
    /// Fluent takes any assignment for a change, also one of the same value. It would
    /// then write the row at every report, and say that it was updated just now.
    func change<Value: Equatable>(_ field: ReferenceWritableKeyPath<Self, Value>, to value: Value) {
        if self[keyPath: field] != value { self[keyPath: field] = value }
    }
}
