import Fluent
import Foundation
import SQLKit
import StratoShared
import Testing
import Vapor
import VaporTesting

import AppTestSupport
@testable import App

@Suite("The S3 gateway of a site", .serialized, .postgresFixture)
struct ObjectStorageGatewayTests {
    private struct ErrorBody: Content { let reason: String }
    private typealias Gateway = ObjectStorageGatewayResponse

    private static let capability = [AgentProtocolCompatibility.objectStorage]

    private func path(_ fixture: ManagedCephFixture) throws -> String {
        "/api/sites/\(try fixture.site.requireID())/object-storage"
    }

    private func put(
        _ fixture: ManagedCephFixture, endpoint: String = "https://s3.example.com", admin: String? = nil,
        certificates: String? = nil, accessKey: String = "admin", secretKey: String? = "top-secret",
        token: String? = nil
    ) async throws -> TestingHTTPResponse {
        try await fixture.send(
            .PUT, path(fixture),
            body: UpsertObjectStorageGatewayRequest(
                endpoint: endpoint, adminEndpoint: admin, caCertificates: certificates, accessKey: accessKey,
                secretKey: secretKey), token: token)
    }

    private func current(_ fixture: ManagedCephFixture) async throws -> Gateway {
        try await fixture.send(.GET, path(fixture)).content.decode(Gateway.self)
    }

    private func desired(_ fixture: ManagedCephFixture, _ agent: UUID) async throws -> DesiredObjectStorage? {
        try await DesiredStateAssembler(app: fixture.app).assemble(agentId: agent.uuidString).optionalObjectStorage
    }

    private func report(
        _ fixture: ManagedCephFixture, _ storage: ObservedObjectStorage, from agent: UUID
    ) async throws {
        let row = try #require(try await Agent.find(agent, on: fixture.app.db))
        var report = ObservedStateReport(agentId: agent.uuidString, vms: [], resources: row.resources)
        report.objectStorage = storage
        await fixture.app.agentService.applyObservedStateReport(
            try MessageEnvelope(message: report), fromAgentKey: row.identity.key)
    }

    private func sweep(_ fixture: ManagedCephFixture) async throws {
        await ObjectStorageAuthority.sweep(app: fixture.app, at: try await ClusterClock.read(on: fixture.app.db))
    }

    @Test("One agent of the site gets a registered gateway with its key, and nobody else sees the key")
    func registration() async throws {
        try await withManagedCephFixture { fixture in
            #expect(try await fixture.send(.GET, path(fixture)).status == .notFound)
            let agents = [
                try await fixture.addAgent("a", capabilities: []),
                try await fixture.addAgent("b", capabilities: Self.capability),
                try await fixture.addAgent("c", capabilities: Self.capability),
            ]
            let response = try await put(fixture, endpoint: "https://S3.example.com/", admin: "http://[fd00::1]:7480")
            #expect(response.status == .ok)
            #expect(!response.body.string.contains("top-secret"))
            let gateway = try response.content.decode(Gateway.self)
            #expect(gateway.endpoint == "https://s3.example.com")
            #expect(gateway.adminEndpoint == "http://[fd00::1]:7480")
            #expect(gateway.health == .unknown)
            #expect(gateway.managingAgentId == agents[1])
            #expect(gateway.managingAgentIssue == nil)

            let sent = try #require(try await desired(fixture, agents[1]))
            #expect(sent.gatewayID == gateway.id?.uuidString)
            #expect(sent.endpoint == "https://s3.example.com")
            #expect(sent.adminEndpoint == "http://[fd00::1]:7480")
            #expect((sent.accessKey, sent.secretKey) == ("admin", "top-secret"))
            #expect(!sent.hasCaCertificates)
            #expect(try await desired(fixture, agents[0]) == nil)
            #expect(try await desired(fixture, agents[2]) == nil)
            let stored = try #require(try await StoredSecret.query(on: fixture.app.db).first())
            #expect(!stored.encryptedValue.contains("top-secret"))
        }
    }

    @Test("What the managing agent finds is the gateway's health, and only its report counts")
    func reports() async throws {
        try await withManagedCephFixture { fixture in
            let agent = try await fixture.addAgent("a", capabilities: Self.capability)
            let other = try await fixture.addAgent("b", capabilities: Self.capability)
            let id = try #require(try await put(fixture).content.decode(Gateway.self).id)

            try await report(fixture, .init(gatewayId: id.uuidString, generation: 1, lastError: "no"), from: other)
            try await report(fixture, .init(gatewayId: UUID().uuidString, generation: 1, lastError: "no"), from: agent)
            #expect(try await current(fixture).health == .unknown)

            try await report(fixture, .init(gatewayId: id.uuidString, generation: 1, release: "tentacle"), from: agent)
            var gateway = try await current(fixture)
            #expect((gateway.health, gateway.release) == (.ok, "tentacle"))

            try await report(
                fixture, .init(gatewayId: id.uuidString, generation: 1, lastError: "It is down"), from: agent)
            gateway = try await current(fixture)
            #expect((gateway.health, gateway.lastError) == (.error, "It is down"))
            // It hasn't become another release.
            #expect(gateway.release == "tentacle")

            // Nobody looked at the new address yet.
            _ = try await put(fixture, endpoint: "https://other.example.com")
            gateway = try await current(fixture)
            #expect((gateway.health, gateway.lastError, gateway.release) == (.unknown, nil, nil))
            // The agent may not know of it yet either.
            try await report(fixture, .init(gatewayId: id.uuidString, generation: 1, release: "tentacle"), from: agent)
            #expect(try await current(fixture).health == .unknown)

            try await report(fixture, .init(gatewayId: id.uuidString, generation: 2, release: "tentacle"), from: agent)
            let row = try #require(try await ObjectStorageGateway.find(id, on: fixture.app.db))
            row.observedAt = Date().addingTimeInterval(-3600)
            try await row.save(on: fixture.app.db)
            #expect(try await current(fixture).health == .unknown)
        }
    }

    @Test("Another agent takes over only once the last one has certainly stopped")
    func takeover() async throws {
        try await withManagedCephFixture { fixture in
            let agent = try await fixture.addAgent("a", capabilities: Self.capability)
            _ = try await put(fixture)
            let other = try await fixture.addAgent("b", capabilities: Self.capability)
            try await sweep(fixture)
            #expect(try await current(fixture).managingAgentId == agent)

            // Offline, but its last orders may still be running.
            let row = try #require(try await Agent.find(agent, on: fixture.app.db))
            row.lastHeartbeat = Date().addingTimeInterval(-200)
            try await row.save(on: fixture.app.db)
            try await sweep(fixture)
            var gateway = try await current(fixture)
            #expect(gateway.managingAgentId == agent)
            #expect(gateway.managingAgentIssue?.contains("'a'") == true)

            try await fixture.setOnline(false, agent: agent)
            try await sweep(fixture)
            gateway = try await current(fixture)
            #expect((gateway.managingAgentId, gateway.managingAgentIssue) == (other, nil))
            #expect(try await desired(fixture, agent) == nil)
            #expect(try await desired(fixture, other) != nil)

            // The first one coming back is no reason to change again.
            try await fixture.setOnline(true, agent: agent)
            try await sweep(fixture)
            #expect(try await current(fixture).managingAgentId == other)
        }
    }

    @Test("An agent that is forced offline or removed may still be at it for a while", arguments: [false, true])
    func forcedOut(isRemoved: Bool) async throws {
        try await withManagedCephFixture { fixture in
            let agent = try await fixture.addAgent("a", capabilities: Self.capability)
            _ = try await put(fixture)
            let other = try await fixture.addAgent("b", capabilities: Self.capability)
            let path = "/api/agents/\(agent)"
            let response = try await fixture.send(
                isRemoved ? .DELETE : .POST, isRemoved ? path : path + "/actions/force-offline")
            #expect(response.status.code < 300)
            try await sweep(fixture)
            var gateway = try await current(fixture)
            #expect(gateway.managingAgentId == (isRemoved ? nil : agent))
            #expect(gateway.managingAgentIssue?.contains(isRemoved ? "was removed" : "is offline") == true)
            #expect(try await desired(fixture, other) == nil)

            let later = try await ClusterClock.read(on: fixture.app.db).date.addingTimeInterval(-600)
            if isRemoved {
                let row = try #require(try await ObjectStorageGateway.query(on: fixture.app.db).first())
                #expect(row.managedUntil != nil)
                row.managedUntil = later
                try await row.save(on: fixture.app.db)
            } else {
                let row = try #require(try await Agent.find(agent, on: fixture.app.db))
                row.lastHeartbeat = later
                try await row.save(on: fixture.app.db)
            }
            try await sweep(fixture)
            gateway = try await current(fixture)
            #expect((gateway.managingAgentId, gateway.managingAgentIssue) == (other, nil))
            #expect(try await ObjectStorageGateway.query(on: fixture.app.db).first()?.managedUntil == nil)
        }
    }

    @Test("An agent that is too old for its task loses it once it can be told")
    func outdated() async throws {
        try await withManagedCephFixture { fixture in
            let agent = try await fixture.addAgent("a", capabilities: Self.capability)
            _ = try await put(fixture)
            let row = try #require(try await Agent.find(agent, on: fixture.app.db))
            row.lastHeartbeat = Date().addingTimeInterval(-200)
            try await row.save(on: fixture.app.db)
            try await #require(fixture.app.db as? any SQLDatabase).raw(
                """
                UPDATE agents SET protocol_capabilities = '["storage/object-storage-v1"]'::jsonb
                WHERE id = \(bind: agent)
                """
            ).run()
            #expect(try await desired(fixture, agent) == nil)
            let other = try await fixture.addAgent("b", capabilities: Self.capability)
            try await sweep(fixture)
            #expect(try await current(fixture).managingAgentId == agent)

            try await fixture.setOnline(true, agent: agent)
            #expect(try await current(fixture).managingAgentIssue?.contains("too old") == true)
            try await sweep(fixture)
            let gateway = try await current(fixture)
            #expect((gateway.managingAgentId, gateway.managingAgentIssue) == (other, nil))
        }
    }

    @Test("A gateway waits for an agent that can manage it")
    func noAgent() async throws {
        try await withManagedCephFixture { fixture in
            _ = try await fixture.addAgent("old", capabilities: [])
            let gateway = try await put(fixture).content.decode(Gateway.self)
            #expect(gateway.managingAgentId == nil)
            #expect(gateway.managingAgentIssue?.contains("No agent") == true)
            let agent = try await fixture.addAgent("new", capabilities: Self.capability)
            try await sweep(fixture)
            #expect(try await current(fixture).managingAgentId == agent)
        }
    }

    @Test("A change keeps the stored key unless it names another administrator")
    func changes() async throws {
        try await withManagedCephFixture { fixture in
            let agent = try await fixture.addAgent("a", capabilities: Self.capability)
            #expect(try await put(fixture, secretKey: nil).status == .badRequest)
            let id = try await put(fixture).content.decode(Gateway.self).id
            #expect(try await put(fixture, accessKey: "other", secretKey: nil).status == .badRequest)

            let changed = try await put(fixture, endpoint: "https://new.example.com", secretKey: nil)
            #expect(try changed.content.decode(Gateway.self).id == id)
            var sent = try #require(try await desired(fixture, agent))
            #expect((sent.endpoint, sent.adminEndpoint) == ("https://new.example.com", "https://new.example.com"))
            #expect((sent.accessKey, sent.secretKey) == ("admin", "top-secret"))

            #expect(try await put(fixture, accessKey: "other", secretKey: "second").status == .ok)
            sent = try #require(try await desired(fixture, agent))
            #expect((sent.accessKey, sent.secretKey) == ("other", "second"))
            #expect(try await StoredSecret.query(on: fixture.app.db).count() == 1)
        }
    }

    @Test(
        "Refuses what can't be a gateway's URL",
        arguments: [
            "", "s3.example.com", "ftp://s3.example.com", "https://", "https://s3.example.com/path",
            "https://user:pw@s3.example.com", "https://s3.example.com?x=1", "https://s3.example.com:70000",
        ])
    func urls(url: String) {
        #expect(throws: Abort.self) {
            var request = UpsertObjectStorageGatewayRequest(endpoint: url, accessKey: "a", secretKey: "b")
            try request.validate()
        }
    }

    @Test("Refuses certificates and keys that can't be right")
    func otherSettings() async throws {
        try await withManagedCephFixture { fixture in
            let certificates = try await put(fixture, certificates: "not PEM")
            #expect(certificates.status == .badRequest)
            #expect(try await put(fixture, accessKey: "with space").status == .badRequest)
            #expect(try await put(fixture, secretKey: "").status == .badRequest)
            #expect(try await fixture.send(.GET, path(fixture)).status == .notFound)
        }
    }

    @Test("Members can't change the gateway, and removing it removes its key")
    func removal() async throws {
        try await withManagedCephFixture { fixture in
            let agent = try await fixture.addAgent("a", capabilities: Self.capability)
            #expect(try await put(fixture, token: fixture.memberToken).status == .forbidden)
            _ = try await put(fixture)
            #expect(
                try await fixture.send(.DELETE, path(fixture), token: fixture.memberToken).status == .forbidden)
            #expect(try await fixture.send(.DELETE, path(fixture)).status == .noContent)
            #expect(try await fixture.send(.DELETE, path(fixture)).status == .notFound)
            #expect(try await StoredSecret.query(on: fixture.app.db).count() == 0)
            #expect(try await desired(fixture, agent) == nil)
        }
    }

    @Test("A site keeps its gateway from being forgotten")
    func siteRemoval() async throws {
        try await withManagedCephFixture { fixture in
            _ = try await put(fixture)
            let site = "/api/sites/\(try fixture.site.requireID())"
            let refused = try await fixture.send(.DELETE, site)
            #expect(refused.status == .conflict)
            #expect(try refused.content.decode(ErrorBody.self).reason.contains("object storage"))
            _ = try await fixture.send(.DELETE, path(fixture))
            #expect(try await fixture.send(.DELETE, site).status == .noContent)
        }
    }
}
