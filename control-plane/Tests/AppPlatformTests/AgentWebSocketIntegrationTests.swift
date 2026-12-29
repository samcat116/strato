import Fluent
import Crypto
import X509
import Foundation
import NIOConcurrencyHelpers
import NIOCore
import NIOPosix
import NIOWebSocket
import StratoShared
import SwiftProtobuf
import Testing
import Vapor

import AppTestSupport
@testable import App

/// End-to-end tests for the agent WebSocket handshake in
/// ``AgentWebSocketController``. These bind a real Vapor HTTP server on an
/// ephemeral loopback port and drive it with a genuine WebSocket client so the
/// full upgrade → authenticate → buffer → register path executes exactly as it
/// does in production — the XFCC/mTLS auth branch (the only one there is), the
/// frame buffering that protects the register frame that arrives immediately
/// after upgrade, and the refusals that apply when SPIRE is unconfigured or no
/// client certificate is presented. None of this is reachable through Vapor's
/// in-memory `test()` harness, which never performs a WebSocket upgrade.
@Suite("Agent WebSocket Integration", .serialized, .postgresFixture)
struct AgentWebSocketIntegrationTests {

    @Test("Legacy JSON text frames are rejected at the WebSocket boundary")
    func legacyTextFramesAreRejected() async throws {
        try await withRunningApp { app, port in
            self.enableSPIRE(on: app)
            let name = "legacy-text-agent"
            let org = try await self.makeOrg(app: app)
            let enrollment = AgentEnrollment(
                agentName: name, spiffeID: "spiffe://strato.local/agent/" + name,
                expirationHours: 1, organizationScope: .organization(try org.requireID()))
            try await enrollment.save(on: app.db)
            let client = try await AgentTestClient.connect(
                app: app, port: port, name: name, headers: self.xfccHeaders(agentName: name))
            client.sendText(#"{"type":"agent_register","payload":"e30="}"#)
            #expect(try await client.waitForClose() == .unacceptableData)
            #expect(try await Agent.query(on: app.db).count() == 0)
        }
    }

    /// New agents take their owning organization from their enrollment row.
    private func makeOrg(app: Application) async throws -> Organization {
        let org = Organization(name: "WS Org", description: "org for WS tests")
        try await org.save(on: app.db)
        return org
    }

    /// Enable SPIRE mTLS auth without a trust bundle: with
    /// `hasTrustBundle == false` the XFCC `URI=` alone establishes identity
    /// (relying on Envoy's own verification), which is what these tests drive.
    /// The client dials 127.0.0.1, so the controller's local-sidecar check —
    /// the reason a spoofed XFCC from the pod network is refused — passes.
    private func enableSPIRE(on app: Application) {
        let config = SPIREServiceConfig(
            enabled: true,
            trustDomain: "strato.local"
        )
        app.spireService = SPIREService(config: config, logger: app.logger, httpClient: app.client)
    }

    private func xfccHeaders(agentName: String) -> HTTPHeaders {
        var headers = HTTPHeaders()
        headers.add(
            name: "X-Forwarded-Client-Cert",
            value: "URI=spiffe://strato.local/agent/\(agentName)")
        return headers
    }

    @Test("A non-owning replica revokes a deleted agent socket and clears identity claims")
    func nonOwnerDeregisterClosesSocket() async throws {
        let store = InMemoryCoordinationStore()
        try await withRunningApp(coordinationStore: store) { holder, port in
            self.enableSPIRE(on: holder)
            try await withTestApp { requester in
                requester.coordination = CoordinationService(store: store, logger: requester.logger)
                await holder.replicaBridge.start(delegate: holder.agentService)
                await requester.replicaBridge.start(delegate: requester.agentService)
                let builder = TestDataBuilder(db: holder.db)
                let org = try await builder.createOrganization(name: "Revocation Org")
                let agent = try await builder.createAgent(
                    named: "revoked-node", status: .online,
                    organizationScope: .organization(try org.requireID()))
                let identity = agent.identity
                let client = try await AgentTestClient.connect(
                    app: holder, port: port, name: identity.name,
                    headers: self.xfccHeaders(agentName: identity.name))
                client.send(try encodeRegister(agentName: identity.name))
                #expect(try await client.nextEnvelope().type == .agentRegisterResponse)
                #expect(await requester.coordination.agentRoute(agentKey: identity.key) == holder.replicaID)
                // Match the endpoint's order: durable deletion precedes teardown.
                try await agent.delete(on: holder.db)
                try await WorkloadRegistry.deregisterAgent(identity: identity, on: holder.db)
                #expect(await requester.agentService.forceUnregisterAgent(identity) == .confirmed)
                #expect(try await client.waitForClose() == .policyViolation)
                #expect(holder.websocketManager.getConnection(agentKey: identity.key) == nil)
                #expect(await requester.coordination.isAgentPresent(agentKey: identity.key) == false)
                #expect(await requester.coordination.agentRoute(agentKey: identity.key) == nil)
                await #expect(throws: Abort.self) {
                    try await WorkloadRegistry.requireAgentRegistration(identity: identity, on: holder.db)
                }
                #expect(try await WorkloadRegistry.resolve(spiffeID: identity.key, on: holder.db) == nil)
            }
        }
    }

    @Test("The control plane stops cleanly while an agent is still connected")
    func stopsWithConnectedAgent() async throws {
        let connected = NIOLockedValueBox<AgentTestClient?>(nil)
        try await withTestApp { app in
            app.http.server.configuration.shutdownTimeout = .milliseconds(200)
            self.enableSPIRE(on: app)
            let org = try await self.makeOrg(app: app)
            let agent = try await TestDataBuilder(db: app.db).createAgent(
                named: "still-connected", status: .online, organizationScope: .organization(try org.requireID()))
            // The way the process starts it, so that Vapor stops it that way too.
            app.environment.arguments = ["strato", "serve", "--hostname", "127.0.0.1", "--port", "0"]
            try await app.startup()
            let port = try #require(app.http.server.shared.localAddress?.port)
            let client = try await AgentTestClient.connect(
                app: app, port: port, name: agent.name, headers: self.xfccHeaders(agentName: agent.name))
            client.send(try encodeRegister(agentName: agent.name))
            #expect(try await client.nextEnvelope().type == .agentRegisterResponse)
            connected.withLockedValue { $0 = client }
        }
        let client = try #require(connected.withLockedValue { $0 })
        #expect(try await client.waitForClose(timeout: .seconds(2)) == .goingAway)
    }

    @Test("Stopping cuts off a peer that doesn't answer the close, and takes no new sockets")
    func stopsWithSilentPeer() async throws {
        try await withRunningApp { app, port in
            self.enableSPIRE(on: app)
            let channel = try await ClientBootstrap(group: MultiThreadedEventLoopGroup.singleton)
                .connect(host: "127.0.0.1", port: port).get()
            try await channel.writeAndFlush(
                ByteBuffer(
                    string: "GET /agent/ws?name=silent HTTP/1.1\r\nHost: x\r\nConnection: upgrade\r\n"
                        + "Upgrade: websocket\r\nSec-WebSocket-Version: 13\r\n"
                        + "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n\r\n"))
            for _ in 0..<500 where app.openWebSockets.count == 0 { try await Task.sleep(for: .milliseconds(10)) }
            #expect(app.openWebSockets.count == 1)

            await app.openWebSockets.closeAll(limit: .seconds(30))
            #expect(app.openWebSockets.count == 0)
            try await channel.closeFuture.get()

            let late = try await AgentTestClient.connect(
                app: app, port: port, name: "late", headers: self.xfccHeaders(agentName: "late"))
            #expect(try await late.waitForClose() == .goingAway)
        }
    }

    @Test("Registration closes an authenticated socket when the agent has since been taken offline")
    func offlineBeforeReregistration() async throws {
        try await withRunningApp { app, port in
            self.enableSPIRE(on: app)
            let org = try await self.makeOrg(app: app)
            let agent = try await TestDataBuilder(db: app.db).createAgent(
                named: "offline-at-register", status: .online,
                organizationScope: .organization(try org.requireID()))
            let client = try await AgentTestClient.connect(
                app: app, port: port, name: agent.name, headers: self.xfccHeaders(agentName: agent.name))
            client.send(try encodeRegister(agentName: agent.name))
            #expect(try await client.nextEnvelope().type == .agentRegisterResponse)
            try await Agent.query(on: app.db).filter(\.$id == agent.id!)
                .set(\.$administrativelyOffline, to: true).set(\.$status, to: .offline).update()
            client.send(try encodeRegister(agentName: agent.name))
            var response = try await client.nextEnvelope()
            while response.type == .desiredState { response = try await client.nextEnvelope() }
            #expect(response.type == .error)
            #expect(try await client.waitForClose(timeout: .seconds(5)) == .policyViolation)
        }
    }

    @Test("Remote force-offline closes its owner socket and refuses ordinary reconnect until resumed")
    func nonOwnerOfflineClosesSocket() async throws {
        let store = InMemoryCoordinationStore()
        try await withRunningApp(coordinationStore: store) { holder, port in
            self.enableSPIRE(on: holder)
            try await withTestApp { requester in
                requester.coordination = CoordinationService(store: store, logger: requester.logger)
                await holder.replicaBridge.start(delegate: holder.agentService)
                await requester.replicaBridge.start(delegate: requester.agentService)
                let builder = TestDataBuilder(db: holder.db)
                let org = try await builder.createOrganization(name: "Offline Org")
                let agent = try await builder.createAgent(
                    named: "offline-node", status: .online,
                    organizationScope: .organization(try org.requireID()))
                let client = try await AgentTestClient.connect(
                    app: holder, port: port, name: agent.name,
                    headers: self.xfccHeaders(agentName: agent.name))
                client.send(try encodeRegister(agentName: agent.name))
                #expect(try await client.nextEnvelope().type == .agentRegisterResponse)
                try await Agent.query(on: holder.db).filter(\.$id == agent.id!)
                    .set(\.$administrativelyOffline, to: true).set(\.$status, to: .offline).update()
                #expect(await requester.agentService.forceUnregisterAgent(agent.identity) == .confirmed)
                #expect(try await client.waitForClose() == .policyViolation)
                let reconnect = try await AgentTestClient.connect(
                    app: holder, port: port, name: agent.name,
                    headers: self.xfccHeaders(agentName: agent.name))
                #expect(try await reconnect.waitForClose() == .unacceptableData)
                let persisted = try #require(try await Agent.find(agent.id, on: holder.db))
                #expect(persisted.status == .offline)
                #expect(persisted.administrativelyOffline)
                #expect(await holder.coordination.isAgentPresent(agentKey: agent.identity.key) == false)
            }
        }
    }

    @Test("A lost remote route cannot acknowledge revocation of a socket held by another replica")
    func unknownRemoteOwnerDoesNotAcknowledge() async throws {
        let store = InMemoryCoordinationStore()
        try await withRunningApp(coordinationStore: store) { holder, port in
            self.enableSPIRE(on: holder)
            try await withTestApp { requester in
                requester.coordination = CoordinationService(store: store, logger: requester.logger)
                await holder.replicaBridge.start(delegate: holder.agentService)
                await requester.replicaBridge.start(delegate: requester.agentService)
                let builder = TestDataBuilder(db: holder.db)
                let org = try await builder.createOrganization(name: "Lost Route Org")
                let agent = try await builder.createAgent(
                    named: "lost-remote-route", status: .online,
                    organizationScope: .organization(try org.requireID()))
                let client = try await AgentTestClient.connect(
                    app: holder, port: port, name: agent.name,
                    headers: self.xfccHeaders(agentName: agent.name))
                client.send(try encodeRegister(agentName: agent.name))
                #expect(try await client.nextEnvelope().type == .agentRegisterResponse)
                #expect(await requester.coordination.agentRoute(agentKey: agent.identity.key) == holder.replicaID)
                try await Agent.query(on: holder.db).filter(\.$id == agent.id!)
                    .set(\.$administrativelyOffline, to: true).set(\.$status, to: .offline).update()
                await requester.coordination.clearAgentRoute(agentKey: agent.identity.key, replicaId: holder.replicaID)
                #expect(await requester.coordination.agentRoute(agentKey: agent.identity.key) == nil)
                #expect(await requester.agentService.forceUnregisterAgent(agent.identity) == .unconfirmed)
                #expect(holder.websocketManager.getConnection(agentKey: agent.identity.key) != nil)
                #expect(try await Agent.find(agent.id, on: holder.db)?.administrativelyOffline == true)
                #expect(await requester.coordination.isAgentPresent(agentKey: agent.identity.key) == false)
                try await client.close()
            }
        }
    }

    @Test("A local socket is revoked and acknowledged even when its coordination route is absent")
    func unknownRouteWithLocalSocketIsAcknowledged() async throws {
        try await withRunningApp { app, port in
            self.enableSPIRE(on: app)
            let builder = TestDataBuilder(db: app.db)
            let org = try await builder.createOrganization(name: "Local Lost Route Org")
            let agent = try await builder.createAgent(
                named: "lost-local-route", status: .online,
                organizationScope: .organization(try org.requireID()))
            let client = try await AgentTestClient.connect(
                app: app, port: port, name: agent.name, headers: self.xfccHeaders(agentName: agent.name))
            client.send(try encodeRegister(agentName: agent.name))
            #expect(try await client.nextEnvelope().type == .agentRegisterResponse)
            try await Agent.query(on: app.db).filter(\.$id == agent.id!)
                .set(\.$administrativelyOffline, to: true).set(\.$status, to: .offline).update()
            await app.coordination.clearAgentRoute(agentKey: agent.identity.key, replicaId: app.replicaID)
            #expect(await app.coordination.agentRoute(agentKey: agent.identity.key) == nil)
            #expect(app.websocketManager.getConnection(agentKey: agent.identity.key) != nil)
            #expect(await app.agentService.forceUnregisterAgent(agent.identity) == .confirmed)
            #expect(try await client.waitForClose() == .policyViolation)
            #expect(app.websocketManager.getConnection(agentKey: agent.identity.key) == nil)
            #expect(await app.coordination.isAgentPresent(agentKey: agent.identity.key) == false)
        }
    }

    @Test("The forwarded leaf deadline closes the socket and a rotated SVID can reconnect")
    func leafExpiryAndRotatedReconnect() async throws {
        try await withRunningApp { app, port in
            self.enableSPIRE(on: app)
            let builder = TestDataBuilder(db: app.db)
            let org = try await builder.createOrganization(name: "Rotation Org")
            let agent = try await builder.createAgent(
                named: "rotating-node", organizationScope: .organization(try org.requireID()))
            // The test emulates Envoy's forwarded certificate. An elapsed
            // deadline avoids sleeps while exercising the real close timer.
            var expiredHeaders = self.xfccHeaders(agentName: agent.name)
            let expired = try forwardedCertificate(name: agent.name, expiresAt: Date().addingTimeInterval(-1))
            expiredHeaders.replaceOrAdd(name: "X-Forwarded-Client-Cert", value: expired)
            let old = try await AgentTestClient.connect(app: app, port: port, name: agent.name, headers: expiredHeaders)
            #expect(try await old.waitForClose() == .policyViolation)
            var freshHeaders = self.xfccHeaders(agentName: agent.name)
            freshHeaders.replaceOrAdd(
                name: "X-Forwarded-Client-Cert",
                value: try forwardedCertificate(name: agent.name, expiresAt: Date().addingTimeInterval(3600)))
            let fresh = try await AgentTestClient.connect(app: app, port: port, name: agent.name, headers: freshHeaders)
            fresh.send(try encodeRegister(agentName: agent.name))
            #expect(try await fresh.nextEnvelope().type == .agentRegisterResponse)
            #expect(try await Agent.find(agent.id, on: app.db)?.status == .online)
            try await fresh.close()
        }
    }

    // MARK: - (1) mTLS happy path: the enrollment supplies scope and site

    @Test("An mTLS-authenticated agent registers and inherits its enrollment's org scope and site")
    func mtlsRegistrationInheritsEnrollmentScopeAndSite() async throws {
        try await withRunningApp { app, port in
            self.enableSPIRE(on: app)

            let agentName = "mtls-agent"
            let org = try await self.makeOrg(app: app)
            let site = Site(name: "ws-dc", organizationScope: .organization(try org.requireID()))
            try await site.save(on: app.db)

            // An SVID authenticates the node's identity but carries neither the
            // owning org nor the site: both come from the enrollment an operator
            // created for this name, resolved inside `registerAgent`.
            let enrollment = AgentEnrollment(
                agentName: agentName,
                spiffeID: "spiffe://strato.local/agent/\(agentName)",
                bootstrapTokenHash: AgentEnrollment.hashBootstrapToken("enroll_v1_test"),
                expirationHours: 1,
                siteID: try site.requireID(),
                organizationScope: .organization(try org.requireID()))
            try await enrollment.save(on: app.db)

            let client = try await AgentTestClient.connect(
                app: app, port: port, name: agentName, headers: self.xfccHeaders(agentName: agentName))
            let registrationFrame = try encodeRegister(agentName: agentName)
            client.send(registrationFrame)

            let envelope = try await client.nextEnvelope()
            #expect(envelope.type == .agentRegisterResponse)

            let response = try envelope.decode(as: AgentRegisterResponseMessage.self)
            #expect(response.name == agentName)

            let agent = try #require(
                try await Agent.query(on: app.db).filter(\.$name == agentName).first())
            #expect(agent.$organization.id == org.id)
            #expect(agent.$site.id == site.id)

            // The scope record survives, while registration consumes the
            // bootstrap bearer by erasing its hash.
            let reloaded = try #require(try await AgentEnrollment.find(enrollment.id, on: app.db))
            #expect(reloaded.isUsed == true)
            #expect(reloaded.usedAt != nil)
            #expect(reloaded.bootstrapTokenHash == nil)

            try await client.close()
        }
    }

    // MARK: - (2) Frames arriving during authentication are buffered, not dropped

    @Test("A register frame sent immediately after upgrade is buffered through auth and still processed")
    func registerFrameSentImmediatelyAfterUpgradeIsProcessed() async throws {
        try await withRunningApp { app, port in
            self.enableSPIRE(on: app)

            let agentName = "agent-buffered"
            let org = try await self.makeOrg(app: app)
            let site = Site(
                name: "ws-buffered-dc",
                organizationScope: .organization(try org.requireID()))
            try await site.save(on: app.db)
            let enrollment = AgentEnrollment(
                agentName: agentName,
                spiffeID: "spiffe://strato.local/agent/\(agentName)",
                expirationHours: 1,
                siteID: try site.requireID(),
                organizationScope: .organization(try org.requireID()))
            try await enrollment.save(on: app.db)

            // Send the register frame from inside the upgrade callback — the
            // earliest possible moment, while the server's SPIFFE identity
            // validation is still in flight. Without the controller's pre-auth
            // frame buffer this frame would race ahead of `state.agentName` being
            // set and be dropped, and registration would never complete.
            let registrationFrame = try encodeRegister(agentName: agentName)
            let client = try await AgentTestClient.connect(
                app: app, port: port, name: agentName, headers: self.xfccHeaders(agentName: agentName),
                sendOnUpgrade: registrationFrame)

            let envelope = try await client.nextEnvelope()
            #expect(envelope.type == .agentRegisterResponse)

            let response = try envelope.decode(as: AgentRegisterResponseMessage.self)
            #expect(response.name == agentName)

            try await client.close()
        }
    }

    @Test("Registration refuses older and future wire contracts before state exchange")
    func registrationRefusesSkewedProtocolVersions() async throws {
        try await withRunningApp { app, port in
            self.enableSPIRE(on: app)

            let org = try await self.makeOrg(app: app)
            for (agentName, version) in [
                ("agent-legacy", Int(AgentProtocolCompatibility.major) - 1),
                ("agent-future", Int(AgentProtocolCompatibility.major) + 1),
            ] {
                let enrollment = AgentEnrollment(
                    agentName: agentName,
                    spiffeID: "spiffe://strato.local/agent/\(agentName)",
                    expirationHours: 1,
                    organizationScope: .organization(try org.requireID()))
                try await enrollment.save(on: app.db)

                let client = try await AgentTestClient.connect(
                    app: app, port: port, name: agentName,
                    headers: self.xfccHeaders(agentName: agentName))
                let registration = try encodeRegister(agentName: agentName, protocolVersion: version)
                client.send(registration)

                let envelope = try await client.nextEnvelope()
                #expect(envelope.type == .error)

                let error = try envelope.decode(as: ErrorMessage.self)
                #expect(error.code == ErrorMessage.ErrorCode.unsupportedProtocolVersion)
                #expect(error.error.contains("protocol major"))

                try await client.close()
            }

            #expect(try await Agent.query(on: app.db).count() == 0)
        }
    }

    @Test("Registration refuses a missing wire version explicitly")
    func registrationRefusesMissingProtocolVersion() async throws {
        try await withRunningApp { app, port in
            self.enableSPIRE(on: app)
            let agentName = "agent-missing-version"
            let org = try await self.makeOrg(app: app)
            let enrollment = AgentEnrollment(
                agentName: agentName,
                spiffeID: "spiffe://strato.local/agent/\(agentName)",
                expirationHours: 1,
                organizationScope: .organization(try org.requireID()))
            try await enrollment.save(on: app.db)

            let client = try await AgentTestClient.connect(
                app: app, port: port, name: agentName,
                headers: self.xfccHeaders(agentName: agentName))
            client.send(try encodeRegisterOmittingProtocolVersion(agentName: agentName))

            let envelope = try await client.nextEnvelope()
            let error = try envelope.decode(as: ErrorMessage.self)
            #expect(envelope.type == .error)
            #expect(error.code == ErrorMessage.ErrorCode.unsupportedProtocolVersion)
            #expect(error.error.contains("protocol major"))
            #expect(try await Agent.query(on: app.db).count() == 0)

            try await client.close()
        }
    }

    // MARK: - (3) A replacement socket tears down state owned by its predecessor

    @Test("Replacing an agent socket tears down its guest exec sessions")
    func replacementSocketClosesGuestExecSessions() async throws {
        try await withRunningApp { app, port in
            self.enableSPIRE(on: app)

            let agentName = "agent-reconnect"
            let org = try await self.makeOrg(app: app)
            let site = Site(
                name: "ws-reconnect-dc",
                organizationScope: .organization(try org.requireID()))
            try await site.save(on: app.db)
            let enrollment = AgentEnrollment(
                agentName: agentName,
                spiffeID: "spiffe://strato.local/agent/\(agentName)",
                expirationHours: 1,
                siteID: try site.requireID(),
                organizationScope: .organization(try org.requireID()))
            try await enrollment.save(on: app.db)

            let first = try await AgentTestClient.connect(
                app: app, port: port, name: agentName,
                headers: self.xfccHeaders(agentName: agentName))
            first.send(try encodeRegister(agentName: agentName))
            #expect(try await first.nextEnvelope().type == .agentRegisterResponse)

            let manager = app.guestExecSessionManager
            let resourceId = UUID().uuidString
            let userId = UUID()
            let attached = manager.createPendingSession(
                resourceKind: .virtualMachine,
                resourceId: resourceId,
                agentKey: agentKey(agentName),
                ownerID: userId,
                command: ["/bin/sh"],
                env: nil,
                workingDir: nil,
                tty: true,
                rows: 24,
                cols: 80
            )
            _ = try manager.attachSession(
                sessionId: attached.sessionId,
                resourceKind: attached.resourceKind,
                resourceId: attached.resourceId,
                ownerID: attached.ownerID,
                websocket: nil
            )
            let pending = manager.createPendingSession(
                resourceKind: .virtualMachine,
                resourceId: resourceId,
                agentKey: agentKey(agentName),
                ownerID: userId,
                command: ["/bin/true"],
                env: nil,
                workingDir: nil,
                tty: false,
                rows: nil,
                cols: nil
            )

            let replacement = try await AgentTestClient.connect(
                app: app, port: port, name: agentName,
                headers: self.xfccHeaders(agentName: agentName))
            replacement.send(try encodeRegister(agentName: agentName))
            #expect(try await replacement.nextEnvelope().type == .agentRegisterResponse)

            // The register response is routed only after setConnection and its
            // replacement cleanup complete, so these assertions do not poll.
            #expect(manager.getSession(sessionId: attached.sessionId) == nil)
            #expect(manager.hasPendingSession(sessionId: pending.sessionId) == false)

            try await first.close()
            try await replacement.close()
        }
    }

    // MARK: - (4) Refusals: no SPIRE configured, and no client certificate

    @Test("A control plane without SPIRE configured refuses the agent socket outright")
    func socketRefusedWhenSPIREUnconfigured() async throws {
        try await withRunningApp { app, port in
            // No `app.spireService`: mTLS is the only agent auth path, so nothing
            // the agent could present would ever authenticate here.
            #expect(app.spireService == nil)

            let agentName = "unconfigured-agent"
            let client = try await AgentTestClient.connect(
                app: app, port: port, name: agentName, headers: self.xfccHeaders(agentName: agentName))

            let envelope = try await client.nextEnvelope()
            #expect(envelope.type == .error)
            let error = try envelope.decode(as: ErrorMessage.self)
            let mentionsSPIRE = error.error.contains("SPIRE")
            #expect(mentionsSPIRE)

            let closeCode = try await client.waitForClose()
            #expect(closeCode == .policyViolation)

            // Nothing registered: the register frame never gets a chance to run.
            let agentCount = try await Agent.query(on: app.db).count()
            #expect(agentCount == 0)
        }
    }

    @Test("With SPIRE enabled, a connection presenting no client certificate is closed")
    func socketRefusedWithoutClientCertificate() async throws {
        try await withRunningApp { app, port in
            self.enableSPIRE(on: app)

            let agentName = "certless-agent"
            let org = try await self.makeOrg(app: app)
            let enrollment = AgentEnrollment(
                agentName: agentName,
                spiffeID: "spiffe://strato.local/agent/\(agentName)",
                expirationHours: 1,
                organizationScope: .organization(try org.requireID()))
            try await enrollment.save(on: app.db)

            // No XFCC header at all. With token auth gone there is nothing to
            // downgrade to, so this is fatal regardless of SPIRE_REQUIRE_CLIENT_CERT.
            let client = try await AgentTestClient.connect(
                app: app, port: port, name: agentName, headers: HTTPHeaders())

            let envelope = try await client.nextEnvelope()
            #expect(envelope.type == .error)

            let closeCode = try await client.waitForClose()
            #expect(closeCode == .unacceptableData)

            let agentCount = try await Agent.query(on: app.db).count()
            #expect(agentCount == 0)
        }
    }
}

// MARK: - Running-server harness

/// Configure and migrate a fresh test application, bind its HTTP server on an
/// ephemeral loopback port, and hand the bound port to the test. The server and
/// application are always torn down, even if the test body throws.
private func withRunningApp(
    coordinationStore: InMemoryCoordinationStore? = nil,
    _ test: (Application, Int) async throws -> Void
) async throws {
    try await withTestApp { app in
        if let coordinationStore {
            app.coordination = CoordinationService(store: coordinationStore, logger: app.logger)
        }
        try await app.server.start(address: .hostname("127.0.0.1", port: 0))
        do {
            guard let port = app.http.server.shared.localAddress?.port else {
                Issue.record("HTTP server did not report a bound port")
                await drainAndStopServer(app)
                return
            }
            try await test(app, port)
        } catch {
            await drainAndStopServer(app)
            throw error
        }
        await drainAndStopServer(app)
    }
}

/// Stop the bound server and wait for the controller's fire-and-forget teardown
/// work to finish touching the database before the outer `asyncShutdown()` tears
/// down the connection pool. The WS close handler marks the agent offline via a
/// detached task, and registration kicks off a desired-state sync — both run
/// after their request returns, so shutting the pool without waiting trips
/// AsyncKit's "ConnectionPool.shutdown() was not called before deinit" assertion.
private func drainAndStopServer(_ app: Application) async {
    await app.server.shutdown()
    // Bounded quiescence poll (mirrors the repo's other agent suites): wait until
    // no agent is left marked online, always running a few iterations so any
    // read-only teardown task on a never-registered agent also drains.
    for iteration in 0..<200 {
        try? await Task.sleep(for: .milliseconds(10))
        let agents = (try? await Agent.query(on: app.db).all()) ?? []
        let stillOnline = agents.contains { $0.status == .online }
        if !stillOnline && iteration >= 3 {
            break
        }
    }
}

// MARK: - WebSocket test client

/// A thin async wrapper around a WebSocketKit client connection to the agent
/// endpoint. Collects inbound frames (the control plane replies with binary
/// frames) and exposes them as decoded envelopes with a timeout.
private final class AgentTestClient: Sendable {
    private let ws: WebSocket
    private let frames: FrameCollector

    private init(ws: WebSocket, frames: FrameCollector) {
        self.ws = ws
        self.frames = frames
    }

    static func connect(
        app: Application,
        port: Int,
        name: String,
        headers: HTTPHeaders,
        sendOnUpgrade: Data? = nil
    ) async throws -> AgentTestClient {
        let frames = FrameCollector()

        let ws: WebSocket = try await withCheckedThrowingContinuation { continuation in
            // Resume from the upgrade callback — that is where the socket is
            // actually handed over and confirmed ready. The connect future can
            // complete before this callback runs, so it is used only to surface a
            // connection failure. A one-shot guard keeps resumption single even in
            // the (theoretical) event both fire.
            let resumed = NIOLockedValueBox(false)
            let future = WebSocket.connect(
                to: "ws://127.0.0.1:\(port)/agent/ws?name=\(name)",
                headers: headers,
                on: app.eventLoopGroup
            ) { ws in
                ws.onBinary { _, buffer in
                    let data = Data(buffer.readableBytesView)
                    Task { await frames.deliver(data) }
                }
                ws.onText { _, _ in
                    Issue.record("Agent server sent a text frame instead of binary Protobuf")
                }
                if let sendOnUpgrade {
                    ws.send(sendOnUpgrade)
                }
                let shouldResume = resumed.withLockedValue { done -> Bool in
                    guard !done else { return false }
                    done = true
                    return true
                }
                if shouldResume {
                    continuation.resume(returning: ws)
                }
            }
            future.whenFailure { error in
                let shouldResume = resumed.withLockedValue { done -> Bool in
                    guard !done else { return false }
                    done = true
                    return true
                }
                if shouldResume {
                    continuation.resume(throwing: error)
                }
            }
        }
        return AgentTestClient(ws: ws, frames: frames)
    }

    /// The agent workload protocol accepts binary Protobuf frames only.
    func send(_ data: Data) {
        ws.send(data)
    }

    func sendText(_ text: String) { ws.send(text) }

    /// Await the next inbound frame, decoded as a wire envelope, failing the test
    /// if none arrives within the timeout. The timeout is generous: CI runs the
    /// suite with `--parallel` on a cold runner, where event-loop scheduling can
    /// stall for many seconds while dozens of suites start up; on the happy path
    /// the wait returns immediately.
    func nextEnvelope(timeout: Duration = .seconds(30)) async throws -> MessageEnvelope {
        guard let data = try await withTimeout(timeout, { [frames] in await frames.next() }) else {
            throw TimeoutError()
        }
        return try WireProtocol.decodeEnvelope(data)
    }

    func expectNoEnvelope(for duration: Duration) async throws {
        do {
            let envelope = try await nextEnvelope(timeout: duration)
            Issue.record("Unexpected WebSocket frame while agent was clean: \(envelope.type)")
        } catch is TimeoutError {
            // Expected: no desired-state frame was pushed over the WebSocket.
        }
    }

    func close() async throws {
        try await ws.close().get()
    }

    /// Await the server closing the connection and report the close code it
    /// sent. Refusal paths are only fully observable here: the controller sends
    /// an error frame *and* closes with a code that tells the agent whether the
    /// rejection was about policy (never retry as-is) or its credentials.
    func waitForClose(timeout: Duration = .seconds(30)) async throws -> WebSocketErrorCode? {
        let closed: Void? = try await withTimeout(timeout) { [ws] in
            try? await ws.onClose.get()
        }
        guard closed != nil else { throw TimeoutError() }
        return ws.closeCode
    }
}

/// Serializes inbound WebSocket frames (delivered on NIO event loops) into an
/// async queue a single consumer can await.
///
/// The wait is cancellation-aware and resumes with nil on cancellation. This
/// is load-bearing for `withTimeout`: `withThrowingTaskGroup` waits for its
/// cancelled children before returning, so a wait that ignored cancellation
/// would turn every real timeout into a suite-wide hang instead of a
/// `TimeoutError`.
private actor FrameCollector {
    private var buffered: [Data] = []
    private var waiter: (id: UInt64, continuation: CheckedContinuation<Data?, Never>)?
    private var nextWaiterID: UInt64 = 0

    func deliver(_ data: Data) {
        if let waiter {
            self.waiter = nil
            waiter.continuation.resume(returning: data)
        } else {
            buffered.append(data)
        }
    }

    func next() async -> Data? {
        if !buffered.isEmpty {
            return buffered.removeFirst()
        }
        let id = nextWaiterID
        nextWaiterID += 1
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                // Cancellation that lands before the waiter is armed is caught
                // here; cancellation after runs cancelWaiter, which resumes it.
                if Task.isCancelled {
                    continuation.resume(returning: nil)
                } else {
                    waiter = (id, continuation)
                }
            }
        } onCancel: {
            Task { await self.cancelWaiter(id: id) }
        }
    }

    private func cancelWaiter(id: UInt64) {
        guard let waiter, waiter.id == id else { return }
        self.waiter = nil
        waiter.continuation.resume(returning: nil)
    }
}

private struct TimeoutError: Error {}

private actor SlowRegistryClient: RegistryClientProtocol {
    private let delay: Duration
    private(set) var resolveCallCount = 0

    init(delay: Duration) {
        self.delay = delay
    }

    func resolveDigest(
        for ref: OCIImageReference, credential: RegistryBasicCredential?
    ) async throws -> String? {
        resolveCallCount += 1
        try await Task.sleep(for: delay)
        return nil
    }

    func mintPullToken(
        for ref: OCIImageReference, credential: RegistryBasicCredential?
    ) async throws -> RegistryPullToken? {
        nil
    }
}

/// Race an async operation against a deadline, throwing `TimeoutError` if the
/// operation does not finish first. Keeps a hung handshake from stalling the
/// whole suite.
private func withTimeout<T: Sendable>(
    _ timeout: Duration,
    _ operation: @escaping @Sendable () async -> T
) async throws -> T {
    try await withThrowingTaskGroup(of: T.self) { group in
        group.addTask { await operation() }
        group.addTask {
            try await Task.sleep(for: timeout)
            throw TimeoutError()
        }
        guard let result = try await group.next() else { throw TimeoutError() }
        group.cancelAll()
        return result
    }
}

/// Encode registration as a binary Protobuf WebSocket frame.
private func encodeRegister(
    agentName: String,
    protocolVersion: Int = Int(AgentProtocolCompatibility.major)
) throws -> Data {
    var offer = AgentProtocolCompatibility.localOffer
    offer.major = UInt32(protocolVersion)
    let message = AgentRegisterMessage(
        agentId: agentName,
        hostname: "test-host",
        version: "1.0.0",
        resources: AgentResources(
            totalCPU: 4,
            availableCPU: 4,
            totalMemory: Int64(8 * 1024 * 1024 * 1024),
            availableMemory: Int64(8 * 1024 * 1024 * 1024),
            totalDisk: Int64(100 * 1024 * 1024 * 1024),
            availableDisk: Int64(100 * 1024 * 1024 * 1024)
        ),
        protocolOffer: offer
    )
    return try WireProtocol.encodeEnvelope(message)
}

private func encodeRegisterOmittingProtocolVersion(agentName: String) throws -> Data {
    let encoded = try encodeRegister(agentName: agentName)
    var envelope = try Strato_Agent_V1_AgentEnvelope(serializedBytes: encoded)
    envelope.agentRegisterMessage.protocolOffer.clearMajor()
    // Deliberately bypass the production encoder to exercise malformed peers.
    return try envelope.serializedData()
}

/// Public test certificate only; no infrastructure credential is used.
private func forwardedCertificate(name: String, expiresAt: Date) throws -> String {
    let key = Certificate.PrivateKey(P256.Signing.PrivateKey())
    let subject = try DistinguishedName { CommonName("test-agent") }
    let uri = "spiffe://strato.local/agent/\(name)"
    let certificate = try Certificate(
        version: .v3, serialNumber: .init(), publicKey: key.publicKey,
        notValidBefore: Date().addingTimeInterval(-60), notValidAfter: expiresAt,
        issuer: subject, subject: subject, signatureAlgorithm: .ecdsaWithSHA256,
        extensions: try Certificate.Extensions { SubjectAlternativeNames([.uniformResourceIdentifier(uri)]) },
        issuerPrivateKey: key)
    let pem = try certificate.serializeAsPEM().pemString
    let encoded = try #require(pem.addingPercentEncoding(withAllowedCharacters: .alphanumerics))
    return "URI=\(uri);Cert=\(encoded)"
}
