import Fluent
import Foundation
import SPIREServerAPI
import SQLKit
import StratoShared
import Testing
import Vapor
import VaporTesting

import AppTestSupport
@testable import App

/// Tests for the agent enrollment flow, which *is* SPIRE provisioning: creating
/// an enrollment prepares the workload entry, bootstrap redemption mints the
/// one-time join token, and an unconfigured SPIRE instance is refused. Revoking
/// an enrollment
/// deprovisions the grant it still owns and fails closed when the SPIRE server
/// is unreachable.
@Suite("SPIRE Registration Flow Tests", .postgresFixture)
final class SPIRERegistrationFlowTests: BaseTestCase {

    // MARK: - Helpers

    private func makeAdmin(on db: Database) async throws -> String {
        let admin = User(
            username: "spire-admin",
            email: "spire-admin@example.com",
            displayName: "SPIRE Admin"
        )
        try await admin.save(on: db)
        try await admin.makeSystemAdmin(on: db)
        return try await admin.generateAPIKey(on: db)
    }

    private func makeConfig() -> SPIRERegistrationConfig {
        SPIRERegistrationConfig(
            trustDomain: "strato.local",
            serverAPIAddress: .tcp(host: "127.0.0.1", port: 1),
            serverPublicAddress: "spire.example.com:8085",
            agentSelectors: [SPIRESelector(type: "unix", value: "uid:0")],
            svidTTLSeconds: 1800
        )
    }

    @Test(
        "The default address for nodes keeps the control plane's host, IPv6 included",
        arguments: [
            ("https://cp.example.com:8443/", "cp.example.com:8085"),
            ("cp.example.com", "cp.example.com:8085"),
            ("192.0.2.10:8080", "192.0.2.10:8085"),
            ("https://[fd31:64ad:14::40]:8443", "[fd31:64ad:14::40]:8085"),
            ("[fd31:64ad:14::40]", "[fd31:64ad:14::40]:8085"),
            ("fd31:64ad:14::40", "[fd31:64ad:14::40]:8085"),
        ])
    func defaultPublicAddress(externalHostname: String, expected: String) async throws {
        let configuration = try await ControlPlaneConfiguration.load(
            environmentVariables: [
                "SPIRE_ENABLED": "true",
                "SPIRE_SERVER_API_ADDRESS": "127.0.0.1:8085",
                "EXTERNAL_HOSTNAME": externalHostname,
            ],
            for: .testing)
        #expect(try SPIRERegistrationConfig.fromConfiguration(configuration)?.serverPublicAddress == expected)
    }

    @discardableResult
    private func installFakeSPIRE(on app: Application, fake: FakeSPIREServerAPI) -> FakeSPIREServerAPI {
        app.spireRegistrationService = SPIRERegistrationService(
            api: fake, config: makeConfig(), logger: app.logger)
        return fake
    }

    private struct CreateEnrollmentBody: Content {
        let agentName: String
        var expirationHours: Int? = nil
        var organizationId: UUID? = nil
        var siteId: UUID? = nil
    }

    /// Enrollments must carry an owning organization; mint one per test app.
    private func makeOrg(on db: Database) async throws -> UUID {
        let org = Organization(name: "SPIRE Org", description: "org for SPIRE tests")
        try await org.save(on: db)
        return try org.requireID()
    }

    /// A site for the org to enroll agents into. Enrollment now requires one,
    /// so tests that drive `createEnrollment` to success need a real site whose
    /// scope contains the enrollment's org.
    private func makeSite(on db: Database, org: UUID, name: String = "spire-dc") async throws -> UUID {
        let site = Site(name: name, organizationScope: .organization(org))
        try await site.save(on: db)
        return try site.requireID()
    }

    /// An enrollment row as `createEnrollment` would have left it, without
    /// driving the endpoint (which would also call the fake SPIRE API and
    /// pollute the call recordings these tests assert on).
    private func makeEnrollment(agentName: String = "node-a") -> AgentEnrollment {
        AgentEnrollment(
            agentName: agentName,
            spiffeID: "spiffe://strato.local/agent/\(agentName)",
            expirationHours: 1)
    }

    // MARK: - Enrollment creation

    @Test("The enrollment installer wrapper pins its revision and forwards arguments")
    func enrollmentInstallerPinsRevisionAndForwardsArguments() throws {
        let gitSHA = String(repeating: "a", count: 40)
        let installerURL = try AgentController.installerURL(gitSHA: gitSHA)
        let script = AgentController.installerScript(
            bootstrapURL: "https://strato.example.com/api/agent-enrollments/bootstrap",
            installerURL: installerURL, agentVersion: nil)

        #expect(script.contains("if [ \"$#\" -lt 1 ]; then"))
        #expect(
            script.contains(
                "https://raw.githubusercontent.com/samcat116/strato/\(gitSHA)/deploy/agent/install.sh"))
        #expect(!script.contains("/main/deploy/agent/install.sh"))
        #expect(throws: Abort.self) {
            try AgentController.installerURL(gitSHA: "unknown")
        }

        let enrollment = try Self.runInstallerWrapper(script, ["enroll_v1_abc", "--network-mode", "user"])
        #expect(enrollment.status == 0)
        #expect(
            enrollment.installerArguments == [
                "--enrollment-token", "enroll_v1_abc",
                "--enrollment-api-url", "https://strato.example.com/api/agent-enrollments/bootstrap",
                "--network-mode", "user",
            ])

        let upgrade = try Self.runInstallerWrapper(script, ["--upgrade-spire-agent", "--spire-version", "1.2.3"])
        #expect(upgrade.status == 0)
        #expect(upgrade.installerArguments == ["--upgrade-spire-agent", "--spire-version", "1.2.3"])

        for arguments in [[], ["not-a-token"], ["--network-mode", "user"]] {
            let refused = try Self.runInstallerWrapper(script, arguments)
            #expect(refused.status == 2)
            #expect(refused.installerArguments.isEmpty)
        }
    }

    @Test(
        "A new node installs the agent version that fits this control plane",
        arguments: [
            ("v1.2.3", ["--version", "v1.2.3"]),
            ("1.2.3", ["--version", "v1.2.3"]),
            ("main-0123456789ab", ["--version", "main-0123456789ab"]),
            ("main", []),
            ("dev", []),
            ("1.2.3; reboot", []),
        ] as [(String, [String])])
    func enrollmentInstallerPinsAgentVersion(version: String, expected: [String]) throws {
        let script = AgentController.installerScript(
            bootstrapURL: "https://strato.example.com/bootstrap",
            installerURL: "https://example.com/install.sh", agentVersion: version)

        let enrollment = try Self.runInstallerWrapper(script, ["enroll_v1_abc", "--version", "v9.9.9"])
        #expect(
            enrollment.installerArguments == [
                "--enrollment-token", "enroll_v1_abc",
                "--enrollment-api-url", "https://strato.example.com/bootstrap",
            ] + expected + ["--version", "v9.9.9"])

        let upgrade = try Self.runInstallerWrapper(script, ["--upgrade-spire-agent"])
        #expect(upgrade.installerArguments == ["--upgrade-spire-agent"])
    }

    /// Runs the wrapper with a `curl` that delivers an installer which only
    /// prints its arguments, one per line.
    private static func runInstallerWrapper(
        _ script: String, _ arguments: [String]
    ) throws -> (status: Int32, installerArguments: [String]) {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("installer-wrapper-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let curl = directory.appendingPathComponent("curl")
        try #"""
        #!/bin/sh
        while [ "$1" != -o ]; do shift; done
        echo 'printf "%s\n" "$@"' > "$2"
        """#.write(to: curl, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: curl.path)

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", script, "install"] + arguments
        process.environment = ["PATH": "\(directory.path):/usr/bin:/bin"]
        let output = Pipe()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        try process.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        let lines = String(decoding: data, as: UTF8.self).split(separator: "\n").map(String.init)
        return (process.terminationStatus, lines)
    }

    @Test("Creating an enrollment returns one opaque token and redemption derives SPIRE configuration")
    func createEnrollmentProvisionsSPIRE() async throws {
        try await withTestApp { app in
            let adminToken = try await makeAdmin(on: app.db)
            let orgId = try await makeOrg(on: app.db)
            let siteId = try await makeSite(on: app.db, org: orgId)
            let fake = installFakeSPIRE(on: app, fake: FakeSPIREServerAPI())

            var created: AgentEnrollmentResponse?
            try await app.test(.POST, "/api/agent-enrollments") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: adminToken)
                try req.content.encode(
                    CreateEnrollmentBody(
                        agentName: "node-a", expirationHours: 2, organizationId: orgId, siteId: siteId))
            } afterResponse: { res in
                #expect(res.status == .ok)
                let response = try res.content.decode(AgentEnrollmentResponse.self)

                #expect(response.agentName == "node-a")
                #expect(response.spiffeId == "spiffe://strato.local/agent/node-a")
                #expect(response.trustDomain == "strato.local")
                #expect(response.spireServerAddress == "spire.example.com:8085")
                #expect(response.bootstrapToken.hasPrefix("enroll_v1_"))

                let command = response.bootstrapCommand
                // The host sees one opaque token, never the individual
                // identity and network values the server owns.
                #expect(command.hasPrefix("curl -fsSL"))
                #expect(command.contains("/api/agent-enrollments/install"))
                #expect(command.contains("| sudo bash -s --"))
                #expect(command.contains(response.bootstrapToken))
                #expect(!command.contains("node-a"))
                #expect(!command.contains("fake-join-token"))
                #expect(!command.contains("spire.example.com:8085"))
                #expect(!command.contains("strato.local"))
                created = response
            }

            // Creation prepares the workload entry but does not mint a SPIRE
            // bearer that would then need storing or pasting.
            #expect(await fake.joinTokenRequests.isEmpty)

            let response = try #require(created)
            try await app.test(.POST, "/api/agent-enrollments/bootstrap") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: response.bootstrapToken)
            } afterResponse: { res in
                #expect(res.status == .ok)
                #expect(res.headers.first(name: .contentType) == AgentBootstrapBundle.mediaType)
                let lines = res.body.string.split(separator: "\n").map(String.init)
                #expect(lines.count == 7)
                #expect(lines.first == "STRATO_AGENT_BOOTSTRAP_V1")
                let decoded = try lines.dropFirst().map { line in
                    let data = try #require(Data(base64Encoded: line))
                    return String(decoding: data, as: UTF8.self)
                }
                #expect(decoded[0].hasPrefix("wss://"))
                #expect(decoded[0].hasSuffix("/agent/ws"))
                #expect(decoded[1] == "node-a")
                #expect(decoded[2] == "fake-join-token")
                #expect(decoded[3] == "spire.example.com:8085")
                #expect(decoded[4] == "strato.local")
                #expect(decoded[5] == "spiffe://strato.local/control-plane")
            }

            // The just-in-time join token cannot outlive the enrollment.
            let joinTokenRequests = await fake.joinTokenRequests
            #expect(joinTokenRequests.count == 1)
            #expect((7190...7200).contains(Int(joinTokenRequests.first?.ttlSeconds ?? 0)))
            #expect(joinTokenRequests.first?.agentID == "spiffe://strato.local/node/node-a")

            // The workload entry matches what the mTLS WebSocket path expects
            let entries = await fake.createdEntries
            #expect(entries.count == 1)
            #expect(entries.first?.spiffeID == "spiffe://strato.local/agent/node-a")
            #expect(entries.first?.parentID == "spiffe://strato.local/node/node-a")
            #expect(entries.first?.selectors == [SPIRESelector(type: "unix", value: "uid:0")])
            #expect(entries.first?.x509SVIDTTLSeconds == 1800)

            // The persisted row carries the scope a registering agent inherits.
            let row = try #require(
                try await AgentEnrollment.query(on: app.db).filter(\.$agentName == "node-a").first())
            #expect(row.organizationID == orgId)
            #expect(row.siteID == siteId)
            #expect(row.isUsed == false)
            #expect(row.bootstrapTokenHash == nil)
        }
    }

    @Test("Bootstrap redemption claims the bearer before minting a SPIRE join token")
    func bootstrapRedemptionClaimsBeforeMinting() async throws {
        try await withTestApp { app in
            let token = AgentEnrollment.generateBootstrapToken()
            let enrollment = AgentEnrollment(
                agentName: "node-a",
                spiffeID: "spiffe://strato.local/agent/node-a",
                bootstrapTokenHash: AgentEnrollment.hashBootstrapToken(token))
            try await enrollment.save(on: app.db)

            let fake = installFakeSPIRE(on: app, fake: FakeSPIREServerAPI())
            await fake.holdNextJoinTokenRequest()

            async let firstStatus = Self.redeemBootstrap(token, on: app)
            await fake.waitForJoinTokenRequests(1)

            // The first request is suspended inside SPIRE. A replay must
            // already see the bearer as consumed rather than mint a second
            // independent node credential.
            let replayStatus = try await Self.redeemBootstrap(token, on: app)
            await fake.releaseHeldJoinTokenRequest()

            #expect(try await firstStatus == .ok)
            #expect(replayStatus == .unauthorized)
            #expect(await fake.joinTokenRequests.count == 1)
        }
    }

    @Test("A failed SPIRE mint leaves the one-time bootstrap bearer consumed")
    func failedBootstrapMintConsumesBearer() async throws {
        try await withTestApp { app in
            let token = AgentEnrollment.generateBootstrapToken()
            let enrollment = AgentEnrollment(
                agentName: "node-a",
                spiffeID: "spiffe://strato.local/agent/node-a",
                bootstrapTokenHash: AgentEnrollment.hashBootstrapToken(token))
            try await enrollment.save(on: app.db)

            let fake = installFakeSPIRE(on: app, fake: FakeSPIREServerAPI())
            await fake.setFailJoinToken(true)
            #expect(try await Self.redeemBootstrap(token, on: app) == .badGateway)

            await fake.setFailJoinToken(false)
            #expect(try await Self.redeemBootstrap(token, on: app) == .unauthorized)
            #expect(await fake.joinTokenRequests.isEmpty)
        }
    }

    @Test("Revocation waits for an in-flight bootstrap mint and withdraws its credential")
    func revocationSerializesWithBootstrapMint() async throws {
        try await withTestApp { app in
            let adminToken = try await makeAdmin(on: app.db)
            let token = AgentEnrollment.generateBootstrapToken()
            let enrollment = AgentEnrollment(
                agentName: "node-a",
                spiffeID: "spiffe://strato.local/agent/node-a",
                bootstrapTokenHash: AgentEnrollment.hashBootstrapToken(token))
            try await enrollment.save(on: app.db)
            let enrollmentID = try enrollment.requireID()

            let fake = installFakeSPIRE(on: app, fake: FakeSPIREServerAPI())
            await fake.holdNextJoinTokenRequest()

            async let redemptionStatus = Self.redeemBootstrap(token, on: app)
            await fake.waitForJoinTokenRequests(1)
            async let revocationStatus = Self.revokeEnrollment(
                enrollmentID, adminToken: adminToken, on: app)

            // Revocation must not deprovision and delete the row while the
            // credential mint is still suspended. Otherwise that mint can
            // complete after the reported revocation and survive it.
            try await Task.sleep(for: .milliseconds(100))
            #expect(await fake.deletedSPIFFEIDs.isEmpty)
            #expect(try await AgentEnrollment.find(enrollmentID, on: app.db) != nil)

            await fake.releaseHeldJoinTokenRequest()
            #expect(try await redemptionStatus == .ok)
            #expect(try await revocationStatus == .noContent)
            #expect(try await AgentEnrollment.find(enrollmentID, on: app.db) == nil)
            #expect(
                await fake.deletedSPIFFEIDs
                    == [
                        "spiffe://strato.local/agent/node-a",
                        "spiffe://strato.local/node/node-a",
                    ])
            #expect(await fake.evictedAgentIDs == ["spiffe://strato.local/node/node-a"])
        }
    }

    @Test("An existing identical SPIRE entry is reused, not an error")
    func createEnrollmentReusesExistingEntry() async throws {
        try await withTestApp { app in
            let adminToken = try await makeAdmin(on: app.db)
            let orgId = try await makeOrg(on: app.db)
            let siteId = try await makeSite(on: app.db, org: orgId)
            let fake = FakeSPIREServerAPI()
            await fake.setEntryResult(.alreadyExists(entryID: "existing-entry"))
            installFakeSPIRE(on: app, fake: fake)

            try await app.test(.POST, "/api/agent-enrollments") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: adminToken)
                try req.content.encode(
                    CreateEnrollmentBody(agentName: "node-a", organizationId: orgId, siteId: siteId))
            } afterResponse: { res in
                #expect(res.status == .ok)
                let response = try res.content.decode(AgentEnrollmentResponse.self)
                #expect(response.bootstrapToken.hasPrefix("enroll_v1_"))
            }
        }
    }

    @Test("SPIRE provisioning failure returns 502 and persists nothing")
    func createEnrollmentFailsClosedWhenSPIREUnreachable() async throws {
        try await withTestApp { app in
            let adminToken = try await makeAdmin(on: app.db)
            let orgId = try await makeOrg(on: app.db)
            let siteId = try await makeSite(on: app.db, org: orgId)
            let fake = FakeSPIREServerAPI()
            await fake.setFailCreateEntry(true)
            installFakeSPIRE(on: app, fake: fake)

            try await app.test(.POST, "/api/agent-enrollments") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: adminToken)
                try req.content.encode(
                    CreateEnrollmentBody(agentName: "node-a", organizationId: orgId, siteId: siteId))
            } afterResponse: { res in
                #expect(res.status == .badGateway)
            }

            let enrollmentCount = try await AgentEnrollment.query(on: app.db).count()
            #expect(enrollmentCount == 0)
        }
    }

    @Test("Agent names unusable as SPIFFE path segments are rejected with 400")
    func createEnrollmentRejectsInvalidSPIFFEName() async throws {
        try await withTestApp { app in
            let adminToken = try await makeAdmin(on: app.db)
            let orgId = try await makeOrg(on: app.db)
            installFakeSPIRE(on: app, fake: FakeSPIREServerAPI())

            try await app.test(.POST, "/api/agent-enrollments") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: adminToken)
                try req.content.encode(CreateEnrollmentBody(agentName: "node/../evil", organizationId: orgId))
            } afterResponse: { res in
                #expect(res.status == .badRequest)
            }

            let enrollmentCount = try await AgentEnrollment.query(on: app.db).count()
            #expect(enrollmentCount == 0)
        }
    }

    @Test("Without SPIRE configured, enrolling an agent is refused naming the missing settings")
    func createEnrollmentRequiresSPIRE() async throws {
        try await withTestApp { app in
            let adminToken = try await makeAdmin(on: app.db)
            let orgId = try await makeOrg(on: app.db)

            // No `spireRegistrationService`: mTLS is the only agent auth path,
            // so without SPIRE there is no way to enroll a node at all. A
            // siteId is supplied so the request clears validation and reaches
            // the SPIRE-missing check; the site is never resolved on this path.
            try await app.test(.POST, "/api/agent-enrollments") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: adminToken)
                try req.content.encode(
                    CreateEnrollmentBody(agentName: "node-a", organizationId: orgId, siteId: UUID()))
            } afterResponse: { res in
                #expect(res.status == .serviceUnavailable)
                let body = res.body.string
                #expect(body.contains("SPIRE_ENABLED"))
                #expect(body.contains("SPIRE_SERVER_API_ADDRESS"))
            }

            let enrollmentCount = try await AgentEnrollment.query(on: app.db).count()
            #expect(enrollmentCount == 0)
        }
    }

    @Test("A second enrollment for a name that already has one is a 409")
    func createEnrollmentRejectsDuplicateName() async throws {
        try await withTestApp { app in
            let adminToken = try await makeAdmin(on: app.db)
            let orgId = try await makeOrg(on: app.db)
            let siteId = try await makeSite(on: app.db, org: orgId)
            installFakeSPIRE(on: app, fake: FakeSPIREServerAPI())

            try await app.test(.POST, "/api/agent-enrollments") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: adminToken)
                try req.content.encode(
                    CreateEnrollmentBody(agentName: "node-a", organizationId: orgId, siteId: siteId))
            } afterResponse: { res in
                #expect(res.status == .ok)
            }

            // Re-enrolling means revoking the old enrollment first, so its SPIRE
            // grant is withdrawn rather than orphaned beside a second grant for
            // the same identity.
            try await app.test(.POST, "/api/agent-enrollments") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: adminToken)
                try req.content.encode(
                    CreateEnrollmentBody(agentName: "node-a", organizationId: orgId, siteId: siteId))
            } afterResponse: { res in
                #expect(res.status == .conflict)
            }

            let enrollmentCount = try await AgentEnrollment.query(on: app.db).count()
            #expect(enrollmentCount == 1)
        }
    }

    @Test("Enrolling an agent without a site is rejected with 400 and persists nothing")
    func createEnrollmentRequiresSite() async throws {
        try await withTestApp { app in
            let adminToken = try await makeAdmin(on: app.db)
            let orgId = try await makeOrg(on: app.db)
            let fake = installFakeSPIRE(on: app, fake: FakeSPIREServerAPI())

            try await app.test(.POST, "/api/agent-enrollments") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: adminToken)
                try req.content.encode(CreateEnrollmentBody(agentName: "node-a", organizationId: orgId))
            } afterResponse: { res in
                #expect(res.status == .badRequest)
                #expect(res.body.string.contains("site"))
            }

            // Rejected before any SPIRE provisioning, so nothing is persisted.
            let enrollmentCount = try await AgentEnrollment.query(on: app.db).count()
            #expect(enrollmentCount == 0)
            let joinTokenRequests = await fake.joinTokenRequests
            #expect(joinTokenRequests.isEmpty)
        }
    }

    // MARK: - Enrollment revocation

    @Test("Revoking an enrollment for an unregistered node deletes the SPIRE entry")
    func revokeEnrollmentDeprovisions() async throws {
        try await withTestApp { app in
            let adminToken = try await makeAdmin(on: app.db)
            let fake = installFakeSPIRE(on: app, fake: FakeSPIREServerAPI())

            let enrollment = makeEnrollment()
            try await enrollment.save(on: app.db)

            try await app.test(.DELETE, "/api/agent-enrollments/\(enrollment.id!)") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: adminToken)
            } afterResponse: { res in
                #expect(res.status == .noContent)
            }

            // Both the workload entry and the join-token node alias go: the
            // alias is what an unredeemed join token would attest through.
            let deleted = await fake.deletedSPIFFEIDs
            #expect(deleted == ["spiffe://strato.local/agent/node-a", "spiffe://strato.local/node/node-a"])

            // And an already-attested node is evicted, so it cannot regain
            // issuance when a replacement grant recreates the entries.
            let evicted = await fake.evictedAgentIDs
            #expect(evicted == ["spiffe://strato.local/node/node-a"])

            let remaining = try await AgentEnrollment.query(on: app.db).count()
            #expect(remaining == 0)
        }
    }

    // MARK: - Revoking a grant from another trust domain

    /// An enrollment naming a trust domain other than the configured one, as
    /// is left behind when `SPIRE_TRUST_DOMAIN` changes.
    private func makeOrphanedDomainEnrollment(agentName: String = "node-orphan") -> AgentEnrollment {
        AgentEnrollment(
            agentName: agentName,
            spiffeID: "spiffe://former.example/agent/\(agentName)",
            trustDomain: "former.example",
            expirationHours: 1)
    }

    @Test("Revoking a grant whose trust domain is unknown fails closed by default")
    func revokeUnknownTrustDomainFailsClosed() async throws {
        try await withTestApp { app in
            let adminToken = try await makeAdmin(on: app.db)
            let fake = installFakeSPIRE(on: app, fake: FakeSPIREServerAPI())

            let enrollment = makeOrphanedDomainEnrollment()
            try await enrollment.save(on: app.db)

            try await app.test(.DELETE, "/api/agent-enrollments/\(enrollment.id!)") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: adminToken)
            } afterResponse: { res in
                #expect(res.status == .serviceUnavailable)
            }

            // Nothing was deleted anywhere — in particular not against the
            // configured domain's server, which would have reported success while
            // the other domain's entries stood.
            let deleted = await fake.deletedSPIFFEIDs
            #expect(deleted.isEmpty)

            let remaining = try await AgentEnrollment.query(on: app.db).count()
            #expect(remaining == 1)
        }
    }

    @Test("skipSpireDeprovision lets an unknown trust domain be revoked anyway")
    func revokeUnknownTrustDomainWithOverride() async throws {
        try await withTestApp { app in
            let adminToken = try await makeAdmin(on: app.db)
            let fake = installFakeSPIRE(on: app, fake: FakeSPIREServerAPI())

            let enrollment = makeOrphanedDomainEnrollment()
            try await enrollment.save(on: app.db)

            // Without this escape hatch the row is permanently undeletable:
            // no server for its domain is configured, so there is nothing to
            // retry.
            try await app.test(
                .DELETE, "/api/agent-enrollments/\(enrollment.id!)?skipSpireDeprovision=true"
            ) { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: adminToken)
            } afterResponse: { res in
                #expect(res.status == .noContent)
            }

            // The override skips deprovisioning; it must not silently retarget
            // the configured server.
            let deleted = await fake.deletedSPIFFEIDs
            #expect(deleted.isEmpty)

            let remaining = try await AgentEnrollment.query(on: app.db).count()
            #expect(remaining == 0)
        }
    }

    @Test("Deregistering an agent whose trust domain is unknown fails closed, and overrides")
    func deregisterUnknownTrustDomain() async throws {
        try await withTestApp { app in
            let adminToken = try await makeAdmin(on: app.db)
            let fake = installFakeSPIRE(on: app, fake: FakeSPIREServerAPI())

            let agent = try await makeAgent(named: "node-orphan", on: app)
            agent.trustDomain = "former.example"
            try await agent.save(on: app.db)
            await app.replicaBridge.recordRoute(agentKey: agent.identity.key)

            try await app.test(.DELETE, "/api/agents/\(agent.id!)") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: adminToken)
            } afterResponse: { res in
                #expect(res.status == .serviceUnavailable)
            }
            #expect(try await Agent.query(on: app.db).count() == 1)

            try await app.test(.DELETE, "/api/agents/\(agent.id!)?skipSpireDeprovision=true") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: adminToken)
            } afterResponse: { res in
                #expect(res.status == .noContent)
            }
            #expect(try await Agent.query(on: app.db).count() == 0)

            let deleted = await fake.deletedSPIFFEIDs
            #expect(deleted.isEmpty)
        }
    }

    @Test("Revoking an expired enrollment still deprovisions")
    func revokeExpiredEnrollmentDeprovisions() async throws {
        try await withTestApp { app in
            let adminToken = try await makeAdmin(on: app.db)
            let fake = installFakeSPIRE(on: app, fake: FakeSPIREServerAPI())

            // Expiry alone does not make the grant inert: the join token may
            // have been redeemed before it expired (spire-agent attests before
            // strato-agent registers), so the grant can still be live.
            let enrollment = makeEnrollment()
            enrollment.expiresAt = Date().addingTimeInterval(-3600)
            try await enrollment.save(on: app.db)

            try await app.test(.DELETE, "/api/agent-enrollments/\(enrollment.id!)") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: adminToken)
            } afterResponse: { res in
                #expect(res.status == .noContent)
            }

            let deleted = await fake.deletedSPIFFEIDs
            #expect(deleted == ["spiffe://strato.local/agent/node-a", "spiffe://strato.local/node/node-a"])
            let evicted = await fake.evictedAgentIDs
            #expect(evicted == ["spiffe://strato.local/node/node-a"])

            let remaining = try await AgentEnrollment.query(on: app.db).count()
            #expect(remaining == 0)
        }
    }

    @Test("Revoking an enrollment whose agent has registered leaves the live agent's entries alone")
    func revokeEnrollmentForRegisteredAgentSkipsSPIRE() async throws {
        try await withTestApp { app in
            let adminToken = try await makeAdmin(on: app.db)
            let fake = installFakeSPIRE(on: app, fake: FakeSPIREServerAPI())

            // Once an Agent row exists the node has attested and registered, so
            // the entries belong to the live agent: they are withdrawn by
            // deregistering it, not by revoking the enrollment it came from.
            let enrollment = makeEnrollment()
            enrollment.markAsUsed()
            try await enrollment.save(on: app.db)
            let agent = try await makeAgent(named: "node-a", on: app)
            try await agent.save(on: app.db)

            try await app.test(.DELETE, "/api/agent-enrollments/\(enrollment.id!)") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: adminToken)
            } afterResponse: { res in
                #expect(res.status == .noContent)
            }

            let deleted = await fake.deletedSPIFFEIDs
            #expect(deleted.isEmpty)
            let evicted = await fake.evictedAgentIDs
            #expect(evicted.isEmpty)

            let remaining = try await AgentEnrollment.query(on: app.db).count()
            #expect(remaining == 0)
        }
    }

    @Test("A used enrollment with no agent row still owns — and revokes — its grant")
    func revokeUsedEnrollmentWithoutAgentDeprovisions() async throws {
        try await withTestApp { app in
            let adminToken = try await makeAdmin(on: app.db)
            let fake = installFakeSPIRE(on: app, fake: FakeSPIREServerAPI())

            // `isUsed` is informational; grant ownership is decided by whether
            // an Agent row exists. A node that attested and was later
            // deregistered must not keep a live grant behind a "used" flag.
            let enrollment = makeEnrollment()
            enrollment.markAsUsed()
            try await enrollment.save(on: app.db)

            try await app.test(.DELETE, "/api/agent-enrollments/\(enrollment.id!)") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: adminToken)
            } afterResponse: { res in
                #expect(res.status == .noContent)
            }

            let deleted = await fake.deletedSPIFFEIDs
            #expect(deleted == ["spiffe://strato.local/agent/node-a", "spiffe://strato.local/node/node-a"])
        }
    }

    @Test("Revocation fails closed when SPIRE is unreachable")
    func revokeFailsClosedWhenSPIREUnreachable() async throws {
        try await withTestApp { app in
            let adminToken = try await makeAdmin(on: app.db)
            let fake = FakeSPIREServerAPI()
            await fake.setFailDelete(true)
            installFakeSPIRE(on: app, fake: fake)

            let enrollment = makeEnrollment()
            try await enrollment.save(on: app.db)

            try await app.test(.DELETE, "/api/agent-enrollments/\(enrollment.id!)") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: adminToken)
            } afterResponse: { res in
                #expect(res.status == .badGateway)
            }

            // The enrollment must remain revocable after SPIRE recovers
            let remaining = try await AgentEnrollment.query(on: app.db).count()
            #expect(remaining == 1)
        }
    }

    @Test("Revoking an enrollment whose node never attested tolerates SPIRE invalidArgument on evict")
    func revokeToleratesNeverAttestedEvict() async throws {
        try await withTestApp { app in
            let adminToken = try await makeAdmin(on: app.db)
            let fake = FakeSPIREServerAPI()
            // A never-redeemed join token means DeleteAgent hits "not an agent"
            // (invalidArgument). Cancelling the grant must still succeed — there
            // is nothing to evict — rather than 502 and strand the enrollment.
            await fake.setEvictInvalidArgument(true)
            installFakeSPIRE(on: app, fake: fake)

            let enrollment = makeEnrollment()
            try await enrollment.save(on: app.db)

            try await app.test(.DELETE, "/api/agent-enrollments/\(enrollment.id!)") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: adminToken)
            } afterResponse: { res in
                #expect(res.status == .noContent)
            }

            // The entries were still deleted; only the (nonexistent) eviction
            // was a no-op.
            let deleted = await fake.deletedSPIFFEIDs
            #expect(deleted == ["spiffe://strato.local/agent/node-a", "spiffe://strato.local/node/node-a"])
            let remaining = try await AgentEnrollment.query(on: app.db).count()
            #expect(remaining == 0)
        }
    }

    @Test("Deregistering a legacy agent tolerates SPIRE invalidArgument on entry deletion")
    func deregisterToleratesMalformedIDDelete() async throws {
        try await withTestApp { app in
            let adminToken = try await makeAdmin(on: app.db)
            let fake = FakeSPIREServerAPI()
            // Legacy agent names with illegal SPIFFE characters (e.g. spaces)
            // make ListEntries reject the filter with invalidArgument. Deleting
            // such an agent must still succeed — no such entry can exist.
            await fake.setDeleteInvalidArgument(true)
            installFakeSPIRE(on: app, fake: fake)

            let agent = try await makeAgent(named: "node-a", on: app)
            try await agent.save(on: app.db)

            try await app.test(.DELETE, "/api/agents/\(agent.id!)") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: adminToken)
            } afterResponse: { res in
                #expect(res.status == .noContent)
            }

            let remaining = try await Agent.query(on: app.db).count()
            #expect(remaining == 0)
        }
    }

    // MARK: - SPIRE enabled without the registration API (misconfiguration)

    /// SPIRE mTLS auth on, but no SPIRE_SERVER_API_ADDRESS: the control plane
    /// cannot deprovision, so revocation paths must fail closed instead of
    /// deleting our records while the node keeps renewing SVIDs.
    private func installSPIREAuthWithoutRegistrationAPI(on app: Application) {
        app.spireService = SPIREService(
            config: SPIREServiceConfig(enabled: true),
            logger: app.logger,
            httpClient: NoopClient()
        )
    }

    @Test("Deregistration fails closed when SPIRE is enabled without the registration API")
    func deregisterFailsClosedWithoutRegistrationAPI() async throws {
        try await withTestApp { app in
            let adminToken = try await makeAdmin(on: app.db)
            installSPIREAuthWithoutRegistrationAPI(on: app)

            let agent = try await makeAgent(named: "node-a", on: app)
            try await agent.save(on: app.db)

            try await app.test(.DELETE, "/api/agents/\(agent.id!)") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: adminToken)
            } afterResponse: { res in
                #expect(res.status == .serviceUnavailable)
            }

            let remaining = try await Agent.query(on: app.db).count()
            #expect(remaining == 1)

            // Explicit operator override for out-of-band-managed entries
            try await app.test(.DELETE, "/api/agents/\(agent.id!)?skipSpireDeprovision=true") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: adminToken)
            } afterResponse: { res in
                #expect(res.status == .noContent)
            }

            let afterOverride = try await Agent.query(on: app.db).count()
            #expect(afterOverride == 0)
        }
    }

    @Test("Revoking a live grant fails closed when SPIRE is enabled without the registration API")
    func revokeFailsClosedWithoutRegistrationAPI() async throws {
        try await withTestApp { app in
            let adminToken = try await makeAdmin(on: app.db)
            installSPIREAuthWithoutRegistrationAPI(on: app)

            let enrollment = makeEnrollment()
            try await enrollment.save(on: app.db)

            try await app.test(.DELETE, "/api/agent-enrollments/\(enrollment.id!)") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: adminToken)
            } afterResponse: { res in
                #expect(res.status == .serviceUnavailable)
            }

            let remaining = try await AgentEnrollment.query(on: app.db).count()
            #expect(remaining == 1)

            // Expiry doesn't unblock it — the join token may have been
            // redeemed before expiry. Only the explicit override does.
            enrollment.expiresAt = Date().addingTimeInterval(-3600)
            try await enrollment.save(on: app.db)

            try await app.test(.DELETE, "/api/agent-enrollments/\(enrollment.id!)") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: adminToken)
            } afterResponse: { res in
                #expect(res.status == .serviceUnavailable)
            }

            try await app.test(
                .DELETE, "/api/agent-enrollments/\(enrollment.id!)?skipSpireDeprovision=true"
            ) { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: adminToken)
            } afterResponse: { res in
                #expect(res.status == .noContent)
            }
        }
    }

    // MARK: - Agent deregistration

    @Test("Deregistering an agent deletes its SPIRE entry")
    func deregisterAgentDeprovisions() async throws {
        try await withTestApp { app in
            let adminToken = try await makeAdmin(on: app.db)
            let fake = installFakeSPIRE(on: app, fake: FakeSPIREServerAPI())

            let agent = try await makeAgent(named: "node-a", on: app)
            try await agent.save(on: app.db)

            try await app.test(.DELETE, "/api/agents/\(agent.id!)") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: adminToken)
            } afterResponse: { res in
                #expect(res.status == .noContent)
            }

            let deleted = await fake.deletedSPIFFEIDs
            #expect(deleted == ["spiffe://strato.local/agent/node-a", "spiffe://strato.local/node/node-a"])

            let evicted = await fake.evictedAgentIDs
            #expect(evicted == ["spiffe://strato.local/node/node-a"])

            let remaining = try await Agent.query(on: app.db).count()
            #expect(remaining == 0)
        }
    }

    @Test("Deregistration fails closed when SPIRE is unreachable")
    func deregisterFailsClosedWhenSPIREUnreachable() async throws {
        try await withTestApp { app in
            let adminToken = try await makeAdmin(on: app.db)
            let fake = FakeSPIREServerAPI()
            await fake.setFailDelete(true)
            installFakeSPIRE(on: app, fake: fake)

            let agent = try await makeAgent(named: "node-a", on: app)
            try await agent.save(on: app.db)

            try await app.test(.DELETE, "/api/agents/\(agent.id!)") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: adminToken)
            } afterResponse: { res in
                #expect(res.status == .badGateway)
            }

            // The agent (and thus the operator's revocation lever) must survive
            let remaining = try await Agent.query(on: app.db).count()
            #expect(remaining == 1)
        }
    }

    // MARK: - Credential renewal

    @Test("Renewing a registered agent's credentials re-arms its enrollment and keeps its record")
    func renewCredentialsKeepsAgent() async throws {
        try await withTestApp { app in
            let adminToken = try await makeAdmin(on: app.db)
            let fake = installFakeSPIRE(on: app, fake: FakeSPIREServerAPI())
            let agent = try await makeAgent(named: "node-a", on: app)
            let agentID = try agent.requireID()
            let enrollment = makeEnrollment()
            enrollment.markAsUsed()
            try await enrollment.save(on: app.db)

            let renewal = try await Self.renewCredentials(agentID, adminToken: adminToken, on: app)
            #expect(renewal.id == enrollment.id)
            #expect(renewal.agentName == "node-a")
            #expect(
                renewal.bootstrapCommand.hasSuffix(
                    "'\(renewal.bootstrapToken)' --renew-credentials 'spiffe://strato.local/agent/node-a'"))
            #expect((3590...3600).contains(renewal.expiresAt.timeIntervalSinceNow.rounded(.up)))

            // Until the host runs the command, its current identity still works.
            #expect(await fake.joinTokenRequests.isEmpty)
            #expect(await fake.deletedSPIFFEIDs.isEmpty)
            #expect(await fake.createdEntries.map(\.spiffeID) == ["spiffe://strato.local/agent/node-a"])

            #expect(try await Self.redeemBootstrap(renewal.bootstrapToken, on: app) == .ok)
            // Only the node's identity is replaced. Withdrawing the workload
            // entry too would leave the renewed node with nothing to fetch.
            #expect(await fake.deletedSPIFFEIDs == ["spiffe://strato.local/node/node-a"])
            #expect(await fake.joinTokenRequests.map(\.agentID) == ["spiffe://strato.local/node/node-a"])

            #expect(try await Self.redeemBootstrap(renewal.bootstrapToken, on: app) == .unauthorized)
            #expect(try await Agent.find(agentID, on: app.db) != nil)
            let row = try #require(try await AgentEnrollment.find(enrollment.id, on: app.db))
            #expect(row.isUsed)
            #expect(!row.isValid)
        }
    }

    @Test("Renewing again invalidates the earlier command")
    func renewCredentialsReplacesEarlierToken() async throws {
        try await withTestApp { app in
            let adminToken = try await makeAdmin(on: app.db)
            installFakeSPIRE(on: app, fake: FakeSPIREServerAPI())
            let agentID = try await makeAgent(named: "node-a", on: app).requireID()

            let first = try await Self.renewCredentials(agentID, adminToken: adminToken, on: app)
            let second = try await Self.renewCredentials(agentID, adminToken: adminToken, on: app)

            #expect(try await Self.redeemBootstrap(first.bootstrapToken, on: app) == .unauthorized)
            #expect(try await Self.redeemBootstrap(second.bootstrapToken, on: app) == .ok)
        }
    }

    @Test("An agent whose enrollment was revoked can still renew, in its own site and organization")
    func renewCredentialsRecreatesRevokedEnrollment() async throws {
        try await withTestApp { app in
            let adminToken = try await makeAdmin(on: app.db)
            installFakeSPIRE(on: app, fake: FakeSPIREServerAPI())
            let agent = try await makeAgent(named: "node-a", on: app)

            let renewal = try await Self.renewCredentials(
                agent.requireID(), adminToken: adminToken, on: app)

            let row = try #require(try await AgentEnrollment.find(renewal.id, on: app.db))
            #expect(row.isUsed)
            #expect(row.siteID == agent.$site.id)
            #expect(row.organizationScope == agent.organizationScope)
            #expect(try await Self.redeemBootstrap(renewal.bootstrapToken, on: app) == .ok)
        }
    }

    @Test(
        "A renewal stops working when another organization's workload lands on the node",
        arguments: [false, true])
    func renewalRefusedAfterForeignPlacement(stillOnItsWay: Bool) async throws {
        try await withTestApp { app in
            let adminToken = try await makeAdmin(on: app.db)
            let fake = installFakeSPIRE(on: app, fake: FakeSPIREServerAPI())
            let agentID = try await makeAgent(named: "node-a", on: app).requireID()
            let early = try await Self.renewCredentials(agentID, adminToken: adminToken, on: app)

            let builder = TestDataBuilder(db: app.db)
            let foreignOrg = try await builder.createOrganization(name: "Foreign Org")
            let foreignProject = try await builder.createProject(
                name: "Foreign Project", description: "d", organization: foreignOrg)
            let vm = try await builder.createVM(name: "foreign-vm", project: foreignProject)
            if stillOnItsWay {
                try await VMMigration(
                    vmID: vm.requireID(), sourceAgentID: UUID(), targetAgentID: agentID, requestedByID: nil,
                    deadline: Date().addingTimeInterval(600)
                ).save(on: app.db)
            } else {
                vm.hypervisorId = agentID.uuidString
                try await vm.save(on: app.db)
            }

            #expect(try await Self.redeemBootstrap(early.bootstrapToken, on: app) == .forbidden)
            #expect(await fake.deletedSPIFFEIDs.isEmpty)
            #expect(await fake.joinTokenRequests.isEmpty)

            // Asking again is allowed only for someone who may manage a node
            // that hosts these workloads, such as this system admin.
            let late = try await Self.renewCredentials(agentID, adminToken: adminToken, on: app)
            #expect(try await Self.redeemBootstrap(late.bootstrapToken, on: app) == .ok)
        }
    }

    @Test("Deregistering an agent cancels its unused renewal")
    func deregisterCancelsRenewal() async throws {
        try await withTestApp { app in
            let adminToken = try await makeAdmin(on: app.db)
            let fake = installFakeSPIRE(on: app, fake: FakeSPIREServerAPI())
            let agentID = try await makeAgent(named: "node-a", on: app).requireID()
            let renewal = try await Self.renewCredentials(agentID, adminToken: adminToken, on: app)

            #expect(try await Self.deregister(agentID, adminToken: adminToken, on: app) == .noContent)

            #expect(try await Self.redeemBootstrap(renewal.bootstrapToken, on: app) == .unauthorized)
            #expect(await fake.joinTokenRequests.isEmpty)
        }
    }

    @Test("A placement refuses a retiring agent without waiting on SPIRE")
    func placementDuringDeregistration() async throws {
        try await withTestApp { app in
            let adminToken = try await makeAdmin(on: app.db)
            let fake = installFakeSPIRE(on: app, fake: FakeSPIREServerAPI())
            let id = try await makeAgent(named: "node-a", on: app).requireID()
            await fake.onNextDelete {
                // Use another transaction while deregistration is inside SPIRE.
                // A blocking placement would time out instead of returning 409.
                try await app.db.transaction { db in
                    let sql = try #require(db as? any SQLDatabase)
                    try await sql.raw("SET LOCAL lock_timeout = '1s'").run()
                    do {
                        try await Agent.requirePlacementTarget(id.uuidString, on: db)
                        Issue.record("Placement accepted a retiring agent")
                    } catch let error as Abort {
                        #expect(error.status == .conflict)
                    }
                }
            }
            #expect(try await Self.deregister(id, adminToken: adminToken, on: app) == .noContent)
            #expect(await fake.deletedSPIFFEIDs.count == 2)
        }
    }

    @Test("Deregistration waits for an in-flight renewal and withdraws its credential")
    func deregisterSerializesWithRenewal() async throws {
        try await withTestApp { app in
            let adminToken = try await makeAdmin(on: app.db)
            let fake = installFakeSPIRE(on: app, fake: FakeSPIREServerAPI())
            let agentID = try await makeAgent(named: "node-a", on: app).requireID()
            let renewal = try await Self.renewCredentials(agentID, adminToken: adminToken, on: app)

            await fake.holdNextJoinTokenRequest()
            async let redemption = Self.redeemBootstrap(renewal.bootstrapToken, on: app)
            await fake.waitForJoinTokenRequests(1)
            async let deregistration = Self.deregister(agentID, adminToken: adminToken, on: app)

            try await Task.sleep(for: .milliseconds(100))
            #expect(try await Agent.find(agentID, on: app.db) != nil)
            await fake.releaseHeldJoinTokenRequest()

            #expect(try await redemption == .ok)
            #expect(try await deregistration == .noContent)
            // The last deletions follow the mint, so its identity goes too.
            #expect(
                await fake.deletedSPIFFEIDs.suffix(2)
                    == ["spiffe://strato.local/agent/node-a", "spiffe://strato.local/node/node-a"])
            #expect(try await Agent.find(agentID, on: app.db) == nil)
        }
    }

    @Test("Deregistration waits for the node's lock even when its enrollment was revoked")
    func deregisterLocksWithoutEnrollment() async throws {
        try await withTestApp { app in
            let adminToken = try await makeAdmin(on: app.db)
            let fake = installFakeSPIRE(on: app, fake: FakeSPIREServerAPI())
            let agent = try await makeAgent(named: "node-a", on: app)
            let agentID = try agent.requireID()

            // Stands in for a renewal that has not saved its enrollment yet.
            let status = try await AgentEnrollment.withOperationLock(
                for: agent.identity, on: app.db, logger: app.logger
            ) { _ in
                try await Self.deregister(agentID, adminToken: adminToken, on: app)
            }

            #expect(status == .conflict)
            #expect(await fake.deletedSPIFFEIDs.isEmpty)
            #expect(try await Agent.find(agentID, on: app.db) != nil)
        }
    }

    @Test("A renewal that cannot reach SPIRE is refused without issuing a token")
    func renewCredentialsFailsClosedWhenSPIREUnreachable() async throws {
        try await withTestApp { app in
            let adminToken = try await makeAdmin(on: app.db)
            let fake = installFakeSPIRE(on: app, fake: FakeSPIREServerAPI())
            await fake.setFailCreateEntry(true)
            let agentID = try await makeAgent(named: "node-a", on: app).requireID()

            try await app.test(.POST, "/api/agents/\(agentID)/actions/renew-credentials") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: adminToken)
            } afterResponse: { res in
                #expect(res.status == .badGateway)
            }
            #expect(try await AgentEnrollment.query(on: app.db).count() == 0)
        }
    }

    @Test("Renewing credentials requires permission on the agent")
    func renewCredentialsRequiresPermission() async throws {
        try await withTestApp { app in
            installFakeSPIRE(on: app, fake: FakeSPIREServerAPI())
            let agentID = try await makeAgent(named: "node-a", on: app).requireID()
            let outsider = User(
                username: "outsider", email: "outsider@example.com", displayName: "Outsider")
            try await outsider.save(on: app.db)
            let token = try await outsider.generateAPIKey(on: app.db)

            try await app.test(.POST, "/api/agents/\(agentID)/actions/renew-credentials") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
            } afterResponse: { res in
                #expect(res.status == .forbidden)
            }
            #expect(try await AgentEnrollment.query(on: app.db).count() == 0)
        }
    }

    private static func renewCredentials(
        _ agentID: UUID, adminToken: String, on app: Application
    ) async throws -> AgentEnrollmentResponse {
        var renewal: AgentEnrollmentResponse?
        try await app.test(.POST, "/api/agents/\(agentID)/actions/renew-credentials") { req in
            req.headers.bearerAuthorization = BearerAuthorization(token: adminToken)
        } afterResponse: { response in
            #expect(response.status == .ok)
            #expect(response.headers.first(name: .cacheControl) == "no-store")
            renewal = try response.content.decode(AgentEnrollmentResponse.self)
        }
        return try #require(renewal)
    }

    private static func deregister(
        _ agentID: UUID, adminToken: String, on app: Application
    ) async throws -> HTTPStatus {
        var status: HTTPStatus?
        try await app.test(.DELETE, "/api/agents/\(agentID)") { req in
            req.headers.bearerAuthorization = BearerAuthorization(token: adminToken)
        } afterResponse: { response in
            status = response.status
        }
        return try #require(status)
    }

    private func makeAgent(named name: String, on app: Application) async throws -> Agent {
        let builder = TestDataBuilder(db: app.db)
        let organization: Organization
        if let existing = try await Organization.query(on: app.db).sort(\.$createdAt).first() {
            organization = existing
        } else {
            organization = try await builder.createOrganization(name: "SPIRE Agent Org")
        }
        let agent = try await builder.createAgent(
            named: name,
            hostname: "\(name).example.com",
            resources: AgentResources(
                totalCPU: 8, availableCPU: 8,
                totalMemory: 16_000_000_000, availableMemory: 16_000_000_000,
                totalDisk: 100_000_000_000, availableDisk: 100_000_000_000),
            organizationScope: .organization(try organization.requireID()))
        // These fixtures represent a registered agent owned by this replica.
        await app.replicaBridge.recordRoute(agentKey: agent.identity.key)
        return agent
    }

    private static func redeemBootstrap(_ token: String, on app: Application) async throws -> HTTPStatus {
        var status: HTTPStatus?
        try await app.test(.POST, "/api/agent-enrollments/bootstrap") { req in
            req.headers.bearerAuthorization = BearerAuthorization(token: token)
        } afterResponse: { response in
            status = response.status
        }
        return try #require(status)
    }

    private static func revokeEnrollment(
        _ enrollmentID: UUID, adminToken: String, on app: Application
    ) async throws -> HTTPStatus {
        var status: HTTPStatus?
        try await app.test(.DELETE, "/api/agent-enrollments/\(enrollmentID)") { req in
            req.headers.bearerAuthorization = BearerAuthorization(token: adminToken)
        } afterResponse: { response in
            status = response.status
        }
        return try #require(status)
    }
}

// MARK: - Unit tests

@Suite("SPIRE Registration Service Unit Tests", .postgresFixture)
struct SPIRERegistrationServiceUnitTests {

    @Test("Bootstrap tokens are opaque, hashed at rest, and consumed by registration")
    func bootstrapTokenLifecycle() {
        let first = AgentEnrollment.generateBootstrapToken()
        let second = AgentEnrollment.generateBootstrapToken()
        #expect(first.hasPrefix("enroll_v1_"))
        #expect(second.hasPrefix("enroll_v1_"))
        #expect(first != second)

        let hash = AgentEnrollment.hashBootstrapToken(first)
        #expect(hash.count == 64)
        #expect(hash != first)

        let enrollment = AgentEnrollment(
            agentName: "node-a",
            spiffeID: "spiffe://strato.local/agent/node-a",
            bootstrapTokenHash: hash)
        #expect(enrollment.isValid)
        enrollment.markAsUsed()
        #expect(!enrollment.isValid)
        #expect(enrollment.bootstrapTokenHash == nil)
    }

    @Test("Bootstrap bundle is versioned and safely base64-encodes every value")
    func bootstrapBundleWireFormat() throws {
        let expected = [
            "wss://agents.example.com/agent/ws", "node-a", "join-token",
            "spire.example.com:443", "org-a.example.com",
            "spiffe://platform.example.com/control-plane",
        ]
        let serialized = AgentBootstrapBundle(
            controlPlaneURL: expected[0],
            agentName: expected[1],
            joinToken: expected[2],
            spireServerAddress: expected[3],
            trustDomain: expected[4],
            controlPlaneSPIFFEID: expected[5]
        ).serialized()
        let lines = serialized.split(separator: "\n").map(String.init)
        #expect(lines.count == 7)
        #expect(lines.first == "STRATO_AGENT_BOOTSTRAP_V1")
        let decoded = try lines.dropFirst().map { line in
            let data = try #require(Data(base64Encoded: line))
            return String(decoding: data, as: UTF8.self)
        }
        #expect(decoded == expected)
    }

    @Test("Agent names are restricted to SPIFFE path segment characters")
    func agentNameValidation() {
        #expect(SPIRERegistrationService.isValidAgentName("node-a"))
        #expect(SPIRERegistrationService.isValidAgentName("Node_1.internal"))
        #expect(!SPIRERegistrationService.isValidAgentName(""))
        #expect(!SPIRERegistrationService.isValidAgentName("."))
        #expect(!SPIRERegistrationService.isValidAgentName(".."))
        #expect(!SPIRERegistrationService.isValidAgentName("node/a"))
        #expect(!SPIRERegistrationService.isValidAgentName("node a"))
        #expect(!SPIRERegistrationService.isValidAgentName("node:a"))
        #expect(!SPIRERegistrationService.isValidAgentName("nöde"))
    }

    @Test("Selector strings parse as type:value")
    func selectorParsing() {
        let simple = SPIRESelector(string: "unix:uid:0")
        #expect(simple?.type == "unix")
        #expect(simple?.value == "uid:0")

        let path = SPIRESelector(string: "unix:path:/usr/local/bin/strato-agent")
        #expect(path?.type == "unix")
        #expect(path?.value == "path:/usr/local/bin/strato-agent")

        #expect(SPIRESelector(string: "no-separator") == nil)
        #expect(SPIRESelector(string: ":empty-type") == nil)
        #expect(SPIRESelector(string: "empty-value:") == nil)
    }
}

// MARK: - Fake SPIRE server API

/// In-memory `SPIREServerAPI` with switchable failure modes, recording every
/// call so tests can assert exactly what was provisioned.
actor FakeSPIREServerAPI: SPIREServerAPI {
    struct JoinTokenRequest: Sendable {
        let ttlSeconds: Int32
        let agentID: String?
    }

    struct CreateEntryRequest: Sendable {
        let spiffeID: String
        let parentID: String
        let selectors: [SPIRESelector]
        let x509SVIDTTLSeconds: Int32
    }

    struct MintJWTSVIDRequest: Sendable {
        let spiffeID: String
        let audience: [String]
        let ttlSeconds: Int32
    }

    private(set) var joinTokenRequests: [JoinTokenRequest] = []
    private(set) var createdEntries: [CreateEntryRequest] = []
    private(set) var mintedJWTSVIDs: [MintJWTSVIDRequest] = []
    private(set) var deletedSPIFFEIDs: [String] = []
    private(set) var evictedAgentIDs: [String] = []

    private var failJoinToken = false
    private var holdNextJoinToken = false
    private var heldJoinTokenContinuation: CheckedContinuation<Void, Never>?
    private var joinTokenRequestWaiters: [(count: Int, continuation: CheckedContinuation<Void, Never>)] = []
    private var failCreateEntry = false
    private var failMintJWTSVID = false
    private var mintedSPIFFEIDOverride: String?
    private var failDelete = false
    private var deleteInvalidArgument = false
    private var evictInvalidArgument = false
    private var entryResult: SPIREEntryCreationResult = .created(entryID: "entry-1")
    private var entries: [SPIREEntry] = []
    private var agents: [SPIREAgent] = []
    private var federationRelationships: [SPIREFederationRelationship] = []
    private var failFederation = false
    private var bundle = SPIREBundle(trustDomain: "strato.local", x509Authorities: [])

    func setFailJoinToken(_ fail: Bool) { failJoinToken = fail }
    func holdNextJoinTokenRequest() { holdNextJoinToken = true }
    func waitForJoinTokenRequests(_ count: Int) async {
        guard joinTokenRequests.count < count else { return }
        await withCheckedContinuation { continuation in
            joinTokenRequestWaiters.append((count, continuation))
        }
    }
    func releaseHeldJoinTokenRequest() {
        heldJoinTokenContinuation?.resume()
        heldJoinTokenContinuation = nil
    }
    func setFailCreateEntry(_ fail: Bool) { failCreateEntry = fail }
    func setFailDelete(_ fail: Bool) { failDelete = fail }
    func setFailMintJWTSVID(_ fail: Bool) { failMintJWTSVID = fail }
    func setMintedSPIFFEIDOverride(_ spiffeID: String?) { mintedSPIFFEIDOverride = spiffeID }
    func setEntries(_ entries: [SPIREEntry]) { self.entries = entries }
    func setAgents(_ agents: [SPIREAgent]) { self.agents = agents }
    func setFederationRelationships(_ relationships: [SPIREFederationRelationship]) {
        self.federationRelationships = relationships
    }
    func setBundle(_ bundle: SPIREBundle) { self.bundle = bundle }
    /// listFederationRelationships throws, as SPIRE does when the trustdomain
    /// API is unreachable.
    func setFailFederation(_ fail: Bool) { failFederation = fail }
    /// deleteEntries throws invalidArgument, as SPIRE does for a malformed
    /// SPIFFE ID filter (legacy agent names with illegal characters).
    func setDeleteInvalidArgument(_ fail: Bool) { deleteInvalidArgument = fail }
    /// evictAgent throws invalidArgument, as SPIRE does when the id is not an
    /// attested agent (a node that never redeemed its join token).
    func setEvictInvalidArgument(_ fail: Bool) { evictInvalidArgument = fail }
    func setEntryResult(_ result: SPIREEntryCreationResult) { entryResult = result }

    func createJoinToken(ttlSeconds: Int32, agentID: String?) async throws -> SPIREJoinToken {
        if failJoinToken {
            throw SPIREServerAPIError.unreachable("fake: SPIRE server down")
        }
        joinTokenRequests.append(JoinTokenRequest(ttlSeconds: ttlSeconds, agentID: agentID))
        let readyWaiters = joinTokenRequestWaiters.filter { joinTokenRequests.count >= $0.count }
        joinTokenRequestWaiters.removeAll { joinTokenRequests.count >= $0.count }
        for waiter in readyWaiters {
            waiter.continuation.resume()
        }
        if holdNextJoinToken {
            holdNextJoinToken = false
            await withCheckedContinuation { continuation in
                heldJoinTokenContinuation = continuation
            }
        }
        return SPIREJoinToken(
            value: "fake-join-token",
            expiresAt: Date().addingTimeInterval(TimeInterval(ttlSeconds))
        )
    }

    func createEntry(
        spiffeID: String,
        parentID: String,
        selectors: [SPIRESelector],
        x509SVIDTTLSeconds: Int32
    ) async throws -> SPIREEntryCreationResult {
        if failCreateEntry {
            throw SPIREServerAPIError.unreachable("fake: SPIRE server down")
        }
        createdEntries.append(
            CreateEntryRequest(
                spiffeID: spiffeID,
                parentID: parentID,
                selectors: selectors,
                x509SVIDTTLSeconds: x509SVIDTTLSeconds
            ))
        return entryResult
    }

    private var nextDelete: (@Sendable () async throws -> Void)?

    func onNextDelete(_ operation: @escaping @Sendable () async throws -> Void) {
        nextDelete = operation
    }

    func deleteEntries(spiffeID: String) async throws -> Int {
        let operation = nextDelete
        nextDelete = nil
        try await operation?()
        if failDelete {
            throw SPIREServerAPIError.unreachable("fake: SPIRE server down")
        }
        if deleteInvalidArgument {
            throw SPIREServerAPIError.invalidArgument("fake: malformed SPIFFE ID filter")
        }
        deletedSPIFFEIDs.append(spiffeID)
        return 1
    }

    func evictAgent(spiffeID: String) async throws -> Bool {
        if failDelete {
            throw SPIREServerAPIError.unreachable("fake: SPIRE server down")
        }
        if evictInvalidArgument {
            throw SPIREServerAPIError.invalidArgument("fake: id is not an attested agent")
        }
        evictedAgentIDs.append(spiffeID)
        return true
    }

    func mintJWTSVID(spiffeID: String, audience: [String], ttlSeconds: Int32) async throws -> SPIREJWTSVID {
        if failMintJWTSVID {
            throw SPIREServerAPIError.unreachable("fake: SPIRE server down")
        }
        mintedJWTSVIDs.append(
            MintJWTSVIDRequest(spiffeID: spiffeID, audience: audience, ttlSeconds: ttlSeconds))
        return SPIREJWTSVID(
            token: "fake-jwt-svid",
            spiffeID: mintedSPIFFEIDOverride ?? spiffeID,
            expiresAt: Date().addingTimeInterval(TimeInterval(ttlSeconds))
        )
    }

    func listEntries() async throws -> [SPIREEntry] { entries }

    func listAgents() async throws -> [SPIREAgent] { agents }

    func listFederationRelationships() async throws -> [SPIREFederationRelationship] {
        if failFederation {
            throw SPIREServerAPIError.unreachable("fake: SPIRE trustdomain API down")
        }
        return federationRelationships
    }

    func getBundle() async throws -> SPIREBundle {
        if failFederation {
            throw SPIREServerAPIError.unreachable("fake: SPIRE bundle API down")
        }
        return bundle
    }
}
