import Fluent
import Foundation
import SQLKit
import StratoShared
import Vapor

/// Changes to what VMs may do in buckets.
///
/// Giving access takes the VM's row, then the account's, the bucket's and the
/// role's. Everything else takes the role's.
enum ObjectStorageRoles {
    /// Returns whether that changed anything.
    static func grant(
        _ access: ObjectStorageKeyAccess, to bucketID: UUID, for vm: VM, in db: any Database
    ) async throws -> Bool {
        guard try await vm.lockAndRefresh(on: db) else { throw Abort(.notFound, reason: "VM not found") }
        try vm.requireNotTerminating()
        let vmID = try vm.requireID()
        guard let found = try await ObjectStorageBucket.find(bucketID, on: db),
            // Another project's looks like one that doesn't exist.
            found.$project.id == vm.$project.id,
            try await ObjectStorageAccount.lockRow(found.$account.id, on: db)
        else { throw Abort(.notFound, reason: "Bucket not found") }
        let accountID = found.$account.id
        try ObjectStorageBuckets.requireStaying(try await ObjectStorageBuckets.locked(bucketID, in: db))
        let role = try await role(of: vmID, orMakeIn: accountID, db)
        let roleID = try role.requireID()
        let grants = try await ObjectStorageRoleBucket.query(on: db).filter(\.$role.$id == roleID).all()
        if let grant = grants.first(where: { $0.$bucket.id == bucketID }) {
            guard grant.access != access else { return false }
            grant.access = access
            try await grant.save(on: db)
        } else {
            guard grants.count < ObjectStorageKey.maxBuckets else {
                throw Abort(
                    .conflict,
                    reason: "A VM can have access to \(ObjectStorageKey.maxBuckets) buckets, and this one has")
            }
            try await ObjectStorageRoleBucket(roleID: roleID, bucketID: bucketID, access: access).create(on: db)
        }
        role.generation += 1
        role.lastError = nil
        try await role.save(on: db)
        return true
    }

    private static func role(
        of vmID: UUID, orMakeIn accountID: UUID, _ db: any Database
    ) async throws -> ObjectStorageRole {
        if let role = try await locked(of: vmID, in: db) {
            let hasGrants =
                try await ObjectStorageRoleBucket.query(on: db).filter(\.$role.$id == role.requireID()).count() > 0
            guard !hasGrants || role.$account.id == accountID else {
                throw Abort(
                    .conflict, reason: "The VM has access to buckets of another site, and can use only one site's")
            }
            if hasGrants { return role }
            // The agent deletes a role that it no longer hears of. Used again, it
            // would let in credentials from before the access was taken away.
            try await role.delete(on: db)
        }
        guard
            try await ObjectStorageRole.query(on: db).filter(\.$account.$id == accountID).count()
                < ObjectStorageRole.maxPerAccount
        else {
            throw Abort(
                .conflict,
                reason: "\(ObjectStorageRole.maxPerAccount) VMs of a project can have access to buckets of a site, "
                    + "and that many have")
        }
        let role = ObjectStorageRole(vmID: vmID, accountID: accountID)
        try await role.create(on: db)
        return role
    }

    /// Returns whether the VM had access. The gateway takes it away soon after, also
    /// from credentials that the VM already has.
    static func revoke(_ bucketID: UUID, from vmID: UUID, in db: any Database) async throws -> Bool {
        guard let role = try await locked(of: vmID, in: db),
            let grant = try await ObjectStorageRoleBucket.query(on: db).filter(\.$role.$id == role.requireID())
                .filter(\.$bucket.$id == bucketID).first()
        else { return false }
        try await grant.delete(on: db)
        role.generation += 1
        role.lastError = nil
        try await role.save(on: db)
        return true
    }

    private static func locked(of vmID: UUID, in db: any Database) async throws -> ObjectStorageRole? {
        guard let id = try await ObjectStorageRole.query(on: db).filter(\.$vm.$id == vmID).first()?.requireID(),
            try await ObjectStorageRole.lockRow(id, on: db)
        else { return nil }
        return try await ObjectStorageRole.find(id, on: db)
    }

    /// Takes in what an agent says about an account's roles. Returns the VMs whose
    /// role the gateway has for the first time: only now do their hosts hear of it.
    static func record(
        _ reports: [ObservedObjectRole], of accountID: UUID, in db: any Database
    ) async throws -> [UUID] {
        var new: [UUID] = []
        for report in reports.sorted(by: { $0.roleID < $1.roleID }) {
            guard let id = UUID(uuidString: report.roleID), try await ObjectStorageRole.lockRow(id, on: db),
                let role = try await ObjectStorageRole.find(id, on: db), role.$account.id == accountID,
                // One about an earlier wish says nothing about this one.
                report.generation == role.generation
            else { continue }
            role.change(\.lastError, to: report.optionalLastError)
            if !report.hasLastError {
                let isNew = role.observedGeneration == 0
                role.change(\.observedGeneration, to: report.generation)
                if try await ObjectStorageRoleBucket.query(on: db).filter(\.$role.$id == id).count() == 0 {
                    try await role.delete(on: db)
                    continue
                }
                if isNew { new.append(role.$vm.id) }
            }
            if role.hasChanges { try await role.save(on: db) }
        }
        return new
    }

    /// Takes in why the host `agentID` can't get credentials for its VMs. One that
    /// it no longer names is over. Writes only what changed.
    static func recordProblems(
        _ problems: [UUID: String], from agentID: String, on db: any Database
    ) async throws {
        let sql = try db.requireSQL()
        let reported = problems.sorted { $0.key.uuidString < $1.key.uuidString }
        try await sql.raw(
            """
            UPDATE object_storage_roles AS role SET credentials_problem = current.problem
            FROM (
                SELECT vms.id, reported.problem FROM vms
                LEFT JOIN unnest(\(bind: reported.map(\.key))::uuid[], \(bind: reported.map(\.value))::text[])
                    AS reported(id, problem) ON reported.id = vms.id
                WHERE vms.hypervisor_id = \(bind: agentID)
            ) AS current
            WHERE role.vm_id = current.id AND role.credentials_problem IS DISTINCT FROM current.problem
            """
        ).run()
    }

    /// Before `bucketIDs` are forgotten: their names may be taken again, and
    /// no VM must get into the next bucket.
    static func close(_ bucketIDs: [UUID], in db: any Database) async throws {
        let sql = try db.requireSQL()
        let grants = ObjectStorageRoleBucket.query(on: db).filter(\.$bucket.$id ~~ bucketIDs)
        let roleIDs = Set(try await grants.copy().all(\.$role.$id)).sorted { $0.uuidString < $1.uuidString }
        try await grants.delete()
        for id in roleIDs {
            try await sql.raw(
                """
                UPDATE object_storage_roles SET generation = generation + 1, last_error = NULL, updated_at = now()
                WHERE id = \(bind: id)
                """
            ).run()
        }
    }

    // MARK: What the VM's host needs

    /// What the metadata services of `vmIDs` hand out credentials for. Only for
    /// roles that the gateway has had, as credentials for another can't be had.
    static func access(
        of vmIDs: [UUID], on db: any Database
    ) async throws -> [UUID: InstanceBucketAccess] {
        guard !vmIDs.isEmpty else { return [:] }
        let roles = try await ObjectStorageRole.query(on: db).filter(\.$vm.$id ~~ vmIDs)
            .filter(\.$observedGeneration > 0).with(\.$grants).with(\.$account, { $0.with(\.$gateway) }).all()
        var access: [UUID: InstanceBucketAccess] = [:]
        for role in roles where !role.grants.isEmpty {
            access[role.$vm.id] = InstanceBucketAccess(
                endpoint: role.account.gateway.endpoint, caCertificates: role.account.gateway.caCertificates,
                roleARN: try role.arn(in: role.account))
        }
        return access
    }

    /// Whether the VM's host may have a token for the gateway, which it trades for
    /// credentials. Guests can't get one, so `GUEST_IDENTITY_AUDIENCES` has no say.
    static func hasAccess(_ vmID: UUID, on db: any Database) async throws -> Bool {
        try await ObjectStorageRoleBucket.query(on: db)
            .join(ObjectStorageRole.self, on: \ObjectStorageRoleBucket.$role.$id == \ObjectStorageRole.$id)
            .filter(ObjectStorageRole.self, \.$vm.$id == vmID).count() > 0
    }
}

extension ObjectStorageRole {
    func arn(in account: ObjectStorageAccount) throws -> String {
        DesiredObjectRole.arn(roleId: try requireID(), accountId: account.accountID)
    }
}
