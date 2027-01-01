import Fluent
import FluentPostgresDriver
import SQLKit
import StratoShared
import Testing
import Vapor
import VaporTesting

import AppTestSupport

@testable import App

/// Per-VM instance identity (STR-55): every VM is a first-class IAM principal,
/// named by a `workload_registrations` row created in its create transaction and
/// destroyed with it.
///
/// The identity is deliberately *not* opt-in. That is safe because of the
/// invariant these tests also pin: the registration carries no grants, so until
/// an operator writes a role binding against the principal it authenticates and
/// authorizes nothing.
@Suite("VM Instance Identity Tests", .serialized, .postgresFixture)
final class VMInstanceIdentityTests {

    private func withIdentityTestApp(
        _ test: (Application, User, Organization, Project, String) async throws -> Void
    ) async throws {
        let app = try await Application.makeForTesting()

        do {
            try await configure(app)

            let builder = TestDataBuilder(db: app.db)
            let user = try await builder.createUser(
                username: "identityuser",
                email: "identity@example.com",
                displayName: "Identity User",
                isSystemAdmin: false
            )
            let org = try await builder.createOrganization(name: "Identity Org")
            try await builder.addUserToOrganization(user: user, organization: org, role: "admin")
            user.currentOrganizationId = org.id
            try await user.save(on: app.db)

            let project = try await builder.createProject(
                name: "Identity Project",
                description: "Project for instance identity tests",
                organization: org
            )
            let token = try await user.generateAPIKey(on: app.db)

            try await test(app, user, org, project, token)

        } catch {
            try await app.shutdownForTesting()
            throw error
        }

        try await app.shutdownForTesting()
    }

    private struct CreateVMBody: Content {
        let name: String
        let imageId: UUID?
        let projectId: UUID?
        let cpu: Int?
        let memory: Int64?
        let disk: Int64?
        let networkId: UUID?
    }

    /// The `202` envelope every accepted VM mutation answers with.
    private struct AcceptedBody: Content {
        let resource: VMBody
    }

    private struct AcceptedMutationBody: Content {
        let resource: VMBody
        let targetGeneration: Int64
        let mutationId: UUID
    }

    /// The paged envelope the list endpoint answers with.
    private struct PagedBody: Content {
        let items: [VMBody]
    }

    /// The subset of `VMDetailResponse` these tests read back.
    private struct VMBody: Content {
        let id: UUID?
        let name: String
        let spiffeId: String?
        let instanceIdentityPrincipalId: UUID?
        let instanceIdentityStatus: InstanceIdentityStatus?
    }

    private func createVM(
        _ app: Application, project: Project, user: User, token: String, name: String,
        suffix: String
    ) async throws -> VMBody {
        let builder = TestDataBuilder(db: app.db)
        let image = try await builder.createImage(project: project, uploadedBy: user)
        let network = try await builder.createNetwork(name: "identity-net-\(suffix)", project: project)
        let gb = Int64(1) << 30

        var body: VMBody?
        try await app.test(.POST, "/api/vms") { req in
            req.headers.bearerAuthorization = BearerAuthorization(token: token)
            try req.content.encode(
                CreateVMBody(
                    name: name, imageId: image.id, projectId: project.id,
                    cpu: 1, memory: gb, disk: 10 * gb, networkId: try network.requireID()))
        } afterResponse: { res in
            #expect(res.status == .accepted)
            body = try res.content.decode(AcceptedBody.self).resource
        }
        return try #require(body)
    }

    private func registration(
        forVM vmID: UUID, on db: any Database
    ) async throws -> WorkloadRegistration? {
        try await WorkloadRegistration.query(on: db).filter(\.$vm.$id == vmID).first()
    }

    // MARK: - Create

    @Test("An aborted create retries with one committed audit event and quota webhook")
    func retriedCreateCommitsOnce() async throws {
        try await withIdentityTestApp { app, user, org, project, token in
            let builder = TestDataBuilder(db: app.db)
            let quota = try await builder.createResourceQuota(
                name: "retry quota", maxVCPUs: 1, project: project)
            try await WebhookSubscription(
                organizationID: try org.requireID(), projectID: try project.requireID(),
                name: "retry quota webhook", url: "https://example.invalid/webhook",
                eventTypes: [.quotaThresholdExceeded],
                signingSecret: WebhookSubscription.generateSigningSecret(),
                createdByID: try user.requireID()
            ).save(on: app.db)
            let sql = try #require(app.db as? any SQLDatabase)
            // PostgreSQL sequences are not transactional: only the first event
            // insertion aborts, after VM/volume/quota/outbox writes have occurred.
            try await sql.raw("CREATE SEQUENCE retry_create_attempt").run()
            try await sql.raw(
                """
                CREATE FUNCTION abort_first_create() RETURNS trigger LANGUAGE plpgsql AS $$
                BEGIN
                    IF NEW.resource_kind = 'virtual_machine' AND NEW.mutation = 'create'
                       AND nextval('retry_create_attempt') = 1 THEN
                        RAISE EXCEPTION 'forced transaction abort' USING ERRCODE = '40001';
                    END IF;
                    RETURN NEW;
                END $$
                """
            ).run()
            try await sql.raw(
                """
                CREATE TRIGGER abort_first_create BEFORE INSERT ON resource_events
                FOR EACH ROW EXECUTE FUNCTION abort_first_create()
                """
            ).run()
            let vm = try await createVM(
                app, project: project, user: user, token: token,
                name: "retried-create", suffix: "retry")
            let id = try #require(vm.id)
            #expect(
                try await sql.raw("SELECT last_value FROM retry_create_attempt").first(
                    decodingColumn: "last_value", as: Int.self) == 2)
            #expect(try await VM.query(on: app.db).filter(\.$name == "retried-create").count() == 1)
            #expect(try await Volume.query(on: app.db).filter(\.$vm.$id == id).count() == 1)
            #expect(
                try await ResourceEvent.query(on: app.db)
                    .filter(\.$resourceKind == .virtualMachine).filter(\.$resourceID == id)
                    .filter(\.$mutation == .create).count() == 1)
            #expect(try await WebhookDelivery.query(on: app.db).count() == 1)
            let storedQuota = try #require(try await ResourceQuota.find(quota.id, on: app.db))
            #expect(storedQuota.reservedVCPUs == 1)
            #expect(storedQuota.vmCount == 1)
        }
    }

    @Test("Contended VM creates return retryable 503 while readiness remains available")
    func createConvoyKeepsReadinessAvailable() async throws {
        try await withIdentityTestApp { app, user, _, project, token in
            let builder = TestDataBuilder(db: app.db)
            let image = try await builder.createImage(project: project, uploadedBy: user)
            let network = try await builder.createNetwork(name: "convoy-network", project: project)
            let sql = try #require(app.db as? any SQLDatabase)
            let databaseName = try #require(
                try await sql.raw("SELECT current_database() AS name").first(decodingColumn: "name", as: String.self))
            app.databases.use(
                try DatabaseStatementTimeout(milliseconds: 30_000).applying(
                    to: .postgres(
                        configuration: PostgresTestDatabases.configuration(database: databaseName),
                        maxConnectionsPerEventLoop: 2),
                    sessionTimeouts: DatabaseSessionTimeouts(
                        lockMilliseconds: 100, idleInTransactionMilliseconds: 60_000)),
                as: .psql)
            // Fixtures/configure already checked out the original driver.
            // Fluent caches drivers independently of configuration replacement.
            app.databases.reinitialize(.psql)
            let networkID = try network.requireID()
            let gib = Int64(1) << 30
            try await app.db.transaction { tx in
                try await IPAMService.lockNetworkAllocations([networkID], on: tx)
                let clock = ContinuousClock()
                let start = clock.now
                try await withThrowingTaskGroup(of: Void.self) { group in
                    for index in 0..<4 {
                        group.addTask {
                            try await app.test(.POST, "/api/vms") { req in
                                req.headers.bearerAuthorization = BearerAuthorization(token: token)
                                req.headers.replaceOrAdd(name: "Idempotency-Key", value: UUID().uuidString)
                                try req.content.encode(
                                    CreateVMBody(
                                        name: "convoy-\(index)", imageId: image.id, projectId: project.id,
                                        cpu: 1, memory: gib, disk: 10 * gib, networkId: networkID))
                            } afterResponse: { response in
                                #expect(response.status == .serviceUnavailable)
                                #expect(response.headers.first(name: "Retry-After") == "1")
                            }
                        }
                    }
                    group.addTask {
                        for _ in 0..<8 {
                            try await app.test(.GET, "/health/ready") { response in
                                #expect(response.status == .ok)
                            }
                            try await Task.sleep(for: .milliseconds(30))
                        }
                    }
                    try await group.waitForAll()
                }
                #expect(start.duration(to: clock.now) < .seconds(5))
            }
            #expect(try await VM.query(on: app.db).filter(\.$project.$id == project.requireID()).count() == 0)
            #expect(try await ResourceEvent.query(on: app.db).filter(\.$mutation == .create).count() == 0)
        }
    }

    @Test("One idempotency key creates one complete VM transaction")
    func repeatedCreateReplaysOneVM() async throws {
        try await withIdentityTestApp { app, user, _, project, token in
            let builder = TestDataBuilder(db: app.db)
            let quota = try await builder.createResourceQuota(
                name: "Idempotent create quota", project: project)
            let image = try await builder.createImage(project: project, uploadedBy: user)
            let network = try await builder.createNetwork(
                name: "idempotent-create-net", project: project)
            let gib = Int64(1) << 30
            let request = CreateVMBody(
                name: "one-transaction", imageId: image.id, projectId: project.id,
                cpu: 1, memory: gib, disk: 10 * gib,
                networkId: try network.requireID())
            let key = UUID().uuidString

            var responses: [AcceptedMutationBody] = []
            for _ in 0..<2 {
                try await app.test(.POST, "/api/vms") { req in
                    req.headers.bearerAuthorization = BearerAuthorization(token: token)
                    req.headers.replaceOrAdd(name: "Idempotency-Key", value: key)
                    try req.content.encode(request)
                } afterResponse: { response in
                    #expect(response.status == .accepted)
                    responses.append(try response.content.decode(AcceptedMutationBody.self))
                }
            }

            let first = try #require(responses.first)
            let replay = try #require(responses.last)
            let vmID = try #require(first.resource.id)
            #expect(replay.resource.id == vmID)
            #expect(replay.mutationId == first.mutationId)
            #expect(replay.targetGeneration == first.targetGeneration)

            try await app.test(.POST, "/api/vms") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
                req.headers.replaceOrAdd(name: "Idempotency-Key", value: key)
                try req.content.encode(
                    CreateVMBody(
                        name: "different-intent", imageId: image.id, projectId: project.id,
                        cpu: 1, memory: gib, disk: 10 * gib,
                        networkId: try network.requireID()))
            } afterResponse: { response in
                #expect(response.status == .unprocessableEntity)
            }

            #expect(
                try await VM.query(on: app.db).filter(\.$name == "one-transaction").count() == 1)
            #expect(
                try await VM.query(on: app.db).filter(\.$name == "different-intent").count() == 0)
            #expect(
                try await Volume.query(on: app.db).filter(\.$vm.$id == vmID).count() == 1)
            let networkInterface = try #require(
                try await VMNetworkInterface.query(on: app.db)
                    .filter(\.$vm.$id == vmID)
                    .first())
            #expect(
                try await VMInterfaceAddress.query(on: app.db)
                    .filter(\.$interface.$id == networkInterface.requireID())
                    .count() == 1)
            #expect(
                try await WorkloadRegistration.query(on: app.db).filter(\.$vm.$id == vmID).count()
                    == 1)
            #expect(
                try await ResourceEvent.query(on: app.db)
                    .filter(\.$resourceKind == .virtualMachine)
                    .filter(\.$resourceID == vmID)
                    .filter(\.$mutation == .create)
                    .filter(\.$phase == .requested)
                    .count() == 1)

            let storedQuota = try #require(try await ResourceQuota.find(quota.id, on: app.db))
            #expect(storedQuota.reservedVCPUs == 1)
            #expect(storedQuota.reservedMemory == gib)
            #expect(storedQuota.reservedStorage == 10 * gib)
            #expect(storedQuota.vmCount == 1)
            #expect(storedQuota.volumeCount == 1)
        }
    }

    @Test("A legacy create claim rebuilds its body once and still checks current VM access")
    func legacyCreateReplay() async throws {
        try await withIdentityTestApp { app, user, _, project, token in
            let builder = TestDataBuilder(db: app.db)
            let image = try await builder.createImage(project: project, uploadedBy: user)
            let network = try await builder.createNetwork(name: "legacy-net", project: project)
            let gib = Int64(1) << 30
            let request = CreateVMBody(
                name: "legacy-create", imageId: image.id, projectId: project.id,
                cpu: 1, memory: gib, disk: 10 * gib, networkId: try network.requireID())
            let key = UUID().uuidString
            let sql = try #require(app.db as? any SQLDatabase)

            try await app.test(.POST, "/api/vms") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
                req.headers.replaceOrAdd(name: "Idempotency-Key", value: key)
                try req.content.encode(request)
            } afterResponse: { res in
                #expect(res.status == .accepted)
            }
            let claim = try #require(try await IdempotencyKey.query(on: app.db).filter(\.$key == key).first())
            let vmID = try #require(claim.resourceID)
            // Older replicas could commit a mutation and lose the first response before caching it.
            try await sql.raw("UPDATE idempotency_keys SET response_body = NULL WHERE id = \(bind: claim.requireID())")
                .run()
            try await sql.raw("UPDATE vms SET name = 'reconstructed' WHERE id = \(bind: vmID)").run()
            try await app.test(.POST, "/api/vms") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
                req.headers.replaceOrAdd(name: "Idempotency-Key", value: key)
                try req.content.encode(request)
            } afterResponse: { res in
                #expect(res.status == .accepted)
                let body = try res.content.decode(AcceptedMutationBody.self)
                #expect(body.resource.name == "reconstructed")
                #expect(body.mutationId == claim.mutationID)
            }
            let stored = try #require(try await IdempotencyKey.find(claim.id, on: app.db)?.responseBody)
            try await RoleBindingService.revokeAll(
                principalType: .user, principalID: user.requireID(), on: app.db)
            try await app.test(.POST, "/api/vms") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
                req.headers.replaceOrAdd(name: "Idempotency-Key", value: key)
                try req.content.encode(request)
            } afterResponse: { res in
                #expect(res.status == .forbidden)
            }
            #expect(try await IdempotencyKey.find(claim.id, on: app.db)?.responseBody == stored)
        }
    }

    /// Simulate a transport failure outside the idempotency middleware so
    /// the first client sees no acceptance, even though dispatch has begun.
    private struct LoseAcceptance: AsyncMiddleware {
        func respond(to request: Request, chainingTo next: any AsyncResponder) async throws -> Response {
            let response = try await next.respond(to: request)
            if request.headers.first(name: "X-Lose-Acceptance") == "1", response.status == .accepted {
                return Response(status: .badGateway)
            }
            return response
        }
    }

    @Test("A failed commit frees the key and lost create and delete responses replay exactly once")
    func recoverLostVMAcceptances() async throws {
        try await withIdentityTestApp { app, user, _, project, token in
            app.middleware.use(LoseAcceptance(), at: .beginning)
            let builder = TestDataBuilder(db: app.db)
            let image = try await builder.createImage(project: project, uploadedBy: user)
            let network = try await builder.createNetwork(name: "recovery-net", project: project)
            let gib = Int64(1) << 30
            let request = CreateVMBody(
                name: "recover-me", imageId: image.id, projectId: project.id,
                cpu: 1, memory: gib, disk: 10 * gib, networkId: try network.requireID())
            let createKey = UUID().uuidString
            let deleteKey = UUID().uuidString
            let sql = try #require(app.db as? any SQLDatabase)
            // Reject the first completion after the VM writes. Subsequent
            // completions must already carry the body, before middleware runs.
            try await sql.raw("CREATE SEQUENCE claim_attempt").run()
            try await sql.raw(
                """
                CREATE FUNCTION check_vm_claim() RETURNS trigger LANGUAGE plpgsql AS $$
                BEGIN
                    IF nextval('claim_attempt') = 1 OR NEW.response_body IS NULL THEN
                        RAISE EXCEPTION 'refused claim completion';
                    END IF;
                    RETURN NEW;
                END $$
                """
            ).run()
            try await sql.raw(
                """
                CREATE TRIGGER check_vm_claim BEFORE UPDATE ON idempotency_keys
                FOR EACH ROW EXECUTE FUNCTION check_vm_claim()
                """
            ).run()

            try await app.test(.POST, "/api/vms") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
                req.headers.replaceOrAdd(name: "Idempotency-Key", value: createKey)
                try req.content.encode(request)
            } afterResponse: { res in
                #expect(res.status == .internalServerError)
            }
            #expect(try await IdempotencyKey.query(on: app.db).count() == 0)
            #expect(try await VM.query(on: app.db).filter(\.$name == request.name).count() == 0)

            try await app.test(.POST, "/api/vms") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
                req.headers.replaceOrAdd(name: "Idempotency-Key", value: createKey)
                req.headers.replaceOrAdd(name: "X-Lose-Acceptance", value: "1")
                try req.content.encode(request)
            } afterResponse: { res in
                #expect(res.status == .badGateway)
            }
            let create = try #require(try await IdempotencyKey.query(on: app.db).filter(\.$key == createKey).first())
            let vmID = try #require(create.resourceID)
            let createBody = try #require(create.responseBody)
            try await sql.raw("UPDATE vms SET name = 'changed' WHERE id = \(bind: vmID)").run()
            try await app.test(.POST, "/api/vms") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
                req.headers.replaceOrAdd(name: "Idempotency-Key", value: createKey)
                try req.content.encode(request)
            } afterResponse: { res in
                #expect(res.status == .accepted)
                #expect(Data(res.body.readableBytesView) == createBody)
                let replay = try res.content.decode(AcceptedMutationBody.self)
                #expect(replay.resource.name == request.name)
                #expect(replay.mutationId == create.mutationID)
                #expect(replay.targetGeneration == create.targetGeneration)
            }

            let path = "/api/vms/\(vmID)"
            try await app.test(.DELETE, path) { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
                req.headers.replaceOrAdd(name: "Idempotency-Key", value: deleteKey)
                req.headers.replaceOrAdd(name: "X-Lose-Acceptance", value: "1")
            } afterResponse: { res in
                #expect(res.status == .badGateway)
            }
            await app.backgroundTasks.drain(timeout: .seconds(10))
            #expect(try await VM.find(vmID, on: app.db) == nil)
            let deletion = try #require(
                try await IdempotencyKey.query(on: app.db).filter(\.$key == deleteKey).first())
            try await app.test(.DELETE, path) { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
                req.headers.replaceOrAdd(name: "Idempotency-Key", value: deleteKey)
            } afterResponse: { res in
                #expect(res.status == .accepted)
                #expect(Data(res.body.readableBytesView) == deletion.responseBody)
                let replay = try res.content.decode(AcceptedMutationBody.self)
                #expect(replay.mutationId == deletion.mutationID)
            }
            for mutation in [VMOperationKind.create, .delete] {
                #expect(
                    try await ResourceEvent.query(on: app.db)
                        .filter(\.$resourceKind == .virtualMachine).filter(\.$resourceID == vmID)
                        .filter(\.$mutation == mutation).filter(\.$phase == .requested).count() == 1)
            }
            // One aborted attempt and two commits. No redundant cache writes.
            #expect(
                try await sql.raw("SELECT last_value FROM claim_attempt").first(
                    decodingColumn: "last_value", as: Int.self) == 3)
        }
    }

    @Test("Different idempotency keys preserve two identical create intents")
    func differentKeysCreateTwoVMs() async throws {
        try await withIdentityTestApp { app, user, _, project, token in
            let builder = TestDataBuilder(db: app.db)
            let image = try await builder.createImage(project: project, uploadedBy: user)
            let network = try await builder.createNetwork(
                name: "different-keys-net", project: project)
            let gib = Int64(1) << 30
            let body = CreateVMBody(
                name: "same-display-name", imageId: image.id, projectId: project.id,
                cpu: 1, memory: gib, disk: 10 * gib,
                networkId: try network.requireID())
            var ids: [UUID] = []

            for _ in 0..<2 {
                try await app.test(.POST, "/api/vms") { req in
                    req.headers.bearerAuthorization = BearerAuthorization(token: token)
                    req.headers.replaceOrAdd(
                        name: "Idempotency-Key", value: UUID().uuidString)
                    try req.content.encode(body)
                } afterResponse: { response in
                    #expect(response.status == .accepted)
                    let accepted = try response.content.decode(AcceptedMutationBody.self)
                    ids.append(try #require(accepted.resource.id))
                }
            }

            #expect(Set(ids).count == 2)
            #expect(
                try await VM.query(on: app.db).filter(\.$name == "same-display-name").count() == 2)
        }
    }

    @Test("Creating a VM registers exactly one workload principal naming it")
    func createRegistersTheVM() async throws {
        try await withIdentityTestApp { app, user, org, project, token in
            let created = try await self.createVM(
                app, project: project, user: user, token: token, name: "identified-vm",
                suffix: "create")
            let vmID = try #require(created.id)

            let rows = try await WorkloadRegistration.query(on: app.db)
                .filter(\.$vm.$id == vmID)
                .all()
            #expect(rows.count == 1)
            let row = try #require(rows.first)

            #expect(row.kind == .workload)
            #expect(row.$organization.id == org.id)
            #expect(row.createdBy == user.id)
            // No stored label: the id in the SPIFFE path is the identity, and a
            // copy of `vm.name` would only decay. The registry hydrates it.
            #expect(row.displayName == nil)
            #expect(
                row.spiffeID
                    == GuestIdentity.spiffeID(forVM: vmID, trustDomain: PlatformTrustDomain.current))

            // The registration is a principal, and it holds nothing. This is
            // what makes always-on registration safe.
            let registrationID = try row.requireID()
            let bindings = try await RoleBinding.query(on: app.db)
                .filter(\.$principalType == IAMPrincipalType.workload.rawValue)
                .filter(\.$principalID == registrationID)
                .count()
            #expect(bindings == 0)
            #expect(created.instanceIdentityStatus == .enabled)
        }
    }

    @Test("The 202 body, the detail, the status and the list all report the same identity")
    func everyReadSurfaceReportsTheIdentity() async throws {
        try await withIdentityTestApp { app, user, org, project, token in
            let created = try await self.createVM(
                app, project: project, user: user, token: token, name: "surfaced-vm",
                suffix: "surfaces")
            let vmID = try #require(created.id)
            let expected = try #require(
                try await self.registration(forVM: vmID, on: app.db)?.spiffeID)
            let expectedPrincipalID = try #require(
                try await self.registration(forVM: vmID, on: app.db)?.id)

            // The `202` a create answers with.
            #expect(created.spiffeId == expected)
            #expect(created.instanceIdentityPrincipalId == expectedPrincipalID)
            #expect(created.instanceIdentityStatus == .enabled)

            try await app.test(.GET, "/api/vms/\(vmID)") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
            } afterResponse: { res in
                #expect(res.status == .ok)
                let detail = try res.content.decode(VMBody.self)
                #expect(detail.spiffeId == expected)
                #expect(detail.instanceIdentityPrincipalId == expectedPrincipalID)
                #expect(detail.instanceIdentityStatus == .enabled)
            }

            try await app.test(.GET, "/api/vms/\(vmID)/status") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
            } afterResponse: { res in
                #expect(res.status == .ok)
                let status = try res.content.decode(VMBody.self)
                #expect(status.spiffeId == expected)
                #expect(status.instanceIdentityPrincipalId == expectedPrincipalID)
                #expect(status.instanceIdentityStatus == .enabled)
            }

            // The list is the one surface that could have gone N+1; it resolves
            // the whole page in one query.
            try await app.test(.GET, "/api/vms") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
            } afterResponse: { res in
                #expect(res.status == .ok)
                let listed = try res.content.decode(PagedBody.self)
                let mine = try #require(listed.items.first { $0.id == vmID })
                #expect(mine.spiffeId == expected)
                #expect(mine.instanceIdentityPrincipalId == expectedPrincipalID)
                #expect(mine.instanceIdentityStatus == .enabled)
            }
        }
    }

    @Test("Project IAM lists its complete lightweight VM principal inventory")
    func projectVMPrincipalsAreScopedAndLightweight() async throws {
        try await withIdentityTestApp { app, user, org, project, token in
            let otherProject = try await TestDataBuilder(db: app.db).createProject(
                name: "Other Identity Project", description: "not requested", organization: org)
            let expected = try await self.createVM(
                app, project: project, user: user, token: token, name: "requested-project-vm",
                suffix: "requested-project")
            _ = try await self.createVM(
                app, project: otherProject, user: user, token: token, name: "other-project-vm",
                suffix: "other-project")

            try await app.test(
                .GET, "/api/projects/\(try project.requireID())/vm-principals"
            ) { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
            } afterResponse: { res in
                #expect(res.status == .ok)
                let listed = try res.content.decode(
                    [ProjectVMPrincipalController.ProjectVMPrincipalResponse].self)
                let principal = try #require(listed.first)
                #expect(listed.count == 1)
                #expect(principal.id == expected.id)
                #expect(principal.name == expected.name)
                #expect(principal.spiffeId == expected.spiffeId)
                #expect(
                    principal.instanceIdentityPrincipalId
                        == expected.instanceIdentityPrincipalId)
                #expect(principal.instanceIdentityStatus == .enabled)
            }
        }
    }

    @Test("The registry shows the VM's current name, not the one it had at create")
    func registryLabelTracksRenames() async throws {
        try await withIdentityTestApp { app, user, org, project, token in
            let admin = try await TestDataBuilder(db: app.db).createUser(
                username: "registryadmin", email: "registryadmin@example.com",
                displayName: "Registry Admin", isSystemAdmin: true)
            let adminToken = try await admin.generateAPIKey(on: app.db)

            let created = try await self.createVM(
                app, project: project, user: user, token: token, name: "before-rename",
                suffix: "rename")
            let vmID = try #require(created.id)
            let spiffeID = try #require(
                try await self.registration(forVM: vmID, on: app.db)?.spiffeID)

            let vm = try #require(try await VM.find(vmID, on: app.db))
            vm.name = "after-rename"
            try await vm.save(on: app.db)

            struct RegistrationBody: Content {
                let spiffeId: String
                let vmId: UUID?
                let displayName: String?
            }
            struct PagedRegistrations: Content {
                let items: [RegistrationBody]
                let total: Int
            }

            // Percent-encoded: a SPIFFE URI carries `:` and `//`, so a raw
            // value would not survive the query string intact.
            let encoded = try #require(
                spiffeID.addingPercentEncoding(withAllowedCharacters: .alphanumerics))

            // Filtered to the one row, which is also the diagnostic path the
            // create-conflict and backfill messages send an operator down.
            try await app.test(
                .GET, "/api/workload-registrations?spiffeId=\(encoded)"
            ) { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: adminToken)
            } afterResponse: { res in
                #expect(res.status == .ok)
                let paged = try res.content.decode(PagedRegistrations.self)
                #expect(paged.total == 1)
                let row = try #require(paged.items.first)
                #expect(row.vmId == vmID)
                // Hydrated from the VM, so it cannot show a name a rename has
                // already invalidated — which is the whole reason it is not
                // stored.
                #expect(row.displayName == "after-rename")
            }
        }
    }

    @Test("The registry filters by kind and by whether a row is VM-owned")
    func registryFilters() async throws {
        try await withIdentityTestApp { app, user, org, project, token in
            let admin = try await TestDataBuilder(db: app.db).createUser(
                username: "filteradmin", email: "filteradmin@example.com",
                displayName: "Filter Admin", isSystemAdmin: true)
            let adminToken = try await admin.generateAPIKey(on: app.db)

            let created = try await self.createVM(
                app, project: project, user: user, token: token, name: "filtered-vm",
                suffix: "filter")
            let vmID = try #require(created.id)

            // A workload row with no VM behind it, so `vmOwned` has something to
            // exclude rather than trivially matching everything.
            try await WorkloadRegistration(
                spiffeID: "spiffe://\(PlatformTrustDomain.current)/sa/filter-bystander",
                kind: .workload, organizationID: try org.requireID()
            ).save(on: app.db)

            struct RegistrationBody: Content {
                let spiffeId: String
                let vmId: UUID?
            }
            struct PagedRegistrations: Content {
                let items: [RegistrationBody]
                let total: Int
            }

            func list(_ query: String) async throws -> PagedRegistrations {
                var decoded: PagedRegistrations?
                try await app.test(.GET, "/api/workload-registrations?\(query)") { req in
                    req.headers.bearerAuthorization = BearerAuthorization(token: adminToken)
                } afterResponse: { res in
                    #expect(res.status == .ok)
                    decoded = try res.content.decode(PagedRegistrations.self)
                }
                return try #require(decoded)
            }

            // The unfiltered listing must contain *both*. This is the case that
            // caught `query[Bool.self, at:]` decoding a missing key as `false`:
            // the endpoint silently answered "every registration with no VM",
            // which is the minority of the table and looked like an empty
            // registry.
            let unfiltered = try await list("")
            #expect(unfiltered.items.contains { $0.vmId == vmID })
            #expect(unfiltered.items.contains { $0.spiffeId.hasSuffix("/sa/filter-bystander") })

            let vmOwned = try await list("vmOwned=true")
            #expect(vmOwned.items.allSatisfy { $0.vmId != nil })
            #expect(vmOwned.items.contains { $0.vmId == vmID })

            let notVMOwned = try await list("vmOwned=false")
            #expect(notVMOwned.items.allSatisfy { $0.vmId == nil })
            #expect(notVMOwned.items.contains { $0.spiffeId.hasSuffix("/sa/filter-bystander") })

            let agents = try await list("kind=agent")
            #expect(agents.items.isEmpty)

            // A bad value is a 400, not a silently narrowed page — the same rule
            // `intQuery` follows, and the reason `boolQuery` exists.
            for bad in ["kind=nonsense", "vmOwned=maybe"] {
                try await app.test(.GET, "/api/workload-registrations?\(bad)") { req in
                    req.headers.bearerAuthorization = BearerAuthorization(token: adminToken)
                } afterResponse: { res in
                    #expect(res.status == .badRequest, "\(bad)")
                }
            }
        }
    }

    @Test("The registry searches guests by name, counts every match, and names the organization of today")
    func registrySearchPagesAndNamesCurrentOrganization() async throws {
        try await withIdentityTestApp { app, user, org, project, _ in
            let builder = TestDataBuilder(db: app.db)
            let admin = try await builder.createUser(
                username: "searchadmin", email: "searchadmin@example.com",
                displayName: "Search Admin", isSystemAdmin: true)
            let adminToken = try await admin.generateAPIKey(on: app.db)

            var vmIDs: [UUID] = []
            for number in 1...3 {
                let vm = try await builder.createVM(name: "Search_me-\(number)", project: project)
                vmIDs.append(try vm.requireID())
                try await GuestIdentity.register(
                    vmID: vmIDs[number - 1], organizationID: try org.requireID(), createdBy: user.id, on: app.db)
            }
            let account = ServiceAccount(name: "search-bot", projectID: try project.requireID())
            try await account.save(on: app.db)
            try await WorkloadRegistration(
                spiffeID: "spiffe://\(PlatformTrustDomain.current)/sa/search-bot", kind: .serviceAccount,
                serviceAccountID: try account.requireID()
            ).save(on: app.db)

            struct RegistrationBody: Content {
                let vmId: UUID?
                let serviceAccountId: UUID?
                let organizationId: UUID?
            }
            struct PagedRegistrations: Content {
                let items: [RegistrationBody]
                let total: Int
            }
            func list(_ query: String) async throws -> PagedRegistrations {
                var decoded: PagedRegistrations?
                try await app.test(.GET, "/api/workload-registrations?\(query)") { req in
                    req.headers.bearerAuthorization = BearerAuthorization(token: adminToken)
                } afterResponse: { res in
                    #expect(res.status == .ok)
                    decoded = try res.content.decode(PagedRegistrations.self)
                }
                return try #require(decoded)
            }

            // "_" is a character to find here, not a wildcard.
            let first = try await list("search=search_ME&limit=2")
            let second = try await list("search=search_ME&limit=2&offset=2")
            let past = try await list("search=search_ME&limit=2&offset=4")
            #expect(first.total == 3 && first.items.count == 2)
            #expect(second.total == 3 && second.items.count == 1)
            #expect(past.total == 3 && past.items.isEmpty)
            #expect(Set((first.items + second.items).map(\.vmId)) == Set(vmIDs))
            #expect(try await list("search=me-2").items.map(\.vmId) == [vmIDs[1]])
            #expect(try await list("search=me-2&vmOwned=false").items.isEmpty)

            let bot = try await list("search=/sa/search-bot")
            #expect(bot.items.map(\.serviceAccountId) == [try account.requireID()])
            #expect(bot.items.first?.organizationId == org.id)

            // The row keeps where it was written. Its owner has moved since.
            let other = try await builder.createOrganization(name: "Next Org")
            let folder = try await builder.createOU(name: "Next Folder", description: "", organization: other)
            project.$organization.id = nil
            project.$organizationalUnit.id = try folder.requireID()
            try await project.save(on: app.db)
            #expect(try await list("search=me-2").items.first?.organizationId == other.id)
            #expect(try await list("search=/sa/search-bot").items.first?.organizationId == other.id)
        }
    }

    // MARK: - Squatting

    @Test("A squatted SPIFFE ID fails registration, and a redrawn VM id escapes it")
    func squattedIdentityIsEscapedByRedrawingTheID() async throws {
        try await withIdentityTestApp { app, user, org, project, _ in
            let orgID = try org.requireID()
            let builder = TestDataBuilder(db: app.db)
            let vm = try await builder.createVM(name: "squatted-vm", project: project)
            let vmID = try vm.requireID()

            // Simulate a legacy or directly inserted row that bypassed the
            // `/vm/` reservation and claimed the URI a VM would be minted into.
            try await WorkloadRegistration(
                spiffeID: GuestIdentity.spiffeID(
                    forVM: vmID, trustDomain: PlatformTrustDomain.current),
                kind: .workload, organizationID: orgID
            ).save(on: app.db)

            // The `spiffe_id` unique index is the interim guard, and this is the
            // failure the create path's retry wrapper catches.
            await #expect(throws: (any Error).self) {
                try await GuestIdentity.register(
                    vmID: vmID, organizationID: orgID, createdBy: user.id, on: app.db)
            }

            // And this is why the retry is the answer: `retryingOnConstraintFailure`
            // resets `vm.id` between attempts, so the next attempt composes a
            // different URI and the squat no longer applies. A migration cannot
            // do this, which is why the backfill skips and warns instead.
            let redrawn = try await builder.createVM(name: "redrawn-vm", project: project)
            let redrawnID = try redrawn.requireID()
            #expect(redrawnID != vmID)
            let registration = try await GuestIdentity.register(
                vmID: redrawnID, organizationID: orgID, createdBy: user.id, on: app.db)
            #expect(
                registration.spiffeID
                    == GuestIdentity.spiffeID(
                        forVM: redrawnID, trustDomain: PlatformTrustDomain.current))
        }
    }

    // MARK: - Delete

    @Test("Reaping a VM removes its identity and the grants that principal held")
    func reapRemovesTheIdentityAndItsBindings() async throws {
        try await withIdentityTestApp { app, user, org, project, token in
            let builder = TestDataBuilder(db: app.db)
            let vm = try await builder.createVM(name: "doomed-vm", project: project)
            let vmID = try vm.requireID()

            let row = try await GuestIdentity.register(
                vmID: vmID, organizationID: try org.requireID(), createdBy: user.id, on: app.db)
            let registrationID = try row.requireID()

            // A grant the identity holds somewhere else entirely — the kind the
            // VM's own cascade would otherwise strand.
            try await RoleBindingService.grant(
                principalType: .workload, principalID: registrationID, role: .viewer,
                nodeType: .project, nodeID: try project.requireID(), createdBy: user.id,
                on: app.db)

            // A bystander workload, to prove the sweep is scoped rather than
            // a blanket delete of every workload principal.
            let bystander = WorkloadRegistration(
                spiffeID: "spiffe://\(PlatformTrustDomain.current)/sa/bystander",
                kind: .workload, organizationID: try org.requireID())
            try await bystander.save(on: app.db)
            let bystanderID = try bystander.requireID()
            try await RoleBindingService.grant(
                principalType: .workload, principalID: bystanderID, role: .viewer,
                nodeType: .project, nodeID: try project.requireID(), createdBy: user.id,
                on: app.db)

            vm.setFixtureDesiredStatus(.absent)
            try await vm.save(on: app.db)
            let reaped = try await VM.reap(vm, on: app.db, app: app)
            #expect(reaped)

            #expect(try await self.registration(forVM: vmID, on: app.db) == nil)
            #expect(try await WorkloadRegistration.find(registrationID, on: app.db) == nil)

            func bindingCount(_ principalID: UUID) async throws -> Int {
                try await RoleBinding.query(on: app.db)
                    .filter(\.$principalType == IAMPrincipalType.workload.rawValue)
                    .filter(\.$principalID == principalID)
                    .count()
            }
            #expect(try await bindingCount(registrationID) == 0)
            #expect(try await bindingCount(bystanderID) == 1)
        }
    }

    // MARK: - Revocation

    @Test("Revoking a VM's registration leaves the VM running with no identity")
    func revocationLeavesTheVMWithoutAnIdentity() async throws {
        try await withIdentityTestApp { app, user, org, project, token in
            let admin = try await TestDataBuilder(db: app.db).createUser(
                username: "identityadmin", email: "identityadmin@example.com",
                displayName: "Identity Admin", isSystemAdmin: true)
            let adminToken = try await admin.generateAPIKey(on: app.db)

            let builder = TestDataBuilder(db: app.db)
            let vm = try await builder.createVM(name: "revoked-vm", project: project)
            let vmID = try vm.requireID()
            let row = try await GuestIdentity.register(
                vmID: vmID, organizationID: try org.requireID(), createdBy: user.id, on: app.db)

            try await app.test(.DELETE, "/api/workload-registrations/\(try row.requireID())") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: adminToken)
            } afterResponse: { res in
                #expect(res.status == .noContent)
            }

            // One-way on purpose: the VM survives, and nothing re-creates the
            // row. A self-heal would undo the only revocation lever there is.
            #expect(try await VM.find(vmID, on: app.db) != nil)
            #expect(try await self.registration(forVM: vmID, on: app.db) == nil)
            #expect(try await GuestIdentity.spiffeID(forVM: vmID, on: app.db) == nil)

            try await app.test(.GET, "/api/vms/\(vmID)") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
            } afterResponse: { res in
                #expect(res.status == .ok)
                let detail = try res.content.decode(VMBody.self)
                #expect(detail.spiffeId == nil)
                #expect(detail.instanceIdentityPrincipalId == nil)
                #expect(detail.instanceIdentityStatus == .revoked)
            }
        }
    }
}
