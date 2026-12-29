import Fluent
import Foundation
import StratoShared
import Vapor

/// The object storage part of what agents are told and what they report.
enum ObjectStorageSync {
    /// The gateway that `agent` manages. Nil for every other agent of its site,
    /// because the message carries the administrator's key.
    static func desired(
        for agent: Agent, secrets: SecretsEncryptionService, on db: any Database
    ) async throws -> DesiredObjectStorage? {
        let agentID = try agent.requireID()
        guard
            let gateway = try await ObjectStorageGateway.query(on: db).filter(\.$managingAgent.$id == agentID)
                .filter(\.$site.$id == agent.$site.id).with(\.$secretKey).first(),
            try await StorageControllerAuthority.agents(
                siteID: agent.$site.id, supporting: AgentProtocolCompatibility.objectStorage, on: db
            ).contains(agentID)
        else { return nil }
        return DesiredObjectStorage(
            gatewayId: try gateway.requireID(), generation: gateway.generation, endpoint: gateway.endpoint,
            adminEndpoint: gateway.adminEndpoint, caCertificates: gateway.caCertificates, accessKey: gateway.accessKey,
            secretKey: try secrets.decrypt(gateway.secretKey.encryptedValue))
    }

    static func record(
        _ report: ObservedObjectStorage, from agent: Agent, at instant: ClusterInstant, on db: any Database
    ) async throws {
        guard let id = UUID(uuidString: report.gatewayID) else { return }
        try await db.transaction { db in
            guard let gateway = try await ObjectStorageAuthority.locked(id, on: db),
                gateway.$managingAgent.id == agent.id, gateway.generation == report.generation
            else { return }
            if let release = report.optionalRelease { gateway.release = release }
            gateway.lastError = report.optionalLastError
            gateway.observedAt = instant.date
            try await gateway.save(on: db)
        }
    }
}
