import Fluent
import Foundation
import StratoShared
import Testing
import Vapor
import VaporTesting

import AppTestSupport
@testable import App

@Suite("S3 buckets", .serialized, .postgresFixture)
struct ObjectStorageBucketTests {
    private typealias Bucket = ObjectStorageBucketResponse
    private struct ErrorBody: Content { let reason: String }

    /// A project with space on a site's gateway, and the agent that looks after it.
    private struct Space {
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

        func made(_ name: String = "assets", _ more: String = "") async throws -> Bucket {
            let response = try await create(name, more)
            #expect(response.status == .ok, "\(response.body.string)")
            return try response.content.decode(Bucket.self)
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

        func current(_ id: UUID) async throws -> Bucket {
            try await send(.GET, "/api/buckets/\(id)").content.decode(Bucket.self)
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
        func report(_ desired: DesiredObjectStorage, _ change: (inout ObservedObjectBucket) -> Void = { _ in })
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
                        })
                })
            await fixture.app.agentService.applyObservedStateReport(
                try MessageEnvelope(message: report), fromAgentKey: row.identity.key)
        }
    }

    private func withSpace(_ test: (Space) async throws -> Void) async throws {
        try await withManagedCephFixture { fixture in
            let agent = try await fixture.addAgent("a", capabilities: [AgentProtocolCompatibility.objectStorage])
            let space = Space(fixture: fixture, agent: agent)
            let gateway = #"{"endpoint":"https://s3.example.com","accessKey":"admin","secretKey":"secret"}"#
            let path = "/api/sites/\(try fixture.site.requireID())/object-storage"
            #expect(try await space.send(.PUT, path, gateway).status == .ok)
            try await space.reserve(for: fixture.project)
            try await test(space)
        }
    }

    @Test("A bucket is made, changed and deleted by the site's agent")
    func lifecycle() async throws {
        try await withSpace { space in
            let made = try await space.made("assets", #","expirationDays":30,"labels":{"tier":"web"}"#)
            #expect((made.status, made.expirationDays, made.versioning) == (.pending, 30, false))
            #expect((made.publicUrl, made.labels) == (nil, ["tier": "web"]))
            var desired = try await space.desired()
            var wanted = try #require(desired.accounts.values.first?.buckets.values.first)
            #expect((wanted.name, wanted.expirationDays, wanted.publicRead) == ("assets", 30, false))
            #expect(!wanted.hasNoncurrentExpirationDays && !wanted.hasEmptying)
            try await space.report(desired)
            #expect(try await space.current(made.id).status == .ready)

            let path = "/api/buckets/\(made.id)"
            // Agents aren't told about labels, so nothing has to happen for them.
            var changed = try await space.send(.PUT, path, #"{"labels":{}}"#).content.decode(Bucket.self)
            #expect((changed.status, changed.labels) == (.ready, [:]))
            let change = #"{"versioning":true,"publicRead":true,"expirationDays":0,"noncurrentExpirationDays":7}"#
            changed = try await space.send(.PUT, path, change).content.decode(Bucket.self)
            #expect((changed.status, changed.expirationDays, changed.noncurrentExpirationDays) == (.pending, nil, 7))
            let tenant = try #require(desired.accounts.values.first?.tenant)
            #expect(changed.publicUrl == "https://s3.example.com/\(tenant):assets/")
            // News about the earlier settings says nothing about these.
            try await space.report(desired)
            #expect(try await space.current(made.id).status == .pending)
            desired = try await space.desired()
            wanted = try #require(desired.accounts.values.first?.buckets.values.first)
            #expect((wanted.versioning, wanted.publicRead, wanted.hasExpirationDays) == (true, true, false))
            try await space.report(desired) { $0.lastError = "Out of order" }
            #expect(try await space.current(made.id).lastError == "Out of order")
            try await space.report(desired)
            #expect(try await space.current(made.id).status == .ready)

            #expect(try await space.send(.DELETE, path).status == .accepted)
            #expect(try await space.send(.DELETE, path).status == .accepted)
            #expect(try await space.send(.PUT, path, change).status == .conflict)
            #expect(try await space.create().status == .conflict)
            try await space.report(desired)
            #expect(try await space.current(made.id).status == .deleting)
            try await space.report(try await space.desired())
            #expect(try await space.send(.GET, path).status == .notFound)
            _ = try await space.made()
        }
    }

    @Test("A bucket that still holds objects is kept, until it was emptied")
    func emptying() async throws {
        try await withSpace { space in
            let id = try await space.made().id
            let path = "/api/buckets/\(id)"
            _ = try await space.send(.DELETE, path)
            let refused = try await space.desired()
            try await space.report(refused) { $0.holdsObjects = true }
            var bucket = try await space.current(id)
            #expect((bucket.status, bucket.deletionError?.contains("Empty it first")) == (.pending, true))
            // The same report again, now that nobody wants it deleted.
            try await space.report(refused)
            #expect(try await space.current(id).deletionError != nil)
            try await space.report(try await space.desired())
            #expect(try await space.current(id).status == .ready)

            bucket = try await space.send(.POST, path + "/empty").content.decode(Bucket.self)
            #expect((bucket.isEmptying, bucket.deletionError) == (true, nil))
            #expect(try await space.send(.POST, path + "/empty").status == .accepted)
            #expect(try await space.send(.DELETE, path).status == .conflict)
            var desired = try await space.desired()
            #expect(desired.accounts.values.first?.buckets.values.first?.emptying == 1)
            try await space.report(desired) {
                $0.clearEmptied()
            }
            #expect(try await space.current(id).isEmptying)
            try await space.report(desired) { $0.emptyingError = "Object lock still protects 1 version" }
            bucket = try await space.current(id)
            #expect((bucket.isEmptying, bucket.emptyingError != nil) == (false, true))
            // It is over, so an agent must not start again.
            desired = try await space.desired()
            #expect(desired.accounts.values.first?.buckets.values.first?.hasEmptying == false)

            _ = try await space.send(.POST, path + "/empty")
            desired = try await space.desired()
            #expect(desired.accounts.values.first?.buckets.values.first?.emptying == 2)
            try await space.report(desired) { $0.emptied = 1 }
            #expect(try await space.current(id).isEmptying)
            try await space.report(desired)
            #expect(try await space.current(id).emptyingError == nil)
            _ = try await space.send(.DELETE, path)
            try await space.report(try await space.desired())
            #expect(try await space.send(.GET, path).status == .notFound)
        }
    }

    @Test("Names are unique within an organization on a site, and follow S3's rules")
    func names() async throws {
        try await withSpace { space in
            let fixture = space.fixture
            _ = try await space.made()
            #expect(try await space.create().status == .conflict)
            let organization = try #require(
                try await Organization.find(fixture.project.$organization.id, on: fixture.app.db))
            let other = try await fixture.builder.createProject(name: "B", description: "", organization: organization)
            // Without space there is no account to put it in.
            #expect(try await space.create("more", in: other).status == .conflict)
            try await space.reserve(for: other)
            #expect(try await space.create(in: other).status == .conflict)
            #expect(try await space.create("more", in: other).status == .ok)
            for name in [
                "ab", "Assets", "a.b.c", "-assets", "assets-", "xn--assets", String(repeating: "a", count: 64),
            ] {
                #expect(try await space.create(name).status == .badRequest, "\(name)")
            }
            let project = try fixture.project.requireID()
            let page = try await space.send(.GET, "/api/buckets?project_id=\(project)").content.decode(
                PagedResponse<Bucket>.self)
            #expect(page.items.map(\.name) == ["assets"])
        }
    }

    @Test("Object lock is chosen at creation, and keeps versioning on")
    func objectLock() async throws {
        try await withSpace { space in
            #expect(try await space.create("a-b", #","objectLock":true,"versioning":false"#).status == .badRequest)
            #expect(try await space.create("a-b", #","expirationDays":0"#).status == .badRequest)
            let bucket = try await space.made("a-b", #","objectLock":true"#)
            #expect(bucket.objectLock && bucket.versioning)
            #expect(
                try await space.send(.PUT, "/api/buckets/\(bucket.id)", #"{"versioning":false}"#).status
                    == .badRequest)
        }
    }

    @Test("Opening a bucket to the public takes its own permission, closing it doesn't")
    func publishing() async throws {
        try await withSpace { space in
            let fixture = space.fixture
            let editor = try await fixture.builder.createUser(username: "editor", email: "editor@example.com")
            try await fixture.builder.addUserToOrganization(
                user: editor,
                organization: try #require(
                    try await Organization.find(fixture.project.$organization.id, on: fixture.app.db)))
            try await RoleBinding(
                principalType: .user, principalID: editor.requireID(), role: .editor, nodeType: .project,
                nodeID: fixture.project.requireID()
            ).save(on: fixture.app.db)
            let token = try await editor.generateAPIKey(on: fixture.app.db)

            #expect(try await space.create("open", #","publicRead":true"#, token: token).status == .forbidden)
            let made = try await space.create("open", token: token)
            #expect(made.status == .ok)
            let path = "/api/buckets/\(try made.content.decode(Bucket.self).id)"
            let open = #"{"publicRead":true}"#
            #expect(try await space.send(.PUT, path, open, token: token).status == .forbidden)
            #expect(try await space.send(.PUT, path, open).status == .ok)
            #expect(try await space.send(.PUT, path, open, token: token).status == .ok)
            #expect(try await space.send(.PUT, path, #"{"publicRead":false}"#, token: token).status == .ok)

            #expect(try await space.create("mine", token: fixture.memberToken).status == .forbidden)
            #expect(try await space.send(.DELETE, path, token: fixture.memberToken).status == .forbidden)
            #expect(try await space.send(.POST, path + "/empty", token: fixture.memberToken).status == .forbidden)
        }
    }

    @Test("A list leaves out the buckets that the caller may not read")
    func hidden() async throws {
        try await withSpace { space in
            let fixture = space.fixture
            let (app, project) = (fixture.app, try fixture.project.requireID())
            let member = try await fixture.builder.createUser(username: "reader", email: "reader@example.com")
            try await RoleBinding(
                principalType: .user, principalID: member.requireID(), role: .viewer, nodeType: .project,
                nodeID: project
            ).save(on: app.db)
            let token = try await member.generateAPIKey(on: app.db)
            let bucket = try await space.made()
            let lists = ["/api/buckets", "/api/buckets?project_id=\(project)"]
            func names(_ path: String) async throws -> [String] {
                try await space.send(.GET, path, token: token).content.decode(PagedResponse<Bucket>.self).items
                    .map(\.name)
            }
            for list in lists { #expect(try await names(list) == ["assets"]) }

            _ = try await GuardrailStore.create(
                name: "hide-buckets", description: nil, effect: nil, node: IAMNode(type: .project, id: project),
                actions: ["bucket:read"], principalMatch: .any, resourceMatch: .any, createdBy: nil, on: app.db)
            await app.cedarPolicySet.rebuild(
                version: try await PolicySetVersionService.current(on: app.db), on: app.db)
            for list in lists { #expect(try await names(list).isEmpty) }
            #expect(try await space.send(.GET, "/api/buckets/\(bucket.id)", token: token).status == .forbidden)
        }
    }

    @Test("A list has the bucket that someone was given alone")
    func granted() async throws {
        try await withSpace { space in
            let fixture = space.fixture
            let guest = try await fixture.builder.createUser(username: "guest", email: "guest@example.com")
            let token = try await guest.generateAPIKey(on: fixture.app.db)
            func names() async throws -> [String] {
                try await space.send(.GET, "/api/buckets", token: token)
                    .content.decode(PagedResponse<Bucket>.self).items.map(\.name)
            }
            let bucket = try await space.made()
            _ = try await space.made("logs")
            #expect(try await names().isEmpty)
            try await RoleBinding(
                principalType: .user, principalID: guest.requireID(), role: .viewer, nodeType: .bucket,
                nodeID: bucket.id
            ).save(on: fixture.app.db)
            #expect(try await names() == ["assets"])
        }
    }

    @Test("A policy can name a bucket by its name")
    func lookupByName() async throws {
        try await withSpace { space in
            let made = try await space.made()
            let organization = try #require(space.fixture.project.$organization.id)
            let response = try await space.send(
                .POST, "/api/policies/lookup",
                #"{"organizationId":"\#(organization)","who":[],"where":["bucket/assets"]}"#)
            #expect(response.status == .ok, "\(response.body.string)")
            let found = try response.content.decode(AccessPolicyController.LookupResponse.self).where
            #expect(found.map(\.id) == [made.id])
            #expect(found.first?.project == space.fixture.project.name)
        }
    }

    @Test("Space with buckets can't be given up, unless the gateway is")
    func accountStays() async throws {
        try await withSpace { space in
            let fixture = space.fixture
            let bucket = try await space.made()
            let site = try fixture.site.requireID()
            let account = "/api/projects/\(try fixture.project.requireID())/object-storage/\(site)"
            let refused = try await space.send(.DELETE, account)
            #expect(refused.status == .conflict)
            #expect(try refused.content.decode(ErrorBody.self).reason.contains("still has buckets"))

            let gateway = "/api/sites/\(site)/object-storage"
            #expect(try await space.send(.DELETE, gateway).status == .conflict)
            #expect(try await space.send(.DELETE, gateway + "?abandonAccounts=true").status == .noContent)
            #expect(try await space.send(.GET, "/api/buckets/\(bucket.id)").status == .notFound)
        }
    }
}
