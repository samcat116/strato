import Fluent
import Foundation
import Vapor

/// The S3 gateway of a site. Its administrator's secret key is accepted on
/// writes only, and no response has it.
struct ObjectStorageGatewayController: RouteCollection {
    func boot(routes: any RoutesBuilder) throws {
        let gateway = routes.grouped("api", "sites", ":siteId", "object-storage")
        gateway.get(use: get)
        gateway.put(use: upsert)
        gateway.delete(use: delete)
    }

    func get(req: Request) async throws -> ObjectStorageGatewayResponse {
        let site = try await req.authorizedSite(action: "site:read")
        guard let gateway = try await Self.gateway(of: site.requireID(), on: req.db) else { throw Self.missing }
        return try await response(for: gateway, on: req.db)
    }

    func upsert(req: Request) async throws -> ObjectStorageGatewayResponse {
        let siteID = try await req.authorizedSite(action: "site:manage").requireID()
        let input = try req.content.decodeValidated(UpsertObjectStorageGatewayRequest.self)
        if input.secretKey != nil, !req.secretsEncryption.isEnabled {
            throw Abort(
                .serviceUnavailable,
                reason: "STRATO_SECRET_ENCRYPTION_KEY must be configured before storing a gateway's secret key")
        }
        let encryptedKey = try input.secretKey.map { try req.secretsEncryption.encrypt($0) }
        let (gateway, agents) = try await req.db.transaction { db in
            // The agent that is chosen mustn't leave the site meanwhile, and a
            // second request must see what the first one registered.
            try await Site.lockMembership(siteID, for: .update, on: db)
            let gateway: ObjectStorageGateway
            if let id = try await Self.gateway(of: siteID, on: db)?.requireID(),
                let existing = try await ObjectStorageAuthority.locked(id, on: db)
            {
                guard encryptedKey != nil || input.accessKey == existing.accessKey else {
                    throw Abort(.badRequest, reason: "Changing 'accessKey' also requires its 'secretKey'")
                }
                gateway = existing
                if let encryptedKey, let secret = try await StoredSecret.find(gateway.$secretKey.id, on: db) {
                    secret.encryptedValue = encryptedKey
                    try await secret.save(on: db)
                }
            } else {
                guard let encryptedKey else {
                    throw Abort(.badRequest, reason: "'secretKey' is required to register a gateway")
                }
                let secret = StoredSecret(purpose: .objectStorageGatewayKey, encryptedValue: encryptedKey)
                try await secret.save(on: db)
                gateway = ObjectStorageGateway(siteID: siteID, secretKeyRef: try secret.requireID())
            }
            gateway.endpoint = input.endpoint
            gateway.adminEndpoint = input.adminEndpoint ?? input.endpoint
            gateway.caCertificates = input.caCertificates
            gateway.accessKey = input.accessKey
            gateway.generation += 1
            // The last look was at the old settings.
            gateway.observedAt = nil
            // The projects' data stays where it is, so with any the address may
            // change but not the cluster.
            if try await gateway.isUnused(on: db) { gateway.clusterID = nil }
            gateway.release = nil
            gateway.lastError = nil
            let last = gateway.$managingAgent.id
            _ = try await ObjectStorageAuthority.choose(
                for: gateway, at: try await ClusterClock.read(on: db), on: db)
            try await gateway.save(on: db)
            return (gateway, Set([last, gateway.$managingAgent.id].compactMap { $0 }))
        }
        await sync(agents, req)
        return try await response(for: gateway, on: req.db)
    }

    func delete(req: Request) async throws -> HTTPStatus {
        let siteID = try await req.authorizedSite(action: "site:manage").requireID()
        let abandonsAccounts = try req.query.get(Bool?.self, at: "abandonAccounts") ?? false
        if abandonsAccounts, let id = try await Self.gateway(of: siteID, on: req.db)?.requireID() {
            // One transaction each, as every project has its own lock.
            for account in try await ObjectStorageAccount.query(on: req.db).filter(\.$gateway.$id == id).all() {
                try await DatabaseTransactionRetry.run(on: req.db) { db in
                    try await ObjectStorageAccounts.forget(
                        account.requireID(), projectID: account.$project.id, in: db)
                }
            }
        }
        let agent = try await req.db.transaction { db in
            guard let id = try await Self.gateway(of: siteID, on: db)?.requireID(),
                let gateway = try await ObjectStorageAuthority.locked(id, on: db)
            else { throw Self.missing }
            guard try await gateway.isUnused(on: db) else {
                throw Abort(
                    .conflict,
                    reason: "Projects have object storage on this gateway. Delete it first, or set 'abandonAccounts' "
                        + "to leave it on the gateway without Strato")
            }
            let secretID = gateway.$secretKey.id
            try await gateway.delete(on: db)
            try await StoredSecret.query(on: db).filter(\.$id == secretID).delete()
            return gateway.$managingAgent.id
        }
        await sync(Set([agent].compactMap { $0 }), req)
        return .noContent
    }

    private static let missing = Abort(.notFound, reason: "This site has no object storage gateway")

    private static func gateway(of siteID: UUID, on db: any Database) async throws -> ObjectStorageGateway? {
        try await ObjectStorageGateway.query(on: db).filter(\.$site.$id == siteID).first()
    }

    private func response(
        for gateway: ObjectStorageGateway, on db: any Database
    ) async throws -> ObjectStorageGatewayResponse {
        let instant = try await ClusterClock.read(on: db)
        return ObjectStorageGatewayResponse(
            from: gateway,
            managingAgentIssue: try await ObjectStorageAuthority.issue(of: gateway, at: instant, on: db),
            at: instant.date)
    }

    private func sync(_ agents: Set<UUID>, _ req: Request) async {
        for agent in agents { await req.agentService.syncDesiredState(agentId: agent.uuidString) }
    }
}
