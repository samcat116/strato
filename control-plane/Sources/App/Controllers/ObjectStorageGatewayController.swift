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
        gateway.put("managed", use: upsertManaged)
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
                guard !existing.managed else {
                    throw Abort(
                        .conflict,
                        reason: "The site's own Ceph cluster runs this gateway. Remove it to register another one")
                }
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
            try await gateway.forgetObservation(on: db)
            let last = gateway.$managingAgent.id
            _ = try await ObjectStorageAuthority.choose(
                for: gateway, at: try await ClusterClock.read(on: db), on: db)
            try await gateway.save(on: db)
            return (gateway, Set([last, gateway.$managingAgent.id].compactMap { $0 }))
        }
        await sync(agents, req)
        return try await response(for: gateway, on: req.db)
    }

    func upsertManaged(req: Request) async throws -> Response {
        let siteID = try await req.authorizedSite(action: "site:manage").requireID()
        let input = try req.content.decodeValidated(UpsertManagedObjectStorageGatewayRequest.self)
        let secrets = req.secretsEncryption
        guard secrets.isEnabled else {
            throw Abort(
                .serviceUnavailable,
                reason: "STRATO_SECRET_ENCRYPTION_KEY must be configured before storing a gateway's keys")
        }
        let gateway = try await req.db.transaction { db in
            guard let cluster = try await ManagedCephCluster.locked(at: siteID, on: db) else {
                throw Abort(.conflict, reason: "This site has no Ceph cluster that Strato runs")
            }
            try await Site.lockMembership(siteID, for: .update, on: db)
            return try await ManagedObjectStorageGateway.upsert(input, on: cluster, secrets: secrets, on: db)
        }
        await req.agentService.syncDesiredStateToFleet()
        // Accepted, not created: the storage controller is only starting.
        let response = Response(status: .accepted)
        try response.content.encode(try await self.response(for: gateway, on: req.db))
        return response
    }

    func delete(req: Request) async throws -> HTTPStatus {
        let siteID = try await req.authorizedSite(action: "site:manage").requireID()
        let abandonsAccounts = try req.query.get(Bool?.self, at: "abandonAccounts") ?? false
        if abandonsAccounts, try await Self.gateway(of: siteID, on: req.db)?.managed == true {
            // The pools would keep everything, and nobody could reach it.
            throw Abort(
                .conflict,
                reason: "This gateway stops when it is removed, so projects' space on it can't be abandoned. Delete it "
                    + "instead")
        }
        if abandonsAccounts, let id = try await Self.gateway(of: siteID, on: req.db)?.requireID() {
            // One transaction each, as every project has its own lock.
            for account in try await ObjectStorageAccount.query(on: req.db).filter(\.$gateway.$id == id).all() {
                try await DatabaseTransactionRetry.run(on: req.db) { db in
                    try await ObjectStorageAccounts.forget(
                        account.requireID(), projectID: account.$project.id, in: db)
                }
            }
        }
        let (agent, wasManaged) = try await req.db.transaction { db in
            // Also without a gateway on it. The cluster comes first wherever both
            // are locked.
            let cluster = try await ManagedCephCluster.locked(at: siteID, on: db)
            guard let id = try await Self.gateway(of: siteID, on: db)?.requireID(),
                let gateway = try await ObjectStorageAuthority.locked(id, on: db)
            else { throw Self.missing }
            guard try await gateway.isUnused(on: db) else {
                throw Abort(
                    .conflict,
                    reason: "Projects have object storage on this gateway. Delete it first, or set 'abandonAccounts' "
                        + "to leave it on the gateway without Strato")
            }
            let secretIDs = [gateway.$secretKey.id, gateway.$certificateKey.id].compactMap { $0 }
            try await gateway.delete(on: db)
            try await StoredSecret.query(on: db).filter(\.$id ~~ secretIDs).delete()
            if gateway.managed, let cluster {
                cluster.contents?.objectGateway = nil
                _ = try await ManagedCephCluster.replan(cluster, at: try await ClusterClock.read(on: db), on: db)
                try await cluster.save(on: db)
            }
            return (gateway.$managingAgent.id, gateway.managed)
        }
        if wasManaged {
            await req.agentService.syncDesiredStateToFleet()
        } else {
            await sync(Set([agent].compactMap { $0 }), req)
        }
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
            from: gateway, managed: try await ManagedObjectStorageGateway.response(for: gateway, at: instant, on: db),
            managingAgentIssue: try await ObjectStorageAuthority.issue(of: gateway, at: instant, on: db),
            at: instant.date)
    }

    private func sync(_ agents: Set<UUID>, _ req: Request) async {
        for agent in agents { await req.agentService.syncDesiredState(agentId: agent.uuidString) }
    }
}
