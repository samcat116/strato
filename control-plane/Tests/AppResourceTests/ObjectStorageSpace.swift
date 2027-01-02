import Fluent
import Foundation
import StratoShared
import Testing
import Vapor
import VaporTesting

import AppTestSupport
@testable import App

/// A project with space on a site's gateway, and the agent that looks after it.
struct ObjectStorageSpace {
    let fixture: ManagedCephFixture
    let agent: UUID

    func create(
        _ name: String = "assets", in project: Project? = nil, _ more: String = "", token: String? = nil
    ) async throws -> TestingHTTPResponse {
        let project = try (project ?? fixture.project).requireID()
        return try await send(
            .POST, "/api/buckets",
            #"{"name":"\#(name)","projectId":"\#(project)","siteId":"\#(try fixture.site.requireID())"\#(more)}"#,
            token: token)
    }

    func made(_ name: String = "assets", _ more: String = "") async throws -> ObjectStorageBucketResponse {
        let response = try await create(name, more)
        #expect(response.status == .ok, "\(response.body.string)")
        return try response.content.decode(ObjectStorageBucketResponse.self)
    }

    func send(
        _ method: HTTPMethod, _ path: String, _ body: String? = nil, token: String? = nil
    ) async throws -> TestingHTTPResponse {
        let headers: HTTPHeaders = [
            "Authorization": "Bearer \(token ?? fixture.token)", "Content-Type": "application/json",
        ]
        var response: TestingHTTPResponse?
        try await fixture.app.test(
            method, path, headers: headers, body: body.map { ByteBuffer(string: $0) }
        ) { response = $0 }
        return try #require(response)
    }

    func current(_ id: UUID) async throws -> ObjectStorageBucketResponse {
        try await send(.GET, "/api/buckets/\(id)").content.decode(ObjectStorageBucketResponse.self)
    }

    func reserve(for project: Project) async throws {
        let path =
            "/api/projects/\(try project.requireID())/object-storage/\(try fixture.site.requireID())"
        #expect(try await send(.PUT, path, #"{"reservedGB":1}"#).status == .ok)
    }

    func desired() async throws -> DesiredObjectStorage {
        let message = try await DesiredStateAssembler(app: fixture.app).assemble(agentId: agent.uuidString)
        return try #require(message.optionalObjectStorage)
    }

    /// Reports everything in `desired` as done, except for what `change` says.
    func report(
        _ desired: DesiredObjectStorage, _ change: (inout ObservedObjectBucket) -> Void = { _ in },
        key changeKey: (inout ObservedObjectKey) -> Void = { _ in },
        role changeRole: (inout ObservedObjectRole) -> Void = { _ in }, usage: ObservedObjectAccountUsage? = nil
    )
        async throws
    {
        let row = try #require(try await Agent.find(agent, on: fixture.app.db))
        var report = ObservedStateReport(agentId: agent.uuidString, vms: [], resources: row.resources)
        report.objectStorage = ObservedObjectStorage(
            gatewayId: desired.gatewayID, generation: desired.generation, release: "tentacle",
            clusterId: "cluster-1",
            accounts: desired.accounts.values.map { account in
                ObservedObjectAccount(
                    accountId: account.accountID, generation: account.generation,
                    buckets: account.buckets.values.map {
                        var bucket = ObservedObjectBucket(
                            bucketId: $0.bucketID, generation: $0.generation, emptied: $0.optionalEmptying)
                        change(&bucket)
                        return bucket
                    },
                    keys: account.keys.values.map {
                        var key = ObservedObjectKey(keyId: $0.keyID, generation: $0.generation)
                        changeKey(&key)
                        return key
                    },
                    roles: account.roles.values.map {
                        var role = ObservedObjectRole(roleId: $0.roleID, generation: $0.generation)
                        changeRole(&role)
                        return role
                    }, usage: usage)
            })
        await fixture.app.agentService.applyObservedStateReport(
            try MessageEnvelope(message: report), fromAgentKey: row.identity.key)
    }
}

func withObjectStorageSpace(serviceRoles: Bool = false, _ test: (ObjectStorageSpace) async throws -> Void) async throws
{
    try await withManagedCephFixture { fixture in
        var capabilities = [AgentProtocolCompatibility.objectStorage]
        if serviceRoles { capabilities.append(AgentProtocolCompatibility.serviceBucketRoles) }
        let agent = try await fixture.addAgent("a", capabilities: capabilities)
        let space = ObjectStorageSpace(fixture: fixture, agent: agent)
        let gateway = #"{"endpoint":"https://s3.example.com","accessKey":"admin","secretKey":"secret"}"#
        let path = "/api/sites/\(try fixture.site.requireID())/object-storage"
        #expect(try await space.send(.PUT, path, gateway).status == .ok)
        try await space.reserve(for: fixture.project)
        try await test(space)
    }
}
