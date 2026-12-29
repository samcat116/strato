import Fluent
import Foundation
import Vapor

/// The space that projects reserve on the S3 gateways of their sites.
struct ObjectStorageAccountController: RouteCollection {
    func boot(routes: any RoutesBuilder) throws {
        let accounts = routes.grouped("api", "projects", ":projectID", "object-storage")
        accounts.get(use: list)
        let account = accounts.grouped(":siteId")
        account.get(use: get)
        account.put(use: reserve)
        account.delete(use: delete)
    }

    func list(req: Request) async throws -> [ObjectStorageAccountResponse] {
        let project = try await project(req, action: "objectstorage:read")
        return try await ObjectStorageAccount.query(on: req.db).filter(\.$project.$id == project.requireID())
            .with(\.$gateway).sort(\.$createdAt).all().map { ObjectStorageAccountResponse(from: $0, on: $0.gateway) }
    }

    func get(req: Request) async throws -> ObjectStorageAccountResponse {
        let project = try await project(req, action: "objectstorage:read")
        guard let gateway = try await gateway(req, for: project),
            let account = try await ObjectStorageAccounts.account(
                of: project.requireID(), on: gateway.requireID(), in: req.db)
        else { throw ObjectStorageAccounts.missing }
        return ObjectStorageAccountResponse(from: account, on: gateway)
    }

    func reserve(req: Request) async throws -> ObjectStorageAccountResponse {
        let project = try await project(req, action: "objectstorage:reserve")
        let input = try req.content.decodeValidated(ReserveObjectStorageRequest.self)
        guard let gateway = try await gateway(req, for: project) else { throw ObjectStorageAccounts.noGateway }
        let gatewayID = try gateway.requireID()
        let account = try await DatabaseTransactionRetry.run(on: req.db) { db in
            try await ObjectStorageAccounts.reserve(input.bytes, for: project, on: gatewayID, in: db)
        }
        await sync(gateway, req)
        return ObjectStorageAccountResponse(from: account, on: gateway)
    }

    /// The gateway has to delete the account first, so this only asks for it.
    func delete(req: Request) async throws -> Response {
        let project = try await project(req, action: "objectstorage:reserve")
        guard let gateway = try await gateway(req, for: project) else { throw ObjectStorageAccounts.missing }
        let (projectID, gatewayID) = (try project.requireID(), try gateway.requireID())
        let account = try await DatabaseTransactionRetry.run(on: req.db) { db in
            try await ObjectStorageAccounts.requestDeletion(of: projectID, on: gatewayID, in: db)
        }
        await sync(gateway, req)
        return try await ObjectStorageAccountResponse(from: account, on: gateway)
            .encodeResponse(status: .accepted, for: req)
    }

    private func project(_ req: Request, action: String) async throws -> Project {
        let project = try await req.requireProject()
        try await OrganizationAccessService.requireProjectAction(action, project: project, on: req)
        return project
    }

    /// The gateway of the site that the path names. A site that doesn't serve
    /// the project looks like one that doesn't exist, unless the project has space
    /// there from before its folder moved, which someone has to be able to give up.
    private func gateway(_ req: Request, for project: Project) async throws -> ObjectStorageGateway? {
        try await Self.gateway(
            ofSite: req.requireUUIDParameter("siteId", reason: "Invalid site ID"), for: project, on: req.db)
    }

    static func gateway(
        ofSite siteID: UUID, for project: Project, on db: any Database
    ) async throws -> ObjectStorageGateway? {
        let gateway = try await ObjectStorageGateway.query(on: db).filter(\.$site.$id == siteID).first()
        if let gateway,
            try await ObjectStorageAccounts.account(of: project.requireID(), on: gateway.requireID(), in: db) != nil
        {
            return gateway
        }
        guard let site = try await Site.find(siteID, on: db),
            try await NetworkController.siteScopeContains(project: project, site: site, on: db)
        else { throw Abort(.notFound, reason: "Site not found") }
        return gateway
    }

    private func sync(_ gateway: ObjectStorageGateway, _ req: Request) async {
        guard let agent = gateway.$managingAgent.id else { return }
        await req.agentService.syncDesiredState(agentId: agent.uuidString)
    }
}
