import Crypto
import Fluent
import Foundation
import NIOCore
import SQLKit
import StratoShared
import Testing
import Vapor
import VaporTesting
import X509

import AppTestSupport
@testable import App

/// Who may be issued a guest certificate, and under which name (STR-167). The
/// signer is a stand-in; `KeyServiceTests` covers the real one.
@Suite("Guest certificates", .serialized, .postgresFixture)
struct GuestCertificateTests {
    private struct Fixture {
        let organization: Organization
        let project: Project
        let agent: Agent
        let otherAgent: Agent
        let vm: VM
        let sandbox: Sandbox
        let token: String

        func trustDomain() throws -> String {
            OrgTrustDomain.trustDomain(
                forOrganization: try organization.requireID(), platformTrustDomain: "strato.local")
        }
    }

    private func withFixture(_ test: (Application, Int, Fixture) async throws -> Void) async throws {
        try await withTestApp { app in
            app.spireService = SPIREService(
                config: SPIREServiceConfig(enabled: true, trustDomain: "strato.local"),
                logger: app.logger, httpClient: app.client)
            app.guestCertificateAuthority = StandInCertificateAuthority()

            let builder = TestDataBuilder(db: app.db)
            let user = try await builder.createUser(
                username: "certs", email: "certs@example.com", displayName: "Certs", isSystemAdmin: false)
            let organization = try await builder.createOrganization(name: "Certificates")
            try await builder.addUserToOrganization(user: user, organization: organization, role: "admin")
            let project = try await builder.createProject(
                name: "Certificates", description: "", organization: organization)
            let agent = try await agent(named: "host-a", in: organization, on: app)
            let otherAgent = try await self.agent(named: "host-b", in: organization, on: app)

            // Created without a host and then placed, so both count 2.
            let vm = try await builder.createVM(name: "vm", project: project)
            vm.hypervisorId = try agent.requireID().uuidString
            vm.desiredStatus = .running
            try await vm.save(on: app.db)
            let sandbox = try await builder.createSandbox(name: "sandbox", project: project)
            sandbox.hypervisorId = try agent.requireID().uuidString
            sandbox.desiredStatus = .running
            try await sandbox.save(on: app.db)
            let organizationID = try organization.requireID()
            try await GuestIdentity.register(
                vmID: vm.requireID(), organizationID: organizationID, createdBy: nil, on: app.db)
            try await GuestIdentity.register(
                sandboxID: sandbox.requireID(), organizationID: organizationID, createdBy: nil,
                configuration: app.controlPlaneConfiguration, on: app.db)

            let fixture = Fixture(
                organization: organization, project: project, agent: agent, otherAgent: otherAgent,
                vm: try #require(try await VM.find(vm.id, on: app.db)),
                sandbox: try #require(try await Sandbox.find(sandbox.id, on: app.db)),
                token: try await user.generateAPIKey(on: app.db))

            try await app.server.start(address: .hostname("127.0.0.1", port: 0))
            let outcome: Result<Void, any Error>
            do {
                let port = try #require(app.http.server.shared.localAddress?.port)
                try await test(app, port, fixture)
                outcome = .success(())
            } catch {
                outcome = .failure(error)
            }
            await app.server.shutdown()
            try outcome.get()
        }
    }

    private func agent(
        named name: String, in organization: Organization, on app: Application
    ) async throws -> Agent {
        let id = try await TestDataBuilder(db: app.db).registerAgent(
            on: app, named: name, hostname: "\(name).test",
            resources: AgentResources(
                totalCPU: 8, availableCPU: 8, totalMemory: 1 << 33, availableMemory: 1 << 33,
                totalDisk: 1 << 40, availableDisk: 1 << 40),
            organizationScope: .organization(try organization.requireID()))
        return try #require(try await Agent.find(UUID(uuidString: id), on: app.db))
    }

    private func turnOn(_ fixture: Fixture, on app: Application) async throws {
        for registration in try await WorkloadRegistration.query(on: app.db).all()
        where registration.$vm.id != nil || registration.$sandbox.id != nil {
            let (_, signer) = try await GuestCertificatePolicy.signer(
                forProject: fixture.project.requireID(), authority: app.guestCertificateAuthority, on: app.db)
            try await registration.setCertificateIssuance(inTrustDomain: signer.trustDomain, on: app.db)
        }
    }

    private static func signingRequest(
        for key: Certificate.PrivateKey, asking name: String = "spiffe://strato.local/control-plane"
    ) throws -> Data {
        let request = try CertificateSigningRequest(
            version: .v1, subject: DistinguishedName { CommonName("anything") }, privateKey: key,
            attributes: .init([
                .init(
                    ExtensionRequest(
                        extensions: Certificate.Extensions {
                            SubjectAlternativeNames([.uniformResourceIdentifier(name)])
                        }))
            ]))
        return Data(try request.serializeAsPEM().derBytes)
    }

    private func ask(
        _ app: Application, _ port: Int, _ path: String, placement: Int64 = 2,
        as agent: String? = "host-a", request: Data? = nil
    ) async throws -> ClientResponse {
        let body = try WireProtocol.makeEncoder().encode(
            GuestCertificateRequest(
                placementGeneration: placement,
                certificateSigningRequest: try request
                    ?? Self.signingRequest(for: .init(P256.Signing.PrivateKey()))))
        return try await app.client.post(URI(string: "http://127.0.0.1:\(port)/agent/\(path)/x509-svid")) { req in
            req.headers.contentType = .json
            if let agent {
                req.headers.add(name: "X-Forwarded-Client-Cert", value: "URI=spiffe://strato.local/agent/\(agent)")
            }
            req.body = ByteBuffer(data: body)
        }
    }

    // MARK: - Issuing

    @Test("The hosting agent gets a certificate in the organization's domain for its own key")
    func issues() async throws {
        try await withFixture { app, port, fixture in
            try await turnOn(fixture, on: app)
            for (path, kind, lifetime) in [
                ("vms/\(try fixture.vm.requireID())", "vm", 3600.0),
                ("sandboxes/\(try fixture.sandbox.requireID())", "sandbox", 900.0),
            ] {
                let key = P384.Signing.PrivateKey()
                let response = try await ask(
                    app, port, path, request: try Self.signingRequest(for: .init(key)))
                #expect(response.status == .ok)
                #expect(response.headers.cacheControl?.noStore == true)
                let answer = try WireProtocol.makeDecoder().decode(
                    GuestCertificateResponse.self, from: Data(try #require(response.body).readableBytesView))

                let id = path.split(separator: "/")[1].lowercased()
                #expect(answer.spiffeId == "spiffe://\(try fixture.trustDomain())/\(kind)/\(id)")
                #expect(answer.placementGeneration == 2)
                #expect(answer.trustBundle.count == 1)
                #expect(abs(answer.expiresAt.timeIntervalSinceNow - lifetime) < 60)
                let leaf = try Certificate(derEncoded: Array(try #require(answer.certificateChain.first)))
                #expect(leaf.publicKey == Certificate.PublicKey(key.publicKey))
                #expect(
                    try leaf.extensions.subjectAlternativeNames.map(Array.init)
                        == [.uniformResourceIdentifier(answer.spiffeId)])
            }

            let events = try await AuditEvent.query(on: app.db).filter(\.$action == "mint_x509_svid").all()
            #expect(Set(events.map(\.resourceType)) == ["virtual_machine", "sandbox"])
            #expect(events.allSatisfy { $0.username == "spiffe://strato.local/agent/host-a" })
        }
    }

    @Test("Guests that are absent, elsewhere or revoked all look the same to an agent")
    func hidesOtherGuests() async throws {
        try await withFixture { app, port, fixture in
            try await turnOn(fixture, on: app)
            let vm = "vms/\(try fixture.vm.requireID())"

            let absent = try await ask(app, port, "vms/\(UUID())")
            let elsewhere = try await ask(app, port, vm, as: "host-b")
            try await WorkloadRegistration.query(on: app.db).filter(\.$vm.$id == fixture.vm.requireID()).delete()
            let revoked = try await ask(app, port, vm)

            struct Problem: Content, Equatable { let error: Bool, reason: String }
            for response in [absent, elsewhere, revoked] {
                #expect(response.status == .notFound)
                #expect(try response.content.decode(Problem.self) == absent.content.decode(Problem.self))
            }
        }
    }

    @Test("Only a running guest with certificates turned on is served")
    func refusesDisabledAndStopped() async throws {
        try await withFixture { app, port, fixture in
            let vm = "vms/\(try fixture.vm.requireID())"
            #expect(try await ask(app, port, vm).status == .forbidden)

            try await turnOn(fixture, on: app)
            fixture.vm.desiredStatus = .paused
            try await fixture.vm.save(on: app.db)
            #expect(try await ask(app, port, vm).status == .ok)
            fixture.vm.desiredStatus = .shutdown
            try await fixture.vm.save(on: app.db)
            #expect(try await ask(app, port, vm).status == .conflict)

            fixture.sandbox.desiredStatus = .suspended
            try await fixture.sandbox.save(on: app.db)
            #expect(
                try await ask(app, port, "sandboxes/\(try fixture.sandbox.requireID())").status == .conflict)
        }
    }

    @Test("Requests that prove nothing are refused")
    func refusesBadRequests() async throws {
        try await withFixture { app, port, fixture in
            try await turnOn(fixture, on: app)
            let vm = "vms/\(try fixture.vm.requireID())"

            #expect(try await ask(app, port, vm, as: nil).status == .unauthorized)
            #expect(try await ask(app, port, vm, as: "stranger").status == .forbidden)
            #expect(try await ask(app, port, "vms/not-a-uuid").status == .badRequest)
            #expect(try await ask(app, port, vm, request: Data("no".utf8)).status == .badRequest)
            #expect(
                try await ask(
                    app, port, vm, request: try Self.signingRequest(for: .init(Curve25519.Signing.PrivateKey()))
                ).status == .badRequest)

            // Another key's signature: the sender doesn't hold the private half.
            var forged = try Self.signingRequest(for: .init(P256.Signing.PrivateKey()))
            forged[forged.count - 1] ^= 1
            #expect(try await ask(app, port, vm, request: forged).status == .badRequest)
        }
    }

    @Test("A signer that fails is a temporary error, not a refusal")
    func signerFailure() async throws {
        try await withFixture { app, port, fixture in
            try await turnOn(fixture, on: app)
            app.guestCertificateAuthority = UnconfiguredCertificateAuthority()
            #expect(
                try await ask(app, port, "vms/\(try fixture.vm.requireID())").status == .serviceUnavailable)
        }
    }

    // MARK: - Placement

    @Test("The database counts host changes, and nothing else can move the count")
    func placementGeneration() async throws {
        try await withFixture { app, _, fixture in
            let id = try fixture.vm.requireID()
            #expect(fixture.vm.placementGeneration == 2)

            // A save that leaves the host alone, and one that writes the count.
            fixture.vm.name = "renamed"
            fixture.vm.placementGeneration = 40
            try await fixture.vm.save(on: app.db)
            #expect(try await VM.find(id, on: app.db)?.placementGeneration == 2)

            let moved = try #require(try await VM.find(id, on: app.db))
            moved.hypervisorId = try fixture.otherAgent.requireID().uuidString
            try await moved.save(on: app.db)
            #expect(try await VM.find(id, on: app.db)?.placementGeneration == 3)
            moved.hypervisorId = nil
            try await moved.save(on: app.db)
            #expect(try await VM.find(id, on: app.db)?.placementGeneration == 4)

            let sandbox = try #require(try await Sandbox.find(fixture.sandbox.id, on: app.db))
            sandbox.hypervisorId = try fixture.otherAgent.requireID().uuidString
            try await sandbox.save(on: app.db)
            #expect(try await Sandbox.find(sandbox.id, on: app.db)?.placementGeneration == 3)
        }
    }

    @Test("Moving a guest cuts off the old host, and moving it back needs the new count")
    func fencesPlacement() async throws {
        try await withFixture { app, port, fixture in
            try await turnOn(fixture, on: app)
            let vm = "vms/\(try fixture.vm.requireID())"
            let home = fixture.vm.hypervisorId

            fixture.vm.hypervisorId = try fixture.otherAgent.requireID().uuidString
            try await fixture.vm.save(on: app.db)
            #expect(try await ask(app, port, vm).status == .notFound)
            #expect(try await ask(app, port, vm, placement: 2, as: "host-b").status == .conflict)
            #expect(try await ask(app, port, vm, placement: 3, as: "host-b").status == .ok)

            fixture.vm.hypervisorId = home
            try await fixture.vm.save(on: app.db)
            #expect(try await ask(app, port, vm, placement: 2).status == .conflict)
            #expect(try await ask(app, port, vm, placement: 4).status == .ok)
        }
    }

    // MARK: - Audit

    private func events(_ app: Application, _ type: AuditEventType) async throws -> [AuditEvent] {
        try await AuditEvent.query(on: app.db).filter(\.$eventType == type.rawValue).sort(\.$createdAt).all()
    }

    @Test("A renewal leaves no audit event, and a changed answer leaves one")
    func auditsChangesOnly() async throws {
        try await withFixture { app, port, fixture in
            try await turnOn(fixture, on: app)
            let vm = "vms/\(try fixture.vm.requireID())"
            for _ in 0..<3 { #expect(try await ask(app, port, vm).status == .ok) }
            // Another host asking for the guest doesn't make the next renewal news.
            for _ in 0..<2 { #expect(try await ask(app, port, vm, as: "host-b").status == .notFound) }
            #expect(try await ask(app, port, vm).status == .ok)

            var minted = try await events(app, .guestIdentityMinted)
            var refused = try await events(app, .guestIdentityRefused)
            #expect(minted.count == 1)
            #expect(refused.count == 1)
            let organizationID = try fixture.organization.requireID()
            #expect(minted.first?.organizationID == organizationID)
            #expect(minted.first?.resourceID == (try fixture.vm.requireID().uuidString))
            let metadata = try #require(minted.first?.metadata)
            #expect(metadata["agentId"] == (try fixture.agent.requireID().uuidString))
            #expect(metadata["placementGeneration"] == "2")
            #expect(metadata["outcome"] == "issued")
            #expect(metadata["spiffeId"]?.hasPrefix("spiffe://\(try fixture.trustDomain())/vm/") == true)
            #expect(metadata["correlationID"]?.isEmpty == false)
            #expect(refused.first?.metadata?["reason"] == "not_placed_here")

            fixture.vm.desiredStatus = .shutdown
            try await fixture.vm.save(on: app.db)
            for _ in 0..<2 { #expect(try await ask(app, port, vm).status == .conflict) }
            fixture.vm.desiredStatus = .running
            try await fixture.vm.save(on: app.db)
            #expect(try await ask(app, port, vm).status == .ok)
            minted = try await events(app, .guestIdentityMinted)
            refused = try await events(app, .guestIdentityRefused)
            #expect(minted.count == 2)
            #expect(refused.count == 2)
            #expect(refused.last?.metadata?["reason"] == "not_running")
        }
    }

    @Test("An event that the full audit queue dropped is written with the next renewal")
    func droppedEventIsRepeated() async throws {
        try await withFixture { app, port, fixture in
            try await turnOn(fixture, on: app)
            let vm = "vms/\(try fixture.vm.requireID())"
            let working = app.audit
            var config = AuditConfig.fromConfiguration(app.controlPlaneConfiguration)
            config.synchronousWrites = false
            config.maxQueueBytes = 1
            app.audit = AuditService(app: app, config: config)
            #expect(try await ask(app, port, vm).status == .ok)
            app.audit = working
            #expect(try await events(app, .guestIdentityMinted).isEmpty)
            for _ in 0..<2 { #expect(try await ask(app, port, vm).status == .ok) }
            #expect(try await events(app, .guestIdentityMinted).count == 1)
        }
    }

    @Test("A signer outage is not audited, and neither is the renewal after it")
    func outageIsNotAudited() async throws {
        try await withFixture { app, port, fixture in
            try await turnOn(fixture, on: app)
            let vm = "vms/\(try fixture.vm.requireID())"
            #expect(try await ask(app, port, vm).status == .ok)
            let working = app.guestCertificateAuthority
            app.guestCertificateAuthority = UnconfiguredCertificateAuthority()
            #expect(try await ask(app, port, vm).status == .serviceUnavailable)
            app.guestCertificateAuthority = working
            #expect(try await ask(app, port, vm).status == .ok)
            #expect(try await events(app, .guestIdentityMinted).count == 1)
            #expect(try await events(app, .guestIdentityRefused).isEmpty)
        }
    }

    @Test("Turning certificates on or off is audited once, with the signer it created")
    func auditsToggle() async throws {
        try await withFixture { app, _, fixture in
            let path = "vms/\(try fixture.vm.requireID())"
            for enabled in [false, true, true, false, false] {
                #expect(try await toggle(app, path, enabled, token: fixture.token).status == .ok)
            }
            let on = try await events(app, .guestIdentityEnabled)
            #expect(on.count == 1)
            #expect(on.first?.username == "certs")
            #expect(on.first?.resourceType == "virtual_machine")
            #expect(on.first?.metadata?["placementGeneration"] == "2")
            #expect(try await events(app, .guestIdentityDisabled).count == 1)

            #expect(
                try await toggle(app, "sandboxes/\(try fixture.sandbox.requireID())", true, token: fixture.token).status
                    == .ok)
            #expect(try await events(app, .guestIdentityEnabled).last?.resourceType == "sandbox")
            let signers = try await events(app, .guestSignerCreated)
            #expect(signers.count == 1)
            #expect(signers.first?.organizationID == (try fixture.organization.requireID()))
        }
    }

    @Test("Deleting a guest that had certificates is audited; deleting one that had none isn't")
    func auditsDeletion() async throws {
        try await withFixture { app, _, fixture in
            let vmID = try fixture.vm.requireID()
            #expect(try await toggle(app, "vms/\(vmID)", true, token: fixture.token).status == .ok)
            fixture.vm.desiredStatus = .absent
            fixture.vm.finalizers = []
            try await fixture.vm.save(on: app.db)
            #expect(try await VM.reap(fixture.vm, on: app.db, app: app))
            fixture.sandbox.desiredStatus = .absent
            fixture.sandbox.finalizers = []
            try await fixture.sandbox.save(on: app.db)
            #expect(try await Sandbox.reap(fixture.sandbox, on: app.db, app: app))

            let ended = try await events(app, .guestIdentityInvalidated)
            #expect(ended.map(\.resourceID) == [vmID.uuidString])
            #expect(ended.first?.metadata?["reason"] == "deleted")
            #expect(ended.first?.organizationID == (try fixture.organization.requireID()))
        }
    }

    @Test("An administrator's revocation is audited as the end of the guest's identity")
    func auditsRevocation() async throws {
        try await withFixture { app, _, fixture in
            let admin = try await TestDataBuilder(db: app.db).createUser(
                username: "root", email: "root@example.com", displayName: "Root", isSystemAdmin: true)
            let token = try await admin.generateAPIKey(on: app.db)
            let sandboxID = try fixture.sandbox.requireID()
            let registration = try #require(
                try await WorkloadRegistration.query(on: app.db).filter(\.$sandbox.$id == sandboxID).first())
            try await app.test(.DELETE, "/api/workload-registrations/\(try registration.requireID())") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
            } afterResponse: { res in
                #expect(res.status == .noContent)
            }
            let ended = try await events(app, .guestIdentityInvalidated)
            #expect(ended.count == 1)
            #expect(ended.first?.username == "root")
            #expect(ended.first?.resourceID == sandboxID.uuidString)
            #expect(ended.first?.metadata?["reason"] == "revoked")
        }
    }

    @Test("Losing the coordination store repeats events and loses none")
    func auditsWithoutCoordination() async throws {
        let store = InMemoryCoordinationStore()
        let coordination = CoordinationService(store: store, logger: Logger(label: "test"))
        #expect(await coordination.isNewGuestCertificateOutcome(agentKey: "a", guest: "vm:1", outcome: "issued|2|x"))
        #expect(await !coordination.isNewGuestCertificateOutcome(agentKey: "a", guest: "vm:1", outcome: "issued|2|x"))
        #expect(await coordination.isNewGuestCertificateOutcome(agentKey: "a", guest: "vm:1", outcome: "issued|3|x"))
        await store.failNextValueWrite(forKey: "guestcert:agent:a:vm:1")
        #expect(await coordination.isNewGuestCertificateOutcome(agentKey: "a", guest: "vm:1", outcome: "issued|3|x"))
    }

    // MARK: - Turning it on and off

    private func toggle(
        _ app: Application, _ path: String, _ enabled: Bool, token: String
    ) async throws -> (status: HTTPStatus, name: String?) {
        struct Detail: Content { let certificateSpiffeId: String? }
        var result: (HTTPStatus, String?) = (.imATeapot, nil)
        try await app.test(.PUT, "/api/\(path)/certificate-issuance") { req in
            req.headers.bearerAuthorization = BearerAuthorization(token: token)
            try req.content.encode(["enabled": enabled])
        } afterResponse: { res in
            result = (res.status, try? res.content.decode(Detail.self).certificateSpiffeId)
        }
        return result
    }

    @Test("Turning certificates on names the guest and tells its host; turning them off withdraws both")
    func togglesAndAssigns() async throws {
        try await withFixture { app, _, fixture in
            let agentID = try fixture.agent.requireID().uuidString
            let vmID = try fixture.vm.requireID(), sandboxID = try fixture.sandbox.requireID()
            let generation = fixture.sandbox.generation

            let before = try await DesiredStateAssembler(app: app).assemble(agentId: agentID)
            #expect(before.sandboxes.values.first?.hasGuestCertificate == false)

            let vmName = "spiffe://\(try fixture.trustDomain())/vm/\(vmID.uuidString.lowercased())"
            let sandboxName = "spiffe://\(try fixture.trustDomain())/sandbox/\(sandboxID.uuidString.lowercased())"
            var answer = try await toggle(app, "vms/\(vmID)", true, token: fixture.token)
            #expect(answer == (.ok, vmName))
            answer = try await toggle(app, "sandboxes/\(sandboxID)", true, token: fixture.token)
            #expect(answer == (.ok, sandboxName))

            let on = try await DesiredStateAssembler(app: app).assemble(agentId: agentID)
            let sandbox = try #require(on.sandboxes.values.first)
            #expect(
                sandbox.guestCertificate == GuestCertificateAssignment(spiffeId: sandboxName, placementGeneration: 2))
            #expect(sandbox.generation == generation)

            answer = try await toggle(app, "sandboxes/\(sandboxID)", false, token: fixture.token)
            #expect(answer == (.ok, nil))
            let off = try await DesiredStateAssembler(app: app).assemble(agentId: agentID)
            #expect(off.sandboxes.values.first?.hasGuestCertificate == false)
        }
    }

    @Test("A project that changes organization loses its names until they are turned on again")
    func organizationChange() async throws {
        try await withFixture { app, port, fixture in
            try await turnOn(fixture, on: app)
            let other = try await TestDataBuilder(db: app.db).createOrganization(name: "Buyer")
            let project = try #require(try await Project.find(fixture.project.id, on: app.db))
            project.$organization.id = try other.requireID()
            try await project.save(on: app.db)

            let vm = "vms/\(try fixture.vm.requireID())"
            #expect(try await ask(app, port, vm).status == .forbidden)
            try await turnOn(fixture, on: app)
            let response = try await ask(app, port, vm)
            #expect(response.status == .ok)
            let answer = try WireProtocol.makeDecoder().decode(
                GuestCertificateResponse.self, from: Data(try #require(response.body).readableBytesView))
            #expect(!answer.spiffeId.contains(try fixture.trustDomain()))
        }
    }

    @Test("Without a key service that answers, certificates can't be turned on")
    func toggleWithoutKeyService() async throws {
        try await withFixture { app, _, fixture in
            let unreachable = KeyServiceClient(
                configuration: .init(address: URL(string: "http://127.0.0.1:1")!, secret: "s", trustRoots: nil),
                http: app.http.client.shared)
            for authority: any GuestCertificateAuthority in [
                UnconfiguredCertificateAuthority(),
                KeyServiceCertificateAuthority(platformTrustDomain: "strato.local", keyService: unreachable),
            ] {
                app.guestCertificateAuthority = authority
                let answer = try await toggle(app, "vms/\(try fixture.vm.requireID())", true, token: fixture.token)
                #expect(answer.status == .serviceUnavailable)
            }
            // An installation without one says which settings are missing.
            let refusal = await #expect(throws: Abort.self) {
                try await GuestCertificatePolicy.signer(
                    forProject: fixture.vm.$project.id, authority: UnconfiguredCertificateAuthority(), on: app.db)
            }
            #expect(refusal?.reason.contains("KEY_SERVICE_ADDRESS") == true)
            #expect(
                try await WorkloadRegistration.query(on: app.db)
                    .filter(\.$certificateIssuanceEnabled == true).count() == 0)
        }
    }

    @Test("Someone who may not change a VM may not turn its certificates on")
    func toggleNeedsUpdate() async throws {
        try await withFixture { app, _, fixture in
            let stranger = try await TestDataBuilder(db: app.db).createUser(
                username: "stranger", email: "stranger@example.com", displayName: "S", isSystemAdmin: false)
            let token = try await stranger.generateAPIKey(on: app.db)
            let answer = try await toggle(app, "vms/\(try fixture.vm.requireID())", true, token: token)
            #expect([.forbidden, .notFound].contains(answer.status))
        }
    }
}

/// Signs in the process with one key for every organization.
private struct StandInCertificateAuthority: GuestCertificateAuthority {
    private let key = Certificate.PrivateKey(P256.Signing.PrivateKey())

    func prepare(organizationID: UUID, on db: any Database) async throws -> GuestSigner {
        let name = OrgTrustDomain.trustDomain(
            forOrganization: organizationID, platformTrustDomain: "strato.local")
        if try await OrgTrustDomain.query(on: db).filter(\.$organizationID == organizationID).first() == nil {
            let domain = OrgTrustDomain()
            domain.organizationID = organizationID
            domain.trustDomain = name
            domain.phase = .active
            domain.bundleSequence = 1
            try await domain.save(on: db)
            return GuestSigner(trustDomain: name, bundleSequence: 1, change: .created)
        }
        return GuestSigner(trustDomain: name, bundleSequence: 1, change: nil)
    }

    func issue(_ order: GuestCertificateOrder, on db: any Database) async throws -> IssuedGuestCertificate {
        let now = Date()
        let issuer = try DistinguishedName { CommonName("stand-in") }
        let leaf = try Certificate(
            version: .v3, serialNumber: .init(), publicKey: order.signingRequest.publicKey,
            notValidBefore: now, notValidAfter: now.addingTimeInterval(order.lifetime),
            issuer: issuer, subject: DistinguishedName(), signatureAlgorithm: .ecdsaWithSHA256,
            extensions: Certificate.Extensions {
                SubjectAlternativeNames([.uniformResourceIdentifier(order.identity.uri)])
            },
            issuerPrivateKey: key)
        return IssuedGuestCertificate(
            chain: [Data(try leaf.serializeAsPEM().derBytes)], bundle: [Data([0x30, 0])],
            bundleSequence: 1, notAfter: leaf.notValidAfter)
    }
}
