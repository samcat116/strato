import Crypto
import Fluent
import Foundation
import NIOConcurrencyHelpers
import NIOCore
import StratoShared
import Testing
import Vapor
import VaporTesting

import AppTestSupport
@testable import App

/// Tests for registry pull secrets and tag→digest resolution (issue #414):
/// the project-scoped CRUD API with the secret encrypted at rest and never
/// echoed, the distribution auth flow (challenge → token → manifest) in
/// `DistributionRegistryClient`, and sync assembly pinning digests and
/// minting the short-lived credential carried in `DesiredSandboxState`.
@Suite("Registry Pull Secret Tests", .serialized, .postgresFixture)
final class RegistryPullSecretTests {

    // MARK: - Harness

    /// Same shape as `SandboxTests`: full middleware stack,
    /// role-binding-backed authorization, API-key auth, one org/project and
    /// one pre-created sandbox.
    private func withPullSecretTestApp(
        _ test: (Application, User, Project, Sandbox, String) async throws -> Void
    ) async throws {
        let app = try await Application.makeForTesting()

        do {
            try await configure(app)

            let builder = TestDataBuilder(db: app.db)
            let user = try await builder.createUser(
                username: "pullsecretuser",
                email: "pullsecret@example.com",
                displayName: "Pull Secret User",
                isSystemAdmin: false
            )
            let org = try await builder.createOrganization(name: "Pull Secret Org")
            try await builder.addUserToOrganization(user: user, organization: org, role: "admin")
            user.currentOrganizationId = org.id
            try await user.save(on: app.db)

            let project = try await builder.createProject(
                name: "Pull Secret Project",
                description: "Project for registry credential tests",
                organization: org
            )
            let sandbox = try await builder.createSandbox(
                name: "private-sandbox", project: project, image: "ghcr.io/acme/worker:v3")
            let token = try await user.generateAPIKey(on: app.db)

            try await test(app, user, project, sandbox, token)
        } catch {
            try await app.shutdownForTesting()
            throw error
        }

        try await app.shutdownForTesting()
    }

    /// Registers an in-memory Firecracker-capable agent and places the
    /// sandbox on it, so the desired-state assembly carries it.
    private func registerAgent(app: Application, sandbox: Sandbox) async throws -> String {
        let agentID = try await TestDataBuilder(db: app.db).registerAgent(
            on: app, named: "pull-secret-agent", hostname: "test-host")
        sandbox.hypervisorId = agentID
        try await sandbox.save(on: app.db)
        return agentID
    }

    private func credentialsPath(_ project: Project) -> String {
        "/api/projects/\(project.id!.uuidString)/registry-credentials"
    }

    private let sampleDigest = "sha256:6c3c624b58dbbcd3c0dd82b4c53f04194d1247c6eebdaab7c610cf7d66709b3b"

    // MARK: - CRUD

    @Test("Pull secret CRUD lifecycle: create, list, rotate, delete")
    func crudLifecycle() async throws {
        try await withPullSecretTestApp { app, _, project, _, token in
            var created: RegistryPullSecretResponse?
            try await app.test(.POST, credentialsPath(project)) { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
                try req.content.encode([
                    "registry": "ghcr.io",
                    "username": "acme-bot",
                    "secret": "ghp_supersecret",
                ])
            } afterResponse: { res in
                #expect(res.status == .created)
                #expect(!res.body.string.contains("ghp_supersecret"))
                created = try res.content.decode(RegistryPullSecretResponse.self)
            }
            let response = try #require(created)
            #expect(response.registry == "ghcr.io")
            #expect(response.username == "acme-bot")

            try await app.test(.GET, credentialsPath(project)) { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
            } afterResponse: { res in
                #expect(res.status == .ok)
                let listed = try res.content.decode([RegistryPullSecretResponse].self)
                #expect(listed.count == 1)
                #expect(listed.first?.registry == "ghcr.io")
                #expect(!res.body.string.contains("ghp_supersecret"))
            }

            let secretID = try #require(response.id)
            try await app.test(.PUT, "\(credentialsPath(project))/\(secretID.uuidString)") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
                try req.content.encode(["username": "acme-bot-2", "secret": "ghp_rotated"])
            } afterResponse: { res in
                #expect(res.status == .ok)
                let updated = try res.content.decode(RegistryPullSecretResponse.self)
                #expect(updated.username == "acme-bot-2")
            }

            let stored = try #require(await RegistryPullSecret.find(secretID, on: app.db))
            // Works in pass-through and encrypted modes alike.
            let recoverable = try app.secretsEncryption.decrypt(stored.secret)
            #expect(recoverable == "ghp_rotated")

            try await app.test(.DELETE, "\(credentialsPath(project))/\(secretID.uuidString)") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
            } afterResponse: { res in
                #expect(res.status == .noContent)
            }
            let remaining = try await RegistryPullSecret.query(on: app.db).count()
            #expect(remaining == 0)
        }
    }

    @Test("Secrets are encrypted at rest when an encryption key is configured")
    func secretEncryptedAtRest() async throws {
        try await withPullSecretTestApp { app, _, project, _, token in
            let encryption = SecretsEncryptionService(key: SymmetricKey(size: .bits256))
            app.secretsEncryption = encryption

            var created: RegistryPullSecretResponse?
            try await app.test(.POST, credentialsPath(project)) { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
                try req.content.encode([
                    "registry": "ghcr.io",
                    "username": "acme-bot",
                    "secret": "ghp_supersecret",
                ])
            } afterResponse: { res in
                #expect(res.status == .created)
                created = try res.content.decode(RegistryPullSecretResponse.self)
            }

            let response = try #require(created)
            let secretID = try #require(response.id)
            let stored = try #require(await RegistryPullSecret.find(secretID, on: app.db))
            #expect(stored.secret.hasPrefix(SecretsEncryptionService.encryptedPrefix))
            let decrypted = try encryption.decrypt(stored.secret)
            #expect(decrypted == "ghp_supersecret")
        }
    }

    @Test("Startup sweep encrypts plaintext pull secrets once a key exists")
    func startupSweepEncrypts() async throws {
        try await withPullSecretTestApp { app, _, project, _, _ in
            let row = RegistryPullSecret(
                projectID: project.id!, registry: "ghcr.io", username: "bot", secret: "plaintext")
            try await row.save(on: app.db)

            let encryption = SecretsEncryptionService(key: SymmetricKey(size: .bits256))
            try await encryption.encryptStoredSecrets(on: app.db, logger: app.logger)

            let stored = try #require(await RegistryPullSecret.find(row.id, on: app.db))
            #expect(stored.secret.hasPrefix(SecretsEncryptionService.encryptedPrefix))
            let decrypted = try encryption.decrypt(stored.secret)
            #expect(decrypted == "plaintext")
        }
    }

    @Test("Duplicate registry in a project conflicts")
    func duplicateRegistryConflicts() async throws {
        try await withPullSecretTestApp { app, _, project, _, token in
            for expectedStatus in [HTTPStatus.created, .conflict] {
                try await app.test(.POST, credentialsPath(project)) { req in
                    req.headers.bearerAuthorization = BearerAuthorization(token: token)
                    try req.content.encode([
                        "registry": "ghcr.io",
                        "username": "acme-bot",
                        "secret": "ghp_supersecret",
                    ])
                } afterResponse: { res in
                    #expect(res.status == expectedStatus)
                }
            }
        }
    }

    @Test("Registry input is normalized like image references")
    func registryNormalization() async throws {
        try await withPullSecretTestApp { app, _, project, _, token in
            try await app.test(.POST, credentialsPath(project)) { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
                try req.content.encode([
                    "registry": "https://INDEX.Docker.io/v2/",
                    "username": "hub-user",
                    "secret": "hub-pass",
                ])
            } afterResponse: { res in
                #expect(res.status == .created)
                let created = try res.content.decode(RegistryPullSecretResponse.self)
                #expect(created.registry == "docker.io")
            }
        }
    }

    @Test("Editors cannot mutate registry credentials")
    func editorsCannotMutateCredentials() async throws {
        try await withPullSecretTestApp { app, _, project, _, _ in
            let editor = try await TestDataBuilder(db: app.db).createUser(
                username: "secret-editor", email: "secret-editor@example.com")
            try await RoleBindingService.grant(
                principalType: .user, principalID: editor.id!, role: .editor,
                nodeType: .project, nodeID: project.id!, createdBy: nil, on: app.db)
            let editorToken = try await editor.generateAPIKey(on: app.db)

            try await app.test(.POST, credentialsPath(project)) { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: editorToken)
                try req.content.encode([
                    "registry": "ghcr.io", "username": "bot", "secret": "s",
                ])
            } afterResponse: { res in
                #expect(res.status == .forbidden)
            }
            let count = try await RegistryPullSecret.query(on: app.db).count()
            #expect(count == 0)
        }
    }

    // MARK: - DistributionRegistryClient

    /// Boots a bare app with a scripted HTTP client installed, and the real
    /// `DistributionRegistryClient` under test on top of it.
    private func withRegistryClient(
        _ test: (DistributionRegistryClient, FakeRegistryHTTPClient) async throws -> Void
    ) async throws {
        let app = try await Application.makeForTesting()
        do {
            app.controlPlaneConfiguration = try await ControlPlaneConfiguration.load(
                environmentVariables: [:], for: app.environment)
            let fake = FakeRegistryHTTPClient(on: app.eventLoopGroup.next())
            app.clients.use { _ in fake }
            let client = DistributionRegistryClient(app: app)
            try await test(client, fake)
        } catch {
            try await app.shutdownForTesting()
            throw error
        }
        try await app.shutdownForTesting()
    }

    @Test("Bearer flow: challenge, token mint with Basic + scope, manifest with Bearer")
    func bearerFlowResolvesDigest() async throws {
        try await withRegistryClient { client, fake in
            fake.stub(
                urlContaining: "ghcr.io/v2/",
                status: .unauthorized,
                headers: [
                    "WWW-Authenticate":
                        #"Bearer realm="https://ghcr.io/token?tenant=dev","#
                        + #"scope="repository:other/repo:pull,push",service="ghcr.io""#
                ],
                body: "")
            fake.stub(
                urlContaining: "ghcr.io/token",
                status: .ok,
                body: #"{"token":"short-lived-jwt","expires_in":300}"#)
            fake.stub(
                urlContaining: "/v2/acme/worker/manifests/v3",
                status: .ok,
                headers: ["Docker-Content-Digest": sampleDigest],
                body: "{}")

            let ref = try #require(OCIImageReference.parse("ghcr.io/acme/worker:v3"))
            let credential = RegistryBasicCredential(username: "acme-bot", password: "ghp_supersecret")
            let digest = try await client.resolveDigest(for: ref, credential: credential)
            #expect(digest == sampleDigest)

            // The token request carried the constructed pull scope, the
            // service, and the stored credential as Basic auth.
            let tokenRequests = fake.requests(urlContaining: "ghcr.io/token")
            #expect(tokenRequests.count == 1)
            let tokenURL = try #require(tokenRequests.first?.url.string)
            #expect(tokenURL.contains("scope=repository:acme%2Fworker:pull"))
            #expect(tokenURL.contains("service=ghcr.io"))
            #expect(tokenURL.contains("tenant=dev"))
            #expect(!tokenURL.contains("other"))
            #expect(!tokenURL.contains("push"))
            #expect(tokenRequests.first?.headers.basicAuthorization?.username == "acme-bot")

            // The manifest request presented the minted token, not Basic auth.
            let manifestRequests = fake.requests(urlContaining: "/manifests/v3")
            #expect(manifestRequests.first?.headers.first(name: .accept) == OCIMediaType.manifestAcceptHeader)
            #expect(manifestRequests.first?.headers.bearerAuthorization?.token == "short-lived-jwt")
            #expect(manifestRequests.first?.headers.basicAuthorization == nil)
        }
    }

    @Test("Minted tokens are cached until near expiry")
    func tokenCaching() async throws {
        try await withRegistryClient { client, fake in
            fake.stub(
                urlContaining: "ghcr.io/v2/",
                status: .unauthorized,
                headers: ["WWW-Authenticate": #"Bearer realm="https://ghcr.io/token",service="ghcr.io""#],
                body: "")
            fake.stub(
                urlContaining: "ghcr.io/token",
                status: .ok,
                body: #"{"token":"short-lived-jwt","expires_in":300}"#)

            let ref = try #require(OCIImageReference.parse("ghcr.io/acme/worker:v3"))
            let first = try await client.mintPullToken(for: ref, credential: nil)
            let second = try await client.mintPullToken(for: ref, credential: nil)
            #expect(first?.token == "short-lived-jwt")
            #expect(second?.token == "short-lived-jwt")
            #expect(fake.requests(urlContaining: "ghcr.io/token").count == 1)
        }
    }

    @Test("Minting and digest resolution isolate pull secrets with the same username")
    func tokenCacheIsolatesCredentials() async throws {
        try await withRegistryClient { client, fake in
            fake.stub(
                urlContaining: "ghcr.io/v2/",
                status: .unauthorized,
                headers: ["WWW-Authenticate": #"Bearer realm="https://ghcr.io/token",service="ghcr.io""#],
                body: "")
            fake.stub(urlContaining: "ghcr.io/token", status: .ok, body: #"{"token":"first"}"#)
            fake.stub(
                urlContaining: "/manifests/v3", status: .ok,
                headers: ["Docker-Content-Digest": sampleDigest], body: "{}")

            let ref = try #require(OCIImageReference.parse("ghcr.io/acme/worker:v3"))
            let first = RegistryBasicCredential(username: "robot", password: "one")
            let second = RegistryBasicCredential(username: "robot", password: "two")
            #expect(try await client.mintPullToken(for: ref, credential: first)?.token == "first")

            fake.stub(urlContaining: "ghcr.io/token", status: .ok, body: #"{"token":"second"}"#)
            _ = try await client.resolveDigest(for: ref, credential: second)
            let manifest = try #require(fake.requests(urlContaining: "/manifests/v3").first)
            #expect(manifest.headers.bearerAuthorization?.token == "second")
            #expect(try await client.mintPullToken(for: ref, credential: first)?.token == "first")
            #expect(fake.requests(urlContaining: "ghcr.io/token").count == 2)
        }
    }

    @Test("Basic-challenge registries mint no token and resolve with Basic auth")
    func basicOnlyRegistry() async throws {
        try await withRegistryClient { client, fake in
            fake.stub(
                urlContaining: "registry.example.com/v2/",
                status: .unauthorized,
                headers: ["WWW-Authenticate": #"Basic realm="registry""#],
                body: "")
            fake.stub(
                urlContaining: "/v2/team/app/manifests/latest",
                status: .ok,
                headers: ["Docker-Content-Digest": sampleDigest],
                body: "{}")

            let ref = try #require(OCIImageReference.parse("registry.example.com/team/app"))
            let credential = RegistryBasicCredential(username: "u", password: "p")

            let token = try await client.mintPullToken(for: ref, credential: credential)
            #expect(token == nil)

            let digest = try await client.resolveDigest(for: ref, credential: credential)
            #expect(digest == sampleDigest)
            let manifestRequests = fake.requests(urlContaining: "/manifests/latest")
            #expect(manifestRequests.first?.headers.basicAuthorization?.username == "u")
        }
    }

    @Test("Missing Docker-Content-Digest falls back to hashing the manifest bytes")
    func digestFromBody() async throws {
        try await withRegistryClient { client, fake in
            let manifestBody = #"{"schemaVersion":2}"#
            fake.stub(urlContaining: "registry.example.com/v2/", status: .ok, body: "{}")
            fake.stub(
                urlContaining: "/v2/team/app/manifests/latest",
                status: .ok,
                body: manifestBody)

            let ref = try #require(OCIImageReference.parse("registry.example.com/team/app"))
            let digest = try await client.resolveDigest(for: ref, credential: nil)

            let expectedHash = SHA256.hash(data: Data(manifestBody.utf8))
            let expected = "sha256:" + expectedHash.map { String(format: "%02x", $0) }.joined()
            #expect(digest == expected)
        }
    }

    @Test("Plaintext token realms never receive the stored credential")
    func plaintextRealmRefused() async throws {
        try await withRegistryClient { client, fake in
            fake.stub(
                urlContaining: "registry.example.com/v2/",
                status: .unauthorized,
                headers: [
                    "WWW-Authenticate":
                        #"Bearer realm="http://auth.example.com/token",service="registry.example.com""#
                ],
                body: "")
            fake.stub(urlContaining: "auth.example.com/token", status: .ok, body: #"{"token":"t"}"#)

            let ref = try #require(OCIImageReference.parse("registry.example.com/team/app"))
            let credential = RegistryBasicCredential(username: "u", password: "p")
            await #expect(throws: (any Error).self) {
                _ = try await client.mintPullToken(for: ref, credential: credential)
            }
            // The plaintext endpoint was never contacted while holding the secret.
            #expect(fake.requests(urlContaining: "auth.example.com").isEmpty)

            // Anonymous minting over the same realm is fine — nothing at risk.
            let anonymous = try await client.mintPullToken(for: ref, credential: nil)
            #expect(anonymous?.token == "t")
        }
    }

    @Test("Digest-pinned references resolve without any registry traffic")
    func pinnedReferenceSkipsNetwork() async throws {
        try await withRegistryClient { client, fake in
            let ref = try #require(OCIImageReference.parse("ghcr.io/acme/worker@\(sampleDigest)"))
            let digest = try await client.resolveDigest(for: ref, credential: nil)
            #expect(digest == sampleDigest)
            #expect(fake.allRequests.isEmpty)
        }
    }

    // MARK: - Sync assembly

    @Test("Assembly pins the digest, persists it, and mints a bearer credential")
    func assemblyPinsDigestAndMintsToken() async throws {
        try await withPullSecretTestApp { app, _, project, sandbox, _ in
            let row = RegistryPullSecret(
                projectID: project.id!, registry: "ghcr.io", username: "acme-bot",
                secret: "ghp_supersecret")
            try await row.save(on: app.db)

            let scripted = ScriptedRegistryClient(
                digest: sampleDigest,
                token: RegistryPullToken(token: "short-lived-jwt", expiresAt: Date().addingTimeInterval(300)))
            app.registryClient = scripted

            let agentId = try await registerAgent(app: app, sandbox: sandbox)
            let message = try await app.desiredStateAssembler.assemble(agentId: agentId)

            let entry = try #require(message.sandboxes.values.first)
            #expect(entry.spec.imageDigest == sampleDigest)

            try #require(entry.hasRegistryCredential)
            let credential = entry.registryCredential
            #expect(credential.registry == "ghcr.io")
            #expect(credential.username == "acme-bot")
            #expect(credential.password == "short-lived-jwt")
            #expect(credential.bearer == true)
            #expect(credential.hasExpiresAt)

            // The resolver saw the decrypted credential material.
            #expect(scripted.resolveCredentials == ["ghp_supersecret"])

            // The pin is persisted, so the next assembly never re-resolves.
            let stored = try #require(await Sandbox.find(sandbox.id, on: app.db))
            #expect(stored.imageDigest == sampleDigest)
            _ = try await app.desiredStateAssembler.assemble(agentId: agentId)
            #expect(scripted.resolveCallCount == 1)
            #expect(scripted.mintCallCount == 1)
        }
    }

    @Test("Assembly falls back to the stored Basic credential when no token mints")
    func assemblyBasicFallback() async throws {
        try await withPullSecretTestApp { app, _, project, sandbox, _ in
            let row = RegistryPullSecret(
                projectID: project.id!, registry: "ghcr.io", username: "acme-bot",
                secret: "ghp_supersecret")
            try await row.save(on: app.db)

            // Token minting yields nothing (Basic-only registry).
            app.registryClient = ScriptedRegistryClient(digest: sampleDigest, token: nil)

            let agentId = try await registerAgent(app: app, sandbox: sandbox)
            let message = try await app.desiredStateAssembler.assemble(agentId: agentId)

            let entry = try #require(message.sandboxes.values.first)
            try #require(entry.hasRegistryCredential)
            let credential = entry.registryCredential
            #expect(credential.password == "ghp_supersecret")
            #expect(credential.bearer == false)
            #expect(!credential.hasExpiresAt)
        }
    }

    @Test("Public images sync with no credential and survive a failing registry")
    func assemblyPublicImage() async throws {
        try await withPullSecretTestApp { app, _, _, sandbox, _ in
            // No pull secret rows at all; the resolver also fails, which must
            // not block the sync.
            app.registryClient = ScriptedRegistryClient(digest: nil, token: nil, throwOnResolve: true)

            let agentId = try await registerAgent(app: app, sandbox: sandbox)
            let message = try await app.desiredStateAssembler.assemble(agentId: agentId)

            let entry = try #require(message.sandboxes.values.first)
            #expect(!entry.hasRegistryCredential)
            #expect(!entry.spec.hasImageDigest)
        }
    }

    @Test("Sandboxes on their way out get neither resolution nor credentials")
    func assemblySkipsAbsentSandboxes() async throws {
        try await withPullSecretTestApp { app, _, project, sandbox, _ in
            // Even with a matching pull secret, an absent-desired sandbox
            // must not receive credential material.
            let row = RegistryPullSecret(
                projectID: project.id!, registry: "ghcr.io", username: "acme-bot",
                secret: "ghp_supersecret")
            try await row.save(on: app.db)

            let scripted = ScriptedRegistryClient(
                digest: sampleDigest,
                token: RegistryPullToken(token: "jwt", expiresAt: Date().addingTimeInterval(300)))
            app.registryClient = scripted

            sandbox.setFixtureDesiredStatus(.absent)
            try await sandbox.save(on: app.db)

            let agentId = try await registerAgent(app: app, sandbox: sandbox)
            let message = try await app.desiredStateAssembler.assemble(agentId: agentId)

            let entry = try #require(message.sandboxes.values.first)
            #expect(!entry.spec.hasImageDigest)
            #expect(!entry.hasRegistryCredential)
            #expect(scripted.resolveCallCount == 0)
            #expect(scripted.mintCallCount == 0)
        }
    }

    @Test("A policy refusal from token minting sends no credential at all")
    func assemblyPolicyRefusalSendsNothing() async throws {
        try await withPullSecretTestApp { app, _, project, sandbox, _ in
            let row = RegistryPullSecret(
                projectID: project.id!, registry: "ghcr.io", username: "acme-bot",
                secret: "ghp_supersecret")
            try await row.save(on: app.db)

            // An insecure-realm refusal must NOT degrade into the Basic
            // fallback — that would hand the agent the stored secret to
            // present to the very endpoint the client refused.
            app.registryClient = ScriptedRegistryClient(
                digest: sampleDigest, token: nil,
                mintError: RegistryClientError.insecureTokenRealm(
                    registry: "ghcr.io", realm: "http://auth.example.com/token"))

            let agentId = try await registerAgent(app: app, sandbox: sandbox)
            let message = try await app.desiredStateAssembler.assemble(agentId: agentId)

            let entry = try #require(message.sandboxes.values.first)
            #expect(!entry.hasRegistryCredential)
            // The digest pin itself is unaffected.
            #expect(entry.spec.imageDigest == sampleDigest)
        }
    }

    // MARK: - Slow registries (STR-388)

    /// A placed copy of the fixture sandbox, on the same agent.
    private func addSandbox(
        named name: String, image: String, project: Project, agentID: String, app: Application
    ) async throws -> Sandbox {
        let sandbox = try await TestDataBuilder(db: app.db).createSandbox(
            name: name, project: project, image: image)
        sandbox.hypervisorId = agentID
        try await sandbox.save(on: app.db)
        return sandbox
    }

    private func eventually(_ condition: () async throws -> Bool) async throws {
        for _ in 0..<500 {
            if try await condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        Issue.record("condition was not met within 5 seconds")
    }

    @Test("A registry that doesn't answer holds up neither this sync nor the next, and its pin still arrives")
    func slowResolutionDoesNotBlockAssembly() async throws {
        try await withPullSecretTestApp { app, _, project, sandbox, _ in
            app.sandboxRegistryWaitBudget = .milliseconds(100)
            let scripted = ScriptedRegistryClient(digest: sampleDigest, token: nil)
            scripted.hold(registry: "ghcr.io")
            app.registryClient = scripted

            let agentId = try await registerAgent(app: app, sandbox: sandbox)
            _ = try await addSandbox(
                named: "healthy-registry", image: "quay.io/acme/api:v1", project: project, agentID: agentId, app: app)

            let message = try await app.desiredStateAssembler.assemble(agentId: agentId)
            #expect(message.sandboxes.values.count == 2)
            for entry in message.sandboxes.values {
                // The registry that answers is unaffected by the one that doesn't.
                #expect(entry.spec.hasImageDigest == entry.spec.image.hasPrefix("quay.io"))
            }

            // Still running, so the next sync joins it rather than asking again.
            _ = try await app.desiredStateAssembler.assemble(agentId: agentId)
            #expect(scripted.resolveCallCount == 2)

            scripted.release()
            try await eventually {
                try await Sandbox.find(sandbox.id, on: app.db)?.imageDigest == sampleDigest
            }
            let pinned = try await app.desiredStateAssembler.assemble(agentId: agentId)
            #expect(pinned.sandboxes.values.allSatisfy { $0.spec.imageDigest == sampleDigest })
            #expect(scripted.resolveCallCount == 2)
        }
    }

    @Test("A registry that used up the wait is not waited for again while it is slow")
    func slowRegistryIsWaitedForOnce() async throws {
        try await withPullSecretTestApp { app, _, project, sandbox, _ in
            app.sandboxRegistryWaitBudget = .seconds(1)
            let scripted = ScriptedRegistryClient(digest: sampleDigest, token: nil)
            scripted.hold(registry: "ghcr.io")
            defer { scripted.release() }
            app.registryClient = scripted

            let agentId = try await registerAgent(app: app, sandbox: sandbox)
            let clock = ContinuousClock()
            let first = try await clock.measure {
                _ = try await app.desiredStateAssembler.assemble(agentId: agentId)
            }
            #expect(first >= .seconds(1))

            // A different image, so this is new work and not the one in progress.
            _ = try await addSandbox(
                named: "second-image", image: "ghcr.io/acme/api:v1", project: project, agentID: agentId, app: app)
            let second = try await clock.measure {
                _ = try await app.desiredStateAssembler.assemble(agentId: agentId)
            }
            #expect(second < .seconds(1))
            try await eventually { scripted.resolveCallCount == 2 }
        }
    }

    @Test("Sandboxes sharing an image share one lookup, and all of them are pinned")
    func sharedImageIsLookedUpOnce() async throws {
        try await withPullSecretTestApp { app, _, project, sandbox, _ in
            let scripted = ScriptedRegistryClient(digest: sampleDigest, token: nil)
            app.registryClient = scripted

            let agentId = try await registerAgent(app: app, sandbox: sandbox)
            for index in 0..<5 {
                _ = try await addSandbox(
                    named: "copy-\(index)", image: sandbox.image, project: project, agentID: agentId, app: app)
            }

            let message = try await app.desiredStateAssembler.assemble(agentId: agentId)
            #expect(message.sandboxes.values.count == 6)
            #expect(message.sandboxes.values.allSatisfy { $0.spec.imageDigest == sampleDigest })
            #expect(scripted.resolveCallCount == 1)
            let unpinned = try await Sandbox.query(on: app.db).filter(\.$imageDigest == nil).count()
            #expect(unpinned == 0)
        }
    }

    @Test("A sandbox created soon after another with the same image needs no lookup, unless its credential differs")
    func recentLookupIsReused() async throws {
        try await withPullSecretTestApp { app, _, project, sandbox, _ in
            let scripted = ScriptedRegistryClient(digest: sampleDigest, token: nil)
            app.registryClient = scripted
            let agentId = try await registerAgent(app: app, sandbox: sandbox)
            _ = try await app.desiredStateAssembler.assemble(agentId: agentId)
            #expect(scripted.resolveCallCount == 1)

            for name in ["later", "too"] {
                _ = try await addSandbox(
                    named: name, image: sandbox.image, project: project, agentID: agentId, app: app)
            }
            let message = try await app.desiredStateAssembler.assemble(agentId: agentId)
            #expect(message.sandboxes.values.allSatisfy { $0.spec.imageDigest == sampleDigest })
            #expect(scripted.resolveCallCount == 1)
            let unpinned = try await Sandbox.query(on: app.db).filter(\.$imageDigest == nil).count()
            #expect(unpinned == 0)

            try await RegistryPullSecret(
                projectID: project.id!, registry: "ghcr.io", username: "acme-bot", secret: "ghp_supersecret"
            ).save(on: app.db)
            _ = try await addSandbox(
                named: "private", image: sandbox.image, project: project, agentID: agentId, app: app)
            _ = try await app.desiredStateAssembler.assemble(agentId: agentId)
            #expect(scripted.resolveCredentials == [nil, "ghp_supersecret"])
        }
    }

    @Test("A digest is reused only until the tag's lifetime ends")
    func recentDigestExpires() async throws {
        try await withPullSecretTestApp { app, _, _, _, _ in
            let ref = try #require(OCIImageReference.parse("ghcr.io/acme/worker:v3"))
            let key = SandboxRegistryLookups.Key(
                registry: ref.registry, repository: ref.repository, tag: ref.tag, secret: nil, pinsDigest: true)
            let request = SandboxRegistryLookups.Request(
                sandboxIDs: [], operation: { [sampleDigest] in .init(imageDigest: sampleDigest) })
            for (lifetime, expected) in [(Duration.seconds(60), sampleDigest), (.zero, nil)] {
                let lookups = SandboxRegistryLookups(
                    backgroundTasks: app.backgroundTasks, budget: .seconds(5), tagLifetime: lifetime
                ) { _, _ in }
                #expect(await lookups.material(for: [key: request])[key]?.imageDigest == sampleDigest)
                #expect(await lookups.recentDigest(for: ref, secret: nil) == expected)
            }
        }
    }

    @Test("A slow token service leaves the stored credential in the sync, and the token follows")
    func slowMintFallsBackToStoredCredential() async throws {
        try await withPullSecretTestApp { app, _, project, sandbox, _ in
            let row = RegistryPullSecret(
                projectID: project.id!, registry: "ghcr.io", username: "acme-bot",
                secret: "ghp_supersecret")
            try await row.save(on: app.db)

            app.sandboxRegistryWaitBudget = .milliseconds(100)
            let scripted = ScriptedRegistryClient(
                digest: sampleDigest,
                token: RegistryPullToken(token: "short-lived-jwt", expiresAt: Date().addingTimeInterval(300)))
            scripted.hold(registry: "ghcr.io")
            app.registryClient = scripted

            let agentId = try await registerAgent(app: app, sandbox: sandbox)
            let early = try #require(
                try await app.desiredStateAssembler.assemble(agentId: agentId).sandboxes.values.first)
            try #require(early.hasRegistryCredential)
            #expect(early.registryCredential.password == "ghp_supersecret")
            #expect(early.registryCredential.bearer == false)

            scripted.release()
            try await eventually {
                try await Sandbox.find(sandbox.id, on: app.db)?.imageDigest == sampleDigest
            }
            let later = try #require(
                try await app.desiredStateAssembler.assemble(agentId: agentId).sandboxes.values.first)
            #expect(later.registryCredential.password == "short-lived-jwt")
            #expect(later.registryCredential.bearer == true)
            #expect(scripted.mintCallCount == 1)
        }
    }

    @Test("A burst of images reaches one registry a few at a time")
    func lookupsPerRegistryAreCapped() async throws {
        try await withPullSecretTestApp { app, _, project, sandbox, _ in
            app.sandboxRegistryWaitBudget = .milliseconds(100)
            let scripted = ScriptedRegistryClient(digest: sampleDigest, token: nil)
            scripted.hold(registry: "ghcr.io")
            app.registryClient = scripted

            let agentId = try await registerAgent(app: app, sandbox: sandbox)
            for index in 0..<9 {
                _ = try await addSandbox(
                    named: "image-\(index)", image: "ghcr.io/acme/image-\(index):v1", project: project,
                    agentID: agentId, app: app)
            }
            _ = try await app.desiredStateAssembler.assemble(agentId: agentId)
            #expect(scripted.resolveCallCount == SandboxRegistryLookups.maxConcurrentPerRegistry)

            // The rest follow without another sync asking for them.
            scripted.release()
            try await eventually {
                try await Sandbox.query(on: app.db).filter(\.$imageDigest == nil).count() == 0
            }
            #expect(scripted.resolveCallCount == 10)
        }
    }

    @Test("A late pin does not replace one the sandbox already has")
    func firstPinWins() async throws {
        try await withPullSecretTestApp { app, _, _, sandbox, _ in
            let sandboxID = try sandbox.requireID()
            await app.persistImageDigest(sampleDigest, for: [sandboxID])
            await app.persistImageDigest("sha256:" + String(repeating: "0", count: 64), for: [sandboxID])
            let stored = try #require(await Sandbox.find(sandboxID, on: app.db))
            #expect(stored.imageDigest == sampleDigest)
        }
    }
}

// MARK: - Scripted registry client

/// `RegistryClientProtocol` double for assembly tests: returns fixed material
/// and records what it was asked, including the decrypted credential secrets
/// it received.
private final class ScriptedRegistryClient: RegistryClientProtocol, Sendable {
    private struct State {
        let digest: String?
        let token: RegistryPullToken?
        let throwOnResolve: Bool
        let mintError: Error?
        var resolveCredentials: [String?] = []
        var mintCallCount = 0
        var heldRegistry: String?
        var held: [CheckedContinuation<Void, Never>] = []
    }

    private let state: NIOLockedValueBox<State>

    /// Makes digest lookups against `registry` hang until `release()`.
    func hold(registry: String) {
        state.withLockedValue { $0.heldRegistry = registry }
    }

    func release() {
        let held = state.withLockedValue { state in
            state.heldRegistry = nil
            defer { state.held = [] }
            return state.held
        }
        for continuation in held { continuation.resume() }
    }

    private func waitWhileHeld(_ registry: String) async {
        await withCheckedContinuation { continuation in
            let isHeld = state.withLockedValue { state in
                guard state.heldRegistry == registry else { return false }
                state.held.append(continuation)
                return true
            }
            if !isHeld { continuation.resume() }
        }
    }

    init(
        digest: String?, token: RegistryPullToken?, throwOnResolve: Bool = false,
        mintError: Error? = nil
    ) {
        self.state = NIOLockedValueBox(
            State(digest: digest, token: token, throwOnResolve: throwOnResolve, mintError: mintError))
    }

    var resolveCallCount: Int {
        state.withLockedValue { $0.resolveCredentials.count }
    }

    var mintCallCount: Int {
        state.withLockedValue { $0.mintCallCount }
    }

    /// The secret (password) of each credential passed to `resolveDigest`.
    var resolveCredentials: [String?] {
        state.withLockedValue { $0.resolveCredentials }
    }

    func resolveDigest(
        for ref: OCIImageReference, credential: RegistryBasicCredential?
    ) async throws -> String? {
        let result = state.withLockedValue { state -> (digest: String?, shouldThrow: Bool) in
            state.resolveCredentials.append(credential?.password)
            return (state.digest, state.throwOnResolve)
        }
        await waitWhileHeld(ref.registry)
        if result.shouldThrow {
            throw Abort(.badGateway, reason: "scripted resolution failure")
        }
        return result.digest
    }

    func mintPullToken(
        for ref: OCIImageReference, credential: RegistryBasicCredential?
    ) async throws -> RegistryPullToken? {
        let result = state.withLockedValue { state -> (token: RegistryPullToken?, error: Error?) in
            state.mintCallCount += 1
            return (state.token, state.mintError)
        }
        if let mintError = result.error {
            throw mintError
        }
        return result.token
    }
}

// MARK: - Scripted HTTP client

/// Vapor `Client` double for `DistributionRegistryClient` tests, in the mold
/// of `FakeIdPClient`: URL-substring stubs (with response headers, which the
/// registry flow needs for challenges and digests) plus request recording.
private final class FakeRegistryHTTPClient: Client, Sendable {
    struct Stub {
        var status: HTTPStatus
        var headers: HTTPHeaders
        var body: String
    }

    private struct State {
        var stubs: [(match: String, stub: Stub)] = []
        var recorded: [ClientRequest] = []
    }

    let eventLoop: EventLoop
    private let state = NIOLockedValueBox(State())

    init(on eventLoop: EventLoop) {
        self.eventLoop = eventLoop
    }

    func stub(urlContaining match: String, status: HTTPStatus, headers: HTTPHeaders = [:], body: String) {
        state.withLockedValue {
            $0.stubs.append((match, Stub(status: status, headers: headers, body: body)))
        }
    }

    var allRequests: [ClientRequest] {
        state.withLockedValue { $0.recorded }
    }

    func requests(urlContaining match: String) -> [ClientRequest] {
        state.withLockedValue { $0.recorded.filter { $0.url.string.contains(match) } }
    }

    func delegating(to eventLoop: EventLoop) -> Client {
        self
    }

    func send(_ request: ClientRequest) -> EventLoopFuture<ClientResponse> {
        let stub = state.withLockedValue { state -> Stub? in
            state.recorded.append(request)
            return state.stubs.last { request.url.string.contains($0.match) }?.stub
        }
        guard let stub else {
            return eventLoop.makeFailedFuture(
                Abort(.badGateway, reason: "FakeRegistryHTTPClient has no stub for \(request.url.string)"))
        }
        return eventLoop.makeSucceededFuture(
            ClientResponse(status: stub.status, headers: stub.headers, body: ByteBuffer(string: stub.body)))
    }
}
