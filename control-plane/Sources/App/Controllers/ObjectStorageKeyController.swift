import Fluent
import Foundation
import Vapor

/// A project's S3 access keys on a site's gateway. A key's secret is in the
/// answer to the request that made it, and nowhere after that.
struct ObjectStorageKeyController: RouteCollection {
    func boot(routes: any RoutesBuilder) throws {
        let keys = routes.grouped("api", "projects", ":projectID", "object-storage", ":siteId", "keys")
        keys.get(use: list)
        keys.post(use: create)
        let key = keys.grouped(":keyId")
        key.get(use: get)
        key.delete(use: revoke)
        key.post("rotate", use: rotate)
    }

    func list(req: Request) async throws -> [ObjectStorageKeyResponse] {
        let (projectID, gateway) = try await place(req, action: "objectstorage:read")
        guard let account = try await ObjectStorageAccounts.account(of: projectID, on: gateway.requireID(), in: req.db)
        else { return [] }
        return try await ObjectStorageKey.query(on: req.db).filter(\.$account.$id == account.requireID())
            .with(\.$buckets).sort(\.$name).sort(\.$createdAt, .descending).all()
            .map { try ObjectStorageKeyResponse(from: $0, in: projectID, on: gateway) }
    }

    func get(req: Request) async throws -> ObjectStorageKeyResponse {
        let (projectID, gateway) = try await place(req, action: "objectstorage:read")
        return try ObjectStorageKeyResponse(
            from: try await key(req, of: projectID, on: gateway), in: projectID, on: gateway)
    }

    func create(req: Request) async throws -> Response {
        let (projectID, gateway) = try await place(req, action: "objectstorage:createKey")
        let input = try req.content.decodeValidated(CreateObjectStorageKeyRequest.self)
        try await requireAccess(input.access, to: input.bucketIds, req)
        let (gatewayID, secrets) = (try gateway.requireID(), req.secretsEncryption)
        let made = try await naming(input.name) {
            try await DatabaseTransactionRetry.run(on: req.db) { db in
                try await ObjectStorageKeys.create(input, for: projectID, on: gatewayID, secrets: secrets, in: db)
            }
        }
        return try await respond(with: made, in: projectID, on: gateway, req)
    }

    func rotate(req: Request) async throws -> Response {
        let (projectID, gateway) = try await place(req, action: "objectstorage:createKey")
        let old = try await key(req, of: projectID, on: gateway)
        let input = try req.content.decodeValidated(RotateObjectStorageKeyRequest.self)
        try await requireAccess(old.access, to: old.buckets.map { try $0.requireID() }, req)
        let (id, gatewayID, secrets) = (try old.requireID(), try gateway.requireID(), req.secretsEncryption)
        let made = try await DatabaseTransactionRetry.run(on: req.db) { db in
            try await ObjectStorageKeys.rotate(
                id, input, for: projectID, on: gatewayID, secrets: secrets, in: db)
        }
        if input.overlap == 0 { await audit(.objectStorageKeyRevoked, old, in: projectID, req) }
        return try await respond(with: made, in: projectID, on: gateway, req)
    }

    /// The gateway has to forget the key first, so this only asks for it.
    func revoke(req: Request) async throws -> Response {
        let (projectID, gateway) = try await place(req, action: "objectstorage:revokeKey")
        let key = try await key(req, of: projectID, on: gateway)
        let id = try key.requireID()
        let isNews = try await DatabaseTransactionRetry.run(on: req.db) { db in
            try await ObjectStorageKeys.revoke(id, in: db)
        }
        if isNews { await audit(.objectStorageKeyRevoked, key, in: projectID, req) }
        await sync(gateway, req)
        guard let current = try await ObjectStorageKey.query(on: req.db).filter(\.$id == id).with(\.$buckets).first()
        else { return Response(status: .noContent) }
        return try await ObjectStorageKeyResponse(from: current, in: projectID, on: gateway)
            .encodeResponse(status: .accepted, for: req)
    }

    private func place(_ req: Request, action: String) async throws -> (UUID, ObjectStorageGateway) {
        let project = try await req.requireProject()
        try await OrganizationAccessService.requireProjectAction(action, project: project, on: req)
        let siteID = try req.requireUUIDParameter("siteId", reason: "Invalid site ID")
        guard
            let gateway = try await ObjectStorageAccountController.gateway(ofSite: siteID, for: project, on: req.db)
        else { throw ObjectStorageAccounts.missing }
        return (try project.requireID(), gateway)
    }

    private func key(
        _ req: Request, of projectID: UUID, on gateway: ObjectStorageGateway
    ) async throws -> ObjectStorageKey {
        let id = try req.requireUUIDParameter("keyId", reason: "Invalid key ID")
        guard
            let account = try await ObjectStorageAccounts.account(
                of: projectID, on: gateway.requireID(), in: req.db),
            let key = try await ObjectStorageKey.query(on: req.db).filter(\.$id == id)
                .filter(\.$account.$id == account.requireID()).with(\.$buckets).first()
        else { throw ObjectStorageKeys.missing }
        return key
    }

    /// A key does what its maker may do, and no more.
    private func requireAccess(_ access: ObjectStorageKeyAccess, to bucketIDs: [UUID], _ req: Request) async throws {
        for id in bucketIDs {
            let node = IAMNode(type: .bucket, id: id)
            guard try await req.can("bucket:read", on: node) else {
                throw Abort(.notFound, reason: "Bucket not found")
            }
            for action in access.actions {
                guard try await req.can(action, on: node) else {
                    throw Abort(.forbidden, reason: "A key with this access to the bucket takes '\(action)' on it")
                }
            }
        }
    }

    private func naming<T>(_ name: String, _ work: () async throws -> T) async throws -> T {
        do {
            return try await work()
        } catch let error as any DatabaseError where error.isConstraintFailure {
            throw Abort(.conflict, reason: "The project already has an access key named '\(name)' on this site")
        }
    }

    private func respond(
        with made: ObjectStorageKeys.Made, in projectID: UUID, on gateway: ObjectStorageGateway, _ req: Request
    ) async throws -> Response {
        await audit(.objectStorageKeyCreated, made.key, in: projectID, req)
        await sync(gateway, req)
        let response = try await ObjectStorageKeyResponse(
            from: made.key, in: projectID, on: gateway, secret: made.secret
        ).encodeResponse(status: .created, for: req)
        response.headers.cacheControl = .init(noStore: true)
        return response
    }

    private func audit(
        _ event: AuditEventType, _ key: ObjectStorageKey, in projectID: UUID, _ req: Request
    ) async {
        await req.audit.record(
            AuditRecord(
                eventType: event.rawValue,
                userID: req.actingUserID,
                username: req.auditUsername,
                apiKeyID: req.apiKey?.id,
                organizationID: try? await CrossOrgBindingGate.rootOrganizationID(
                    of: IAMNode(type: .project, id: projectID), on: req.db),
                method: req.method.rawValue,
                path: req.url.path,
                resourceType: "object-storage-keys",
                resourceID: key.id?.uuidString,
                sourceIP: req.auditClientIP,
                metadata: [
                    "name": key.name, "accessKeyId": key.accessKey, "access": key.access.rawValue,
                    "projectId": projectID.uuidString,
                    "buckets": key.buckets.map(\.name).sorted().joined(separator: ", "),
                ].merging(await req.auditActorMetadata()) { $1 }))
    }

    private func sync(_ gateway: ObjectStorageGateway, _ req: Request) async {
        guard let agent = gateway.$managingAgent.id else { return }
        await req.agentService.syncDesiredState(agentId: agent.uuidString)
    }
}
