import Fluent
import Foundation
import StratoShared
import Vapor

/// Reserving and giving up space on S3 gateways.
///
/// Every change takes the project's lock, then the gateway's row, the account's
/// and its buckets', and then the quotas, in that order.
enum ObjectStorageAccounts {
    /// Reserves `bytes` for the project, or changes what it has. The gateway's
    /// agent has yet to be told.
    static func reserve(
        _ bytes: Int64, for project: Project, on gatewayID: UUID, in db: any Database
    ) async throws -> ObjectStorageAccount {
        let projectID = try project.requireID()
        try await QuotaEnforcementService.lockProjectNetworkMutations(projectID: projectID, on: db)
        guard try await ObjectStorageGateway.keepRow(gatewayID, on: db) else { throw noGateway }
        // The project may have moved while the request waited for the lock.
        guard let current = try await Project.find(projectID, on: db),
            let organizationID = try await current.getRootOrganizationId(on: db)
        else { throw Abort(.notFound, reason: "Project not found") }
        let existing = try await account(of: projectID, on: gatewayID, in: db)
        if bytes > existing?.reservedBytes ?? 0 {
            guard
                let site = try await ObjectStorageGateway.query(on: db).filter(\.$id == gatewayID).with(\.$site)
                    .first()?.site,
                try await NetworkController.siteScopeContains(project: current, site: site, on: db)
            else { throw Abort(.notFound, reason: "The site doesn't serve this project") }
            try await ObjectStorageUsage.requireHeadroom(on: gatewayID, for: "more reserved space", in: db)
        }
        guard let existing else {
            try await QuotaEnforcementService.reserveObjectStorage(for: current, bytes: bytes, on: db)
            let account = ObjectStorageAccount(
                gatewayID: gatewayID, projectID: projectID,
                tenant: try await ObjectStorageTenant.name(for: organizationID, on: db), reservedBytes: bytes)
            try await account.save(on: db)
            return account
        }
        guard existing.deletionRequestedAt == nil else {
            throw Abort(.conflict, reason: "The project's object storage is being deleted. Try again in a minute")
        }
        guard existing.reservedBytes != bytes else { return existing }
        // The gateway would keep what is there, and no quota would count it.
        if bytes < existing.reservedBytes, let used = existing.usedBytes, bytes < used {
            throw Abort(
                .conflict,
                reason: "The project stores \(String(format: "%.1f", used.bytesToGB)) GB there. Delete objects first. "
                    + "Strato measures that every five minutes")
        }
        // Before the change, as the quotas are recounted first.
        try await QuotaEnforcementService.reserveObjectStorage(
            for: current, bytes: max(bytes - existing.allowedBytes, 0), on: db)
        existing.reservedBytes = bytes
        // Less only counts once the gateway knows.
        existing.allowedBytes = max(bytes, existing.allowedBytes)
        existing.generation += 1
        existing.lastError = nil
        try await existing.save(on: db)
        return existing
    }

    static func requestDeletion(
        of projectID: UUID, on gatewayID: UUID, in db: any Database
    ) async throws -> ObjectStorageAccount {
        try await QuotaEnforcementService.lockProjectNetworkMutations(projectID: projectID, on: db)
        guard try await ObjectStorageGateway.keepRow(gatewayID, on: db),
            let account = try await account(of: projectID, on: gatewayID, in: db)
        else { throw missing }
        // A bucket that is being made holds this row.
        guard try await ObjectStorageAccount.lockRow(account.requireID(), on: db) else { throw missing }
        guard account.deletionRequestedAt == nil else { return account }
        try await ServiceBucketRoles.requireDrained(account: account.requireID(), on: db)
        guard try await ObjectStorageBucket.query(on: db).filter(\.$account.$id == account.requireID()).count() == 0
        else { throw Abort(.conflict, reason: "The project still has buckets on this site. Delete them first") }
        // The gateway keeps an account that still has users.
        try await ObjectStorageKeys.revokeAll(of: account.requireID(), in: db)
        account.deletionRequestedAt = Date()
        account.generation += 1
        account.lastError = nil
        try await account.save(on: db)
        return account
    }

    /// Forgets an account that the gateway no longer has, or that nobody wants
    /// managed any longer.
    static func forget(_ id: UUID, projectID: UUID, in db: any Database) async throws {
        try await QuotaEnforcementService.lockProjectNetworkMutations(projectID: projectID, on: db)
        guard try await ObjectStorageAccount.lockRow(id, on: db) else { return }
        try await ServiceBucketRoles.requireDrained(account: id, on: db)
        // Only a gateway that is given up still has some.
        try await ObjectStorageKeys.forgetAll(of: id, in: db)
        try await ObjectStorageBuckets.forget(
            ObjectStorageBucket.query(on: db).filter(\.$account.$id == id).all(\.$id), in: db)
        try await ObjectStorageAccount.query(on: db).filter(\.$id == id).delete()
        try await QuotaEnforcementService.releaseObjectStorage(projectID: projectID, on: db)
    }

    /// Forgets all accounts of a gateway that is given up, and returns the gateway
    /// locked, so that no new ones can come. Nil if there is none.
    static func abandonAll(on gatewayID: UUID, in db: any Database) async throws -> ObjectStorageGateway? {
        func accounts() async throws -> [ObjectStorageAccount] {
            try await ObjectStorageAccount.query(on: db).filter(\.$gateway.$id == gatewayID).all()
        }
        // The projects' locks come before the gateway's row.
        let projects = Set(try await accounts().map(\.$project.id))
        try await AdvisoryLock.acquireTransactionLocks(.projectNetwork, objectIDs: projects, on: db)
        guard let gateway = try await ObjectStorageAuthority.locked(gatewayID, on: db) else { return nil }
        let abandoned = try await accounts()
        guard projects.isSuperset(of: abandoned.map(\.$project.id)) else {
            throw Abort(.conflict, reason: "Another project just reserved space on this gateway. Try again")
        }
        for account in abandoned {
            try await forget(account.requireID(), projectID: account.$project.id, in: db)
        }
        return gateway
    }

    /// Frees the quota for what an account shrank by, now that the gateway knows.
    static func releaseShrunk(_ id: UUID, projectID: UUID, in db: any Database) async throws {
        try await QuotaEnforcementService.lockProjectNetworkMutations(projectID: projectID, on: db)
        // It may have changed again since the report.
        guard try await ObjectStorageAccount.lockRow(id, on: db),
            let account = try await ObjectStorageAccount.find(id, on: db),
            account.observedGeneration == account.generation, account.allowedBytes != account.reservedBytes
        else { return }
        account.allowedBytes = account.reservedBytes
        try await account.save(on: db)
        try await QuotaEnforcementService.releaseObjectStorage(projectID: projectID, on: db)
    }

    static func account(
        of projectID: UUID, on gatewayID: UUID, in db: any Database
    ) async throws -> ObjectStorageAccount? {
        try await ObjectStorageAccount.query(on: db).filter(\.$project.$id == projectID)
            .filter(\.$gateway.$id == gatewayID).first()
    }

    /// Fails if `project`, which has its new place already, can't take its space there.
    /// Returns how much its quotas have to hold. An account can't change its tenant,
    /// which is its organization's.
    static func requireMovable(_ project: Project, to organizationID: UUID, on db: any Database) async throws -> Int64 {
        let accounts = try await ObjectStorageAccount.query(on: db).filter(\.$project.$id == project.requireID())
            .with(\.$gateway, { $0.with(\.$site) }).all()
        guard !accounts.isEmpty else { return 0 }
        let tenant = try await ObjectStorageTenant.query(on: db).filter(\.$organization.$id == organizationID).first()
        for account in accounts {
            guard account.tenant == tenant?.name else {
                throw Abort(
                    .conflict,
                    reason: "Cannot transfer a project that has object storage to another organization. Give up its "
                        + "space first.")
            }
            let site = account.gateway.site
            guard try await NetworkController.siteScopeContains(project: project, site: site, on: db) else {
                throw Abort(
                    .conflict,
                    reason: "The project has object storage on site '\(site.name)', which doesn't serve its new place. "
                        + "Give up its space there first.")
            }
        }
        return accounts.reduce(0) { $0 + max($1.reservedBytes, $1.allowedBytes) }
    }

    static func requireNone(in projectID: UUID, to action: String, on db: any Database) async throws {
        guard try await ObjectStorageAccount.query(on: db).filter(\.$project.$id == projectID).count() == 0 else {
            throw Abort(
                .conflict, reason: "Cannot \(action) a project that has object storage. Give up its space first.")
        }
    }

    static let missing = Abort(.notFound, reason: "The project has no object storage on this site")
    static let noGateway = Abort(.conflict, reason: "This site doesn't offer object storage")
}
