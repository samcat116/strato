import Fluent
import Foundation
import SQLKit
import StratoShared
import Synchronization
import Testing
import Vapor
import VaporTesting

import AppTestSupport
@testable import App

@Suite("Buckets for VMs without access keys", .serialized, .postgresFixture)
struct ObjectStorageRoleTests {
    private static let issuer = "https://strato.example.com/api/public/identity"

    private func withVM(_ test: (ObjectStorageSpace, VM) async throws -> Void) async throws {
        try await withObjectStorageSpace(serviceRoles: true) { space in
            let app = space.fixture.app
            app.identityTokenIssuer = try IdentityTokenIssuer(
                issuer: Self.issuer, source: StaticJWTAuthoritySource(), logger: app.logger)
            try await test(space, try await vm("web", in: space.fixture.project, of: space))
        }
    }

    private func vm(_ name: String, in project: Project, of space: ObjectStorageSpace) async throws -> VM {
        let vm = try await space.fixture.builder.createVM(name: name, project: project)
        vm.hypervisorId = space.agent.uuidString
        try await vm.save(on: space.fixture.app.db)
        try await attachBootVolume(to: vm, on: space.agent.uuidString, using: space.fixture.app.db)
        _ = try await GuestIdentity.register(
            vmID: try vm.requireID(), organizationID: nil, createdBy: nil, on: space.fixture.app.db)
        return vm
    }

    private func path(_ vm: VM, _ bucket: UUID? = nil) throws -> String {
        "/api/vms/\(try vm.requireID())/buckets" + (bucket.map { "/\($0)" } ?? "")
    }

    private func grant(
        _ access: String = "read", to bucket: UUID, for vm: VM, _ space: ObjectStorageSpace, token: String? = nil
    ) async throws -> TestingHTTPResponse {
        try await space.send(.PUT, try path(vm, bucket), #"{"access":"\#(access)"}"#, token: token)
    }

    private func decoded(_ response: TestingHTTPResponse) throws -> VMBucketAccessResponse {
        #expect(response.status == .ok, "\(response.body.string)")
        return try response.content.decode(VMBucketAccessResponse.self)
    }

    private func current(_ vm: VM, _ space: ObjectStorageSpace) async throws -> VMBucketAccessResponse {
        try decoded(try await space.send(.GET, try path(vm)))
    }

    private func wanted(_ space: ObjectStorageSpace) async throws -> [DesiredObjectRole] {
        try await space.desired().accounts.values.flatMap(\.roles.values)
    }

    /// What the VM's host hands out credentials for.
    private func published(
        _ vm: VM, _ space: ObjectStorageSpace, on host: UUID? = nil
    ) async throws -> InstanceBucketAccess? {
        let message = try await DesiredStateAssembler(app: space.fixture.app)
            .assemble(agentId: (host ?? space.agent).uuidString)
        let metadata = try #require(message.vms.values.first { $0.vmID == vm.id?.uuidString }?.metadata)
        return metadata.hasBucketAccess ? metadata.bucketAccess : nil
    }

    @Test("Rolling upgrades deliver VM changes and require a capable session to confirm service revocation")
    func rollingUpgrade() async throws {
        try await withVM { space, vm in
            let fixture = space.fixture
            let db = fixture.app.db
            let bucket = try await space.made()
            let account = ServiceAccount(name: "ci", projectID: try fixture.project.requireID())
            try await account.create(on: db)
            let id = try account.requireID()
            let path = "/api/service-accounts/\(id)"
            let grantPath = "\(path)/buckets/\(bucket.id)"
            let body = #"{"access":"read"}"#
            #expect(try await space.send(.PUT, grantPath, body).status == .conflict)
            let domain = fixture.app.controlPlaneConfiguration.requiredString(.spireTrustDomain)
            let subject = "spiffe://\(domain)/ci/build"
            let registration = WorkloadRegistration(spiffeID: subject, kind: .serviceAccount, serviceAccountID: id)
            try await registration.create(on: db)
            let v5 = ["storage/object-storage-v5"]
            let both = v5 + [AgentProtocolCompatibility.serviceBucketRoles]
            func reconnect(_ offer: [String], _ agreement: [String]) async throws {
                try await db.requireSQL().raw(
                    """
                    UPDATE agents SET protocol_capabilities = to_jsonb(\(bind: offer)::text[]),
                        protocol_agreed_capabilities = to_jsonb(\(bind: agreement)::text[])
                    WHERE id = \(bind: space.agent)
                    """
                ).run()
            }
            _ = try decoded(try await grant(to: bucket.id, for: vm, space))
            try await reconnect(v5, v5)
            let legacy = try await space.desired()
            #expect(!legacy.hasManagesServiceRoles)
            #expect(try await wanted(space).first?.hasSpiffeID == true)
            try await space.report(legacy)
            #expect(try await current(vm, space).status == .ready)
            #expect(try await space.send(.PUT, grantPath, body).status == .conflict)
            _ = try decoded(try await space.send(.DELETE, try self.path(vm, bucket.id)))
            try await reconnect(both, v5)
            #expect(try await space.send(.PUT, grantPath, body).status == .conflict)
            #expect(try await wanted(space).first?.reads.values == [])
            try await space.report(space.desired())
            #expect(try await current(vm, space).status == nil)

            try await reconnect(both, both)
            #expect(try await space.send(.PUT, grantPath, body).status == .ok)
            let full = try await space.desired()
            #expect(full.managesServiceRoles)
            #expect(try await wanted(space).first?.serviceAccountSubjects.values == [subject])
            try await space.report(full)
            typealias Site = ServiceAccountController.BucketSite
            func sites() async throws -> [Site] {
                try await space.send(.GET, "\(path)/buckets").content.decode([Site].self)
            }
            #expect(try await sites().first?.status == .ready)
            let bucketPath = "/api/buckets/\(bucket.id)"
            #expect(try await space.send(.DELETE, bucketPath).status == .conflict)
            try await reconnect(v5, v5)
            #expect(try await sites().first?.status == .error)
            #expect(try await wanted(space).isEmpty)
            #expect(try await space.send(.DELETE, grantPath).status == .ok)
            #expect(try await sites().first?.lastError == ServiceBucketRoles.upgradeRequired)
            #expect(try await space.send(.DELETE, path).status == .conflict)
            #expect(try await space.send(.DELETE, bucketPath).status == .conflict)
            try await reconnect(both, both)
            let cleanup = try await space.desired()
            #expect(cleanup.managesServiceRoles)
            try await reconnect(both, v5)
            try await space.report(cleanup)
            try await reconnect(both, both)
            #expect(try await sites().first?.status == .deleting)
            try await space.report(cleanup)
            #expect(try await sites().isEmpty)
            #expect(try await space.send(.DELETE, bucketPath).status == .accepted)
            #expect(try await space.send(.DELETE, path).status == .noContent)
        }
    }

    @Test("Service grants isolate projects, rotate after identity removal and ignore earlier reports")
    func serviceGrants() async throws {
        try await withVM { space, vm in
            let fixture = space.fixture
            let db = fixture.app.db
            let bucket = try await space.made()
            let account = ServiceAccount(name: "ci", projectID: try fixture.project.requireID())
            try await account.create(on: db)
            let id = try account.requireID()
            let path = "/api/service-accounts/\(id)"
            let grantPath = "\(path)/buckets/\(bucket.id)"
            let body = #"{"access":"read"}"#
            #expect(try await space.send(.PUT, grantPath, body).status == .conflict)
            let domain = fixture.app.controlPlaneConfiguration.requiredString(.spireTrustDomain)
            let subject = "spiffe://\(domain)/ci/build"
            let registration = WorkloadRegistration(spiffeID: subject, kind: .serviceAccount, serviceAccountID: id)
            try await registration.create(on: db)
            let foreign = WorkloadRegistration(
                spiffeID: "spiffe://other.invalid/ci/build", kind: .serviceAccount, serviceAccountID: id)
            try await foreign.create(on: db)
            #expect(try await space.send(.PUT, grantPath, body, token: fixture.memberToken).status == .forbidden)
            let organization = try #require(try await Organization.find(fixture.project.$organization.id, on: db))
            let other = try await fixture.builder.createProject(
                name: "other", description: "", organization: organization)
            let stranger = ServiceAccount(name: "other", projectID: try other.requireID())
            try await stranger.create(on: db)
            let wrong = "/api/service-accounts/\(try stranger.requireID())/buckets/\(bucket.id)"
            #expect(try await space.send(.PUT, wrong, body).status == .notFound)

            typealias Site = ServiceAccountController.BucketSite
            let granted = try await space.send(.PUT, grantPath, body)
            #expect(granted.status == .ok, "\(granted.body.string)")
            let site = try #require(try granted.content.decode([Site].self).first)
            #expect(site.status == .pending && site.endpoint == "https://s3.example.com")
            #expect(site.roleArn.contains(":role/strato-sa-"))
            #expect(site.buckets.first?.access == .read)
            _ = try decoded(try await grant(to: bucket.id, for: vm, space))
            let desired = try await space.desired()
            let roles = desired.accounts.values.flatMap(\.roles.values)
            let role = try #require(roles.first { $0.hasServiceAccountSubjects })
            #expect(role.serviceAccountSubjects.values == [subject])
            #expect(role.reads.values == [bucket.name] && role.writes.values.isEmpty)
            #expect(roles.contains { $0.hasSpiffeID && !$0.hasServiceAccountSubjects })
            try await space.report(desired)
            let ready = try await space.send(.GET, "\(path)/buckets")
            #expect(try ready.content.decode([Site].self).first?.status == .ready)

            // An API-only registration cannot change which local workloads use the site role.
            let foreignPath = "\(path)/registrations/\(try foreign.requireID())"
            #expect(try await space.send(.DELETE, foreignPath).status == .noContent)
            let unchanged = try await space.send(.GET, "\(path)/buckets").content.decode([Site].self)
            #expect(unchanged.first?.roleArn == site.roleArn)
            #expect(unchanged.first?.status == .ready)

            let removal = "\(path)/registrations/\(try registration.requireID())"
            #expect(try await space.send(.DELETE, removal).status == .noContent)
            try await space.report(desired)
            let rotated = try #require(try await wanted(space).first { $0.hasServiceAccountSubjects })
            #expect(rotated.roleID != role.roleID && rotated.serviceAccountSubjects.values.isEmpty)
            let blocked = try await space.send(.GET, "\(path)/buckets")
            #expect(try blocked.content.decode([Site].self).first?.status == .error)

            #expect(try await space.send(.DELETE, grantPath).status == .ok)
            try await space.report(space.desired())
            let empty = try await space.send(.GET, "\(path)/buckets")
            #expect(try empty.content.decode([Site].self).isEmpty)
            #expect(try await wanted(space).count == 1)
        }
    }

    @Test("Excess SPIFFE registrations cannot take down an active service role")
    func serviceRegistrationLimit() async throws {
        try await withVM { space, _ in
            let fixture = space.fixture
            let db = fixture.app.db
            let bucket = try await space.made()
            let owner = ServiceAccount(name: "ci", projectID: try fixture.project.requireID())
            try await owner.create(on: db)
            let id = try owner.requireID()
            let domain = fixture.app.controlPlaneConfiguration.requiredString(.spireTrustDomain)
            for index in 1...DesiredObjectRole.maxServiceSubjects {
                try await WorkloadRegistration(
                    spiffeID: "spiffe://\(domain)/ci/job-\(index)", kind: .serviceAccount, serviceAccountID: id
                ).create(on: db)
            }
            let path = "/api/service-accounts/\(id)"
            let grant = try await space.send(.PUT, "\(path)/buckets/\(bucket.id)", #"{"access":"readWrite"}"#)
            #expect(grant.status == .ok)
            let before = try await wanted(space)
            #expect(before.first?.writes.values == [bucket.name])
            let extra = #"{"spiffeId":"spiffe://\#(domain)/ci/extra"}"#
            #expect(try await space.send(.POST, "\(path)/registrations", extra).status == .conflict)
            #expect(try await wanted(space) == before)
            let count = try await WorkloadRegistration.query(on: db).filter(\.$serviceAccount.$id == id).count()
            #expect(count == DesiredObjectRole.maxServiceSubjects)
        }
    }

    @Test("A VM gets a role for its buckets, and its host hands out credentials once the gateway has it")
    func lifecycle() async throws {
        try await withVM { space, vm in
            let buckets = [try await space.made("one-bucket"), try await space.made("two-bucket")]
            #expect(try await current(vm, space).status == nil)
            var access = try decoded(try await grant(to: buckets[0].id, for: vm, space))
            #expect((access.status, access.buckets.map(\.name)) == (.pending, ["one-bucket"]))
            access = try decoded(try await grant("readWrite", to: buckets[1].id, for: vm, space))
            #expect(access.endpoint == "https://s3.example.com")

            let desired = try await space.desired()
            #expect(desired.identityIssuer == Self.issuer)
            let role = try #require(try await wanted(space).first)
            #expect((role.reads.values, role.writes.values) == (["one-bucket"], ["two-bucket"]))
            let identity = try await GuestIdentity.spiffeID(forVM: vm.requireID(), on: space.fixture.app.db)
            #expect(role.spiffeID == identity)
            #expect(role.generation == 2)
            // The same again is no change.
            _ = try await grant(to: buckets[0].id, for: vm, space)
            #expect(try await wanted(space).first?.generation == 2)

            #expect(try await published(vm, space) == nil)
            try await space.report(desired, role: { $0.lastError = "No STS" })
            access = try await current(vm, space)
            #expect((access.status, access.lastError) == (.error, "No STS"))
            #expect(try await published(vm, space) == nil)
            try await space.report(desired)
            #expect(try await current(vm, space).status == .ready)
            let handedOut = try #require(try await published(vm, space))
            #expect((handedOut.endpoint, handedOut.roleArn) == ("https://s3.example.com", access.roleArn))
            #expect(handedOut.roleArn.hasSuffix("role/vm-\(role.roleID.lowercased())"))

            // Taking one away leaves the other.
            access = try decoded(try await space.send(.DELETE, try path(vm, buckets[1].id)))
            #expect((access.status, access.buckets.map(\.name)) == (.pending, ["one-bucket"]))
            #expect(try await published(vm, space) != nil)
            // News from before that doesn't mean that it is done.
            try await space.report(desired)
            #expect(try await current(vm, space).status == .pending)

            // Taking the last one away shows until the gateway has done it.
            access = try decoded(try await space.send(.DELETE, try path(vm, buckets[0].id)))
            #expect((access.status, access.buckets.count) == (.deleting, 0))
            #expect(try await published(vm, space) == nil)
            #expect(try await wanted(space).map { $0.reads.values + $0.writes.values } == [[]])
            try await space.report(try await space.desired())
            #expect(try await current(vm, space).status == nil)
            #expect(try await wanted(space).isEmpty)

            let events = try await AuditEvent.query(on: space.fixture.app.db)
                .filter(\.$eventType ~~ ["object_storage.vm_access_granted", "object_storage.vm_access_revoked"])
                .sort(\.$createdAt).all()
            #expect(events.map { $0.eventType.hasSuffix("granted") } == [true, true, false, false])
            #expect(events[1].metadata?["bucket"] == "two-bucket" && events[1].metadata?["access"] == "readWrite")
        }
    }

    @Test("The VM's host is told when the gateway has the role, and only then")
    func hostIsTold() async throws {
        try await withVM { space, vm in
            let app = space.fixture.app
            let store = InMemoryCoordinationStore()
            app.coordination = CoordinationService(store: store, logger: app.logger)
            let host = try await space.fixture.addAgent(
                "host", capabilities: [AgentProtocolCompatibility.objectStorage])
            let hostKey = try #require(try await Agent.find(host, on: app.db)).identity.key
            vm.hypervisorId = host.uuidString
            try await vm.save(on: app.db)
            _ = try decoded(try await grant(to: try await space.made().id, for: vm, space))

            let rung = Mutex<[String]>([])
            await store.subscribe(channel: CoordinationService.doorbellChannel) { message in
                guard let key = CoordinationService.parseDoorbell(message)?.agentKey else { return }
                rung.withLock { $0.append(key) }
            }
            /// Waits for a ring, or long enough to believe that none comes.
            func isHostTold(within attempts: Int) async throws -> Bool {
                for _ in 0..<attempts {
                    if rung.withLock({ $0.contains(hostKey) }) { return true }
                    try await Task.sleep(for: .milliseconds(20))
                }
                return false
            }
            let desired = try await space.desired()
            try await space.report(desired, role: { $0.lastError = "No STS" })
            #expect(try await !isHostTold(within: 10))
            try await space.report(desired)
            #expect(try await isHostTold(within: 250))
            #expect(try await published(vm, space, on: host) != nil)

            rung.withLock { $0 = [] }
            try await space.report(desired)
            #expect(try await !isHostTold(within: 10))
        }
    }

    @Test("Shows why the VM's host can't get credentials, until it can")
    func hostProblem() async throws {
        try await withVM { space, vm in
            let fixture = space.fixture
            let network = try await fixture.builder.createNetwork(
                name: "net", project: fixture.project, site: fixture.site)
            network.metadataEnabled = true
            try await network.save(on: fixture.app.db)
            try await VMNetworkInterface(
                vmID: vm.requireID(), logicalNetworkID: network.requireID(),
                macAddress: MACAllocator.generateCandidate().description
            ).save(on: fixture.app.db)
            _ = try decoded(try await grant(to: try await space.made().id, for: vm, space))
            try await space.report(try await space.desired())
            let other = try await fixture.addAgent("other", capabilities: [AgentProtocolCompatibility.objectStorage])

            func report(_ problem: String?, from agent: UUID) async throws {
                let row = try #require(try await Agent.find(agent, on: fixture.app.db))
                var state = ObservedVMState(vmId: try vm.requireID(), status: .running, observedGeneration: 0)
                state.optionalBucketCredentialsProblem = problem
                try await fixture.app.observedStateApplier.apply(
                    ObservedStateReport(agentId: agent.uuidString, vms: [state], resources: row.resources))
            }
            #expect(try await current(vm, space).issue == nil)
            try await report("No RSA key", from: space.agent)
            let access = try await current(vm, space)
            #expect(access.status == .ready)
            #expect(access.issue == "The VM's host can't get credentials: No RSA key")
            // Only the VM's own host has a say.
            try await report(nil, from: other)
            #expect(try await current(vm, space).issue != nil)
            try await report(nil, from: space.agent)
            #expect(try await current(vm, space).issue == nil)
            try await report("Somebody else's", from: other)
            #expect(try await current(vm, space).issue == nil)
        }
    }

    @Test("A report without news writes nothing")
    func repeatedReport() async throws {
        try await withVM { space, vm in
            let bucket = try await space.made()
            _ = try decoded(try await grant(to: bucket.id, for: vm, space))
            let path = "/api/projects/\(vm.$project.id)/object-storage/\(try space.fixture.site.requireID())"
            let key = try await space.send(
                .POST, path + "/keys", #"{"name":"backup","access":"read","bucketIds":["\#(bucket.id)"]}"#)
            #expect(key.status == .created)
            let desired = try await space.desired()
            try await space.report(desired)

            let sql = try #require(space.fixture.app.db as? any SQLDatabase)
            /// Which transactions wrote the rows as they are.
            func writes() async throws -> [String] {
                try await sql.raw(
                    """
                    SELECT xmin::text AS written FROM object_storage_buckets
                    UNION ALL SELECT xmin::text FROM object_storage_keys
                    UNION ALL SELECT xmin::text FROM object_storage_roles
                    UNION ALL SELECT xmin::text FROM object_storage_accounts
                    """
                ).all().map { try $0.decode(column: "written", as: String.self) }
            }
            let before = try await writes()
            #expect(before.count == 4)
            try await space.report(desired)
            #expect(try await writes() == before)
        }
    }

    @Test("Access after none is a new role, so that earlier credentials stay worthless")
    func again() async throws {
        try await withVM { space, vm in
            let bucket = try await space.made()
            _ = try decoded(try await grant(to: bucket.id, for: vm, space))
            try await space.report(try await space.desired())
            let first = try #require(try await wanted(space).first)
            // Taken away and given again before the agent heard of it.
            _ = try decoded(try await space.send(.DELETE, try path(vm, bucket.id)))
            #expect(try decoded(try await grant(to: bucket.id, for: vm, space)).status == .pending)
            let roles = try await wanted(space)
            #expect(roles.count == 1 && roles.first?.roleID != first.roleID)
            #expect(try await published(vm, space) == nil)
        }
    }

    @Test("A deleted bucket or VM takes the access with it")
    func ends() async throws {
        try await withVM { space, vm in
            let buckets = [try await space.made("one-bucket"), try await space.made("two-bucket")]
            for bucket in buckets { _ = try decoded(try await grant(to: bucket.id, for: vm, space)) }
            try await space.report(try await space.desired())
            _ = try await space.send(.DELETE, "/api/buckets/\(buckets[0].id)")
            #expect(try await grant("readWrite", to: buckets[0].id, for: vm, space).status == .conflict)
            try await space.report(try await space.desired())
            // The name may be somebody else's next, so the agent has to hear of it.
            let role = try #require(try await wanted(space).first)
            #expect((role.generation, role.reads.values) == (3, ["two-bucket"]))
            #expect(try await current(vm, space).status == .pending)

            // Without its identity, the VM is nobody that the gateway could let in.
            try await WorkloadRegistration.query(on: space.fixture.app.db).filter(\.$vm.$id == vm.requireID()).delete()
            #expect(try await wanted(space).first?.hasSpiffeID == false)
            #expect(try await published(vm, space) == nil)
            #expect(try await current(vm, space).issue == "The VM's identity was revoked")

            vm.desiredStatus = .absent
            try await vm.save(on: space.fixture.app.db)
            #expect(try await grant("readWrite", to: buckets[1].id, for: vm, space).status == .conflict)
            try await Volume.query(on: space.fixture.app.db).filter(\.$vm.$id == vm.requireID()).delete()
            try await vm.delete(on: space.fixture.app.db)
            #expect(try await wanted(space).isEmpty)
        }
    }

    @Test("Access takes the VM and the bucket's objects, and stays in the project")
    func permissions() async throws {
        try await withVM { space, vm in
            let fixture = space.fixture
            let bucket = try await space.made()
            #expect(try await grant(to: bucket.id, for: vm, space, token: fixture.memberToken).status == .forbidden)
            #expect(try await grant(to: UUID(), for: vm, space).status == .notFound)
            #expect(try await grant("all", to: bucket.id, for: vm, space).status == .badRequest)

            // May change the VM, but not read the bucket.
            let person = try await fixture.builder.createUser(username: "vm-person", email: "vm@example.com")
            try await RoleBindingService.grant(
                principalType: .user, principalID: person.requireID(), role: .editor, nodeType: .virtualMachine,
                nodeID: vm.requireID(), createdBy: nil, on: fixture.app.db)
            let token = try await person.generateAPIKey(on: fixture.app.db)
            #expect(try await grant(to: bucket.id, for: vm, space, token: token).status == .notFound)
            _ = try decoded(try await grant(to: bucket.id, for: vm, space))
            let shown = try decoded(try await space.send(.GET, try path(vm), token: token))
            #expect(shown.buckets.map(\.id) == [bucket.id] && shown.buckets[0].name == nil)

            let organization = try #require(
                try await Organization.find(fixture.project.$organization.id, on: fixture.app.db))
            let other = try await fixture.builder.createProject(name: "B", description: "", organization: organization)
            let stranger = try await self.vm("stranger", in: other, of: space)
            #expect(try await grant(to: bucket.id, for: stranger, space).status == .notFound)

            let small = try await self.vm("small", in: fixture.project, of: space)
            small.hypervisorType = .firecracker
            try await small.save(on: fixture.app.db)
            #expect(try await grant(to: bucket.id, for: small, space).status == .conflict)

            fixture.app.identityTokenIssuer = nil
            #expect(try await grant("readWrite", to: bucket.id, for: vm, space).status == .conflict)
            #expect(try await current(vm, space).issue?.contains("SPIFFE_JWT_ISSUER") == true)
        }
    }

    @Test("Shows why a VM can't get credentials")
    func issues() async throws {
        try await withVM { space, vm in
            let database = space.fixture.app.db
            _ = try decoded(try await grant(to: try await space.made().id, for: vm, space))
            #expect(try await current(vm, space).issue == "None of the VM's networks has instance metadata")
            let network = try await space.fixture.builder.createNetwork(
                name: "net", project: space.fixture.project, site: space.fixture.site)
            network.metadataEnabled = true
            try await network.save(on: database)
            try await VMNetworkInterface(
                vmID: vm.requireID(), logicalNetworkID: network.requireID(),
                macAddress: MACAllocator.generateCandidate().description
            ).save(on: database)
            #expect(try await current(vm, space).issue == nil)
            try await VM.query(on: database).filter(\.$id == vm.requireID()).set(\.$metadataEnabled, to: false).update()
            #expect(try await current(vm, space).issue == "The VM's instance metadata is off")
            try await VM.query(on: database).filter(\.$id == vm.requireID()).set(\.$metadataEnabled, to: true).update()
            let old = try await space.fixture.addAgent("old", capabilities: [])
            try await VM.query(on: database).filter(\.$id == vm.requireID())
                .set(\.$hypervisorId, to: old.uuidString).update()
            #expect(try await current(vm, space).issue?.contains("too old") == true)
        }
    }

    @Test("Independent gateway roles ignore stale and cross-site reports")
    func serviceRoleSites() async throws {
        try await withVM { a, _ in
            let f = a.fixture
            let db = f.app.db
            let site = try await f.builder.createSite(
                name: "Another site", organizationScope: .organization(try #require(f.project.$organization.id)))
            let second = ManagedCephFixture(
                app: f.app, builder: f.builder, site: site, project: f.project, token: f.token,
                memberToken: f.memberToken)
            let agent = try await second.addAgent(
                "b",
                capabilities: [AgentProtocolCompatibility.objectStorage, AgentProtocolCompatibility.serviceBucketRoles])
            let b = ObjectStorageSpace(fixture: second, agent: agent)
            let gateway = #"{"endpoint":"https://b.example.com","accessKey":"admin","secretKey":"secret"}"#
            #expect(try await b.send(.PUT, "/api/sites/\(try site.requireID())/object-storage", gateway).status == .ok)
            try await b.reserve(for: f.project)
            let one = try await a.made("test-one")
            let two = try await b.made("test-two")
            let owner = ServiceAccount(name: "ci", projectID: try f.project.requireID())
            try await owner.create(on: db)
            let id = try owner.requireID()
            let domain = f.app.controlPlaneConfiguration.requiredString(.spireTrustDomain)
            try await WorkloadRegistration(
                spiffeID: "spiffe://\(domain)/ci/build", kind: .serviceAccount, serviceAccountID: id
            ).create(on: db)
            let path = "/api/service-accounts/\(id)/buckets"
            typealias Entry = ServiceAccountController.BucketSite
            func at(_ s: ObjectStorageSpace) async throws -> Entry {
                let list = try await a.send(.GET, path).content.decode([Entry].self)
                return try #require(list.first { $0.siteId == s.fixture.site.id })
            }
            for bucket in [one, two] {
                #expect(try await a.send(.PUT, "\(path)/\(bucket.id)", #"{"access":"read"}"#).status == .ok)
            }
            let old = try await a.desired()
            let other = try await b.desired()
            let roleA = try #require(try await wanted(a).first)
            let roleB = try #require(try await wanted(b).first)
            #expect(roleA.reads.values == [one.name])
            #expect(roleB.reads.values == [two.name])
            #expect(roleA.roleID != roleB.roleID)
            try await b.report(old)
            #expect(try await at(a).status == .pending)
            try await b.report(other)
            let readyB = try await at(b)
            #expect(readyB.status == .ready)
            #expect(try await a.send(.PUT, "\(path)/\(one.id)", #"{"access":"readWrite"}"#).status == .ok)
            try await a.report(old)
            #expect(try await at(a).status == .pending)
            try await a.report(a.desired())
            #expect(try await at(a).status == .ready)
            #expect(try await a.send(.DELETE, "\(path)/\(one.id)").status == .ok)
            #expect(try await at(a).status == .deleting)
            #expect(try await at(b).roleArn == readyB.roleArn)
            #expect(try await at(b).status == .ready)
        }
    }
}
