import Fluent
import Foundation
import Vapor

/// The S3 buckets of projects.
struct ObjectStorageBucketController: RouteCollection {
    func boot(routes: any RoutesBuilder) throws {
        let buckets = routes.grouped("api", "buckets")
        buckets.get(use: list)
        buckets.post(use: create)
        let bucket = buckets.grouped(":bucketId")
        bucket.get(use: get)
        bucket.put(use: update)
        bucket.delete(use: delete)
        bucket.post("empty", use: empty)
    }

    func list(req: Request) async throws -> PagedResponse<ObjectStorageBucketResponse> {
        let paging = try ListPaging.decode(from: req)
        var query = try ObjectStorageBucket.query(on: req.db).filter(req.metadataFilters()).with(\.$gateway)
            .sort(\.$name).sort(\.$id)
        if let projectID = req.query[String.self, at: "project_id"].flatMap(UUID.init(uuidString:)) {
            guard try await req.can("project:read", on: IAMNode(type: .project, id: projectID)) else {
                throw Abort(.forbidden, reason: "You don't have access to this project")
            }
            query = query.filter(\.$project.$id == projectID)
        } else if let candidates = try await ProjectVisibility.leafCandidates(
            action: "bucket:read", leafType: .bucket, on: req)
        {
            // A role may be on a single bucket.
            query = query.group(.or) {
                $0.filter(\.$project.$id ~~ candidates.projectIDs).filter(\.$id ~~ candidates.leafIDs)
            }
        }
        let rows = try await query.all()
        // Asked of each bucket, as a guardrail may hide some of a project's.
        let readable = try await req.canFilter(
            "bucket:read", on: rows.map { IAMNode(type: .bucket, id: try $0.requireID()) })
        return paging.page(
            try rows.filter { readable.contains(IAMNode(type: .bucket, id: try $0.requireID())) }
                .map { try ObjectStorageBucketResponse(from: $0, on: $0.gateway) })
    }

    func create(req: Request) async throws -> ObjectStorageBucketResponse {
        let input = try req.content.decodeValidated(CreateObjectStorageBucketRequest.self)
        let project = try await req.authorizedProjectForCreate(
            requested: input.projectId, action: "bucket:create", resourceKind: "buckets")
        let projectID = try project.requireID()
        let node = IAMNode(type: .project, id: projectID)
        if input.publicRead == true { try await requirePublishing(on: node, req) }
        guard
            let gateway = try await ObjectStorageAccountController.gateway(
                ofSite: input.siteId, for: project, on: req.db)
        else { throw ObjectStorageAccounts.noGateway }
        let gatewayID = try gateway.requireID()
        let labels = try await req.authorizedInitialLabels(input.labels, in: node, creatingWith: "bucket:create")
        let bucket: ObjectStorageBucket
        do {
            bucket = try await DatabaseTransactionRetry.run(on: req.db) { db in
                let account = try await ObjectStorageBuckets.account(of: projectID, on: gatewayID, in: db)
                try await ObjectStorageBuckets.requireRoom(in: account, db)
                try await ObjectStorageUsage.requireHeadroom(on: gatewayID, for: "new buckets", in: db)
                let bucket = try ObjectStorageBucket(input, in: account)
                try await bucket.save(labelsBy: req.requireMutationActor(), authorized: labels, on: db)
                return bucket
            }
        } catch let error where DatabaseTransactionFailure.uniqueConstraint(error) != nil {
            throw Abort(
                .conflict,
                reason: "The organization already has a bucket named '\(input.name)' on this site. A deleted "
                    + "bucket's name is free again once the gateway has deleted it")
        }
        await sync(gateway, req)
        return try ObjectStorageBucketResponse(from: bucket, on: gateway)
    }

    func get(req: Request) async throws -> ObjectStorageBucketResponse {
        try await response(for: find(req, action: "bucket:read"), req)
    }

    func update(req: Request) async throws -> ObjectStorageBucketResponse {
        let bucket = try await find(req, action: "bucket:update")
        let input = try req.content.decodeValidated(UpdateObjectStorageBucketRequest.self)
        let id = try bucket.requireID()
        let node = IAMNode(type: .bucket, id: id)
        // Closing one takes no more than any other change.
        if input.publicRead == true, !bucket.publicRead { try await requirePublishing(on: node, req) }
        let mayPublish = input.publicRead == true && !bucket.publicRead
        let labels = try await req.authorizedLabelChange(input.labels, of: bucket, at: node)
        let (changed, isNews) = try await DatabaseTransactionRetry.run(on: req.db) { db in
            let current = try await ObjectStorageBuckets.locked(id, in: db)
            try ObjectStorageBuckets.requireStaying(current)
            // It was public when this was asked, and somebody closed it since.
            if input.publicRead == true, !current.publicRead, !mayPublish {
                throw Abort(.conflict, reason: "The bucket was made private in the meantime. Try again")
            }
            let isNews = try input.apply(to: current)
            if let annotations = input.annotations { current.annotations = annotations }
            if isNews {
                current.generation += 1
                current.lastError = nil
            }
            try await current.save(labelsBy: req.requireMutationActor(), authorized: labels, on: db)
            return (current, isNews)
        }
        return try await response(for: changed, syncing: isNews, req)
    }

    /// The gateway has to delete the bucket first, so this only asks for it.
    func delete(req: Request) async throws -> Response {
        let id = try await find(req, action: "bucket:delete").requireID()
        let bucket = try await DatabaseTransactionRetry.run(on: req.db) { db in
            try await ObjectStorageBuckets.requestDeletion(of: id, in: db)
        }
        return try await response(for: bucket, syncing: true, req).encodeResponse(status: .accepted, for: req)
    }

    /// Deletes everything in the bucket, over time.
    func empty(req: Request) async throws -> Response {
        let id = try await find(req, action: "bucket:empty").requireID()
        let bucket = try await DatabaseTransactionRetry.run(on: req.db) { db in
            try await ObjectStorageBuckets.requestEmptying(of: id, in: db)
        }
        return try await response(for: bucket, syncing: true, req).encodeResponse(status: .accepted, for: req)
    }

    private func find(_ req: Request, action: String) async throws -> ObjectStorageBucket {
        try await req.authorizedResource(
            req.requireUUIDParameter("bucketId", reason: "Invalid bucket ID"), as: ObjectStorageBucket.self,
            nodeType: .bucket, action: action, notFoundReason: "Bucket not found")
    }

    private func requirePublishing(on node: IAMNode, _ req: Request) async throws {
        guard try await req.can("bucket:publish", on: node) else {
            throw Abort(.forbidden, reason: "Opening a bucket to the public takes the action 'bucket:publish'")
        }
    }

    private func response(
        for bucket: ObjectStorageBucket, syncing: Bool = false, _ req: Request
    ) async throws -> ObjectStorageBucketResponse {
        let gateway = try await bucket.$gateway.get(on: req.db)
        if syncing { await sync(gateway, req) }
        return try ObjectStorageBucketResponse(from: bucket, on: gateway)
    }

    private func sync(_ gateway: ObjectStorageGateway, _ req: Request) async {
        guard let agent = gateway.$managingAgent.id else { return }
        await req.agentService.syncDesiredState(agentId: agent.uuidString)
    }
}
