import Fluent
import Foundation
import StratoShared
import Vapor

extension ServiceAccountController {
    struct BucketSite: Content {
        let siteId: UUID
        let endpoint: String
        let roleArn: String
        let status: ObjectStorageAccountStatus
        let lastError: String?
        let buckets: [VMBucketAccessResponse.Bucket]
    }

    func buckets(req: Request) async throws -> [BucketSite] {
        let owner = try await loadAccount(req)
        let id = try owner.requireID()
        try await req.authorize("serviceaccount:read", on: IAMNode(type: .serviceAccount, id: id))
        return try await sites(id, req)
    }

    func grantBucket(req: Request) async throws -> [BucketSite] {
        try await changeBucket(req, access: req.content.decode(SetVMBucketAccessRequest.self).access)
    }

    func revokeBucket(req: Request) async throws -> [BucketSite] {
        try await changeBucket(req, access: nil)
    }

    private func changeBucket(_ req: Request, access: ObjectStorageKeyAccess?) async throws -> [BucketSite] {
        let owner = try await loadAccount(req)
        let id = try owner.requireID()
        let project = IAMNode(type: .project, id: owner.$project.id)
        try await req.authorize("serviceaccount:read", on: IAMNode(type: .serviceAccount, id: id))
        try await req.authorize("iam:setPolicy", on: project)
        let change = try await req.authorizeChange(ofServiceAccounts: [id])
        let bucket = try req.requireUUIDParameter("bucketId", reason: "Invalid bucket ID")
        if let access { try await ObjectStorageKeyController.requireAccess(access, to: [bucket], req) }
        let issuer = req.application.identityTokenIssuer?.discovery.issuer
        let domain = req.application.controlPlaneConfiguration.requiredString(.spireTrustDomain)
        let changed = try await DatabaseTransactionRetry.run(on: req.db) { db in
            try await change.confirm(on: db)
            guard let current = try await ServiceAccount.find(id, on: db), current.$project.id == project.id else {
                throw Abort(.notFound, reason: "Service account not found")
            }
            return try await ServiceBucketRoles.set(
                access, owner: current, bucketID: bucket, issuer: issuer, domain: domain, on: db)
        }
        if changed {
            let event: AuditEventType = access == nil ? .serviceBucketRevoked : .serviceBucketGranted
            var metadata = ["projectId": project.id.uuidString, "bucketId": bucket.uuidString]
            metadata["access"] = access?.rawValue
            await req.audit.record(
                AuditRecord(
                    eventType: event.rawValue, userID: req.actingUserID, username: req.auditUsername,
                    apiKeyID: req.apiKey?.id,
                    organizationID: try? await CrossOrgBindingGate.rootOrganizationID(of: project, on: req.db),
                    method: req.method.rawValue, path: req.url.path, resourceType: "service_account",
                    resourceID: id.uuidString, sourceIP: req.auditClientIP,
                    metadata: metadata.merging(await req.auditActorMetadata()) { $1 }))
            if let found = try await ObjectStorageBucket.find(bucket, on: req.db),
                let gateway = try await ObjectStorageGateway.find(found.$gateway.id, on: req.db),
                let agent = gateway.$managingAgent.id
            {
                await req.agentService.ringDesiredStateDoorbell(agentId: agent.uuidString)
            }
        }
        return try await sites(id, req)
    }

    private func sites(_ owner: UUID, _ req: Request) async throws -> [BucketSite] {
        var result: [BucketSite] = []
        for group in try await ServiceBucketRoles.rows(owner: owner, on: req.db) {
            guard let row = group.first else { continue }
            var grants: [VMBucketAccessResponse.Bucket] = []
            for item in group {
                guard let id = item.bucket, let access = item.access else { continue }
                let visible = try await req.can("bucket:read", on: IAMNode(type: .bucket, id: id))
                grants.append(.init(id: id, name: visible ? item.name : nil, access: access))
            }
            let subjects = row.identities(
                issuer: req.application.identityTokenIssuer?.discovery.issuer,
                domain: req.application.controlPlaneConfiguration.requiredString(.spireTrustDomain))
            var problem = row.problem
            if !grants.isEmpty, !(1...DesiredObjectRole.maxServiceSubjects).contains(subjects.count) {
                problem = "Check the HTTPS issuer and registered local SPIFFE identities"
            }
            if try await !ServiceBucketRoles.supported(manager: row.manager, site: row.site, on: req.db) {
                problem = ServiceBucketRoles.upgradeRequired
            }
            let status: ObjectStorageAccountStatus
            if problem != nil {
                status = .error
            } else if grants.isEmpty {
                status = .deleting
            } else {
                status = row.observed == row.generation ? .ready : .pending
            }
            result.append(
                BucketSite(
                    siteId: row.site, endpoint: row.endpoint,
                    roleArn: DesiredObjectRole.serviceARN(roleId: row.id, accountId: row.number),
                    status: status, lastError: problem, buckets: grants))
        }
        return result.sorted { $0.siteId.uuidString < $1.siteId.uuidString }
    }
}
