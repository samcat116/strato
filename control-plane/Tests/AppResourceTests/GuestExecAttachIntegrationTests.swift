import Fluent
import Foundation
import NIOConcurrencyHelpers
import NIOCore
import StratoShared
import Testing
import Vapor

import AppTestSupport
@testable import App

/// End-to-end tests for the VM and sandbox guest-exec WebSocket routes: a real Vapor
/// server on an ephemeral port, a genuine agent WebSocket registered through
/// the production handshake, and a genuine browser WebSocket attaching to a
/// minted exec session. Regression test for the control-plane crash where
/// attaching killed the process before the agent ever received
/// `guest_exec_start` — none of this path is reachable through Vapor's
/// in-memory `test()` harness, which never performs a WebSocket upgrade.
@Suite("Guest Exec Attach Integration", .serialized, .postgresFixture)
struct GuestExecAttachIntegrationTests {

    enum ExecEnd: CaseIterable, Sendable { case exit, operatorTermination }

    enum VMAttachRejection: CaseIterable, Sendable {
        case invalidResourceID
        case sessionNotFound
        case sessionExpired
        case sessionMismatch
        case alreadyAttached

        var status: Int {
            switch self {
            case .invalidResourceID: 400
            case .sessionNotFound: 404
            case .sessionExpired: 410
            case .sessionMismatch: 403
            case .alreadyAttached: 409
            }
        }
    }

    @Test("VM attach authentication and authorization refusals stay in api.request")
    func vmAttachRefusalsAreGenericallyAudited() async throws {
        try await withRunningExecApp { app, port in
            let builder = TestDataBuilder(db: app.db)
            let organization = try await builder.createOrganization(name: "Exec Refusal Org")
            let project = try await builder.createProject(
                name: "Exec Refusal Project", description: "p", organization: organization)
            let vm = try await builder.createVM(name: "exec-refusal-vm", project: project)

            let viewer = try await builder.createUser(
                username: "exec-refusal-viewer",
                email: "exec-refusal-viewer@example.com")
            try await builder.addUserToOrganization(
                user: viewer, organization: organization, role: "viewer")
            viewer.currentOrganizationId = try organization.requireID()
            try await viewer.save(on: app.db)
            let viewerAPIKey = try await viewer.generateAPIKey(on: app.db)

            let vmID = try vm.requireID()
            let path =
                "/api/vms/\(vmID.uuidString.lowercased())/exec/\(UUID().uuidString)/attach"
            let url = "ws://127.0.0.1:\(port)\(path)"

            do {
                _ = try await ExecWSClient.connect(
                    url: url,
                    headers: HTTPHeaders(),
                    on: app.eventLoopGroup)
                Issue.record("Expected the unauthenticated WebSocket handshake to fail")
            } catch {
                // Global authorization rejects the missing principal before
                // the upgrade. The persisted generic fact below proves the
                // externally visible status without coupling to WebSocketKit's
                // private handshake-error type.
            }

            var viewerHeaders = HTTPHeaders()
            viewerHeaders.bearerAuthorization = .init(token: viewerAPIKey)
            do {
                _ = try await ExecWSClient.connect(
                    url: url,
                    headers: viewerHeaders,
                    on: app.eventLoopGroup)
                Issue.record("Expected the unauthorized WebSocket handshake to fail")
            } catch {
                // The global IAM gate rejects this viewer with HTTP 403. If a
                // future route shape defers the same decision until after the
                // upgrade, validateExecAccess uses the same forced recorder.
            }

            await app.audit.flush()
            let refusals = try await AuditEvent.query(on: app.db)
                .filter(\.$eventType == "api.request")
                .filter(\.$path == path)
                .sort(\.$createdAt)
                .all()
            #expect(refusals.count == 2)
            let authenticationRefusal = try #require(refusals.first { $0.status == 401 })
            #expect(authenticationRefusal.userID == nil)
            let authorizationRefusal = try #require(refusals.first { $0.status == 403 })
            #expect(authorizationRefusal.userID == viewer.id)
            for refusal in refusals {
                #expect(refusal.method == "GET")
                #expect(refusal.resourceType == "vms")
                #expect(refusal.resourceID == vmID.uuidString)
                #expect(refusal.action == "read")
            }
            #expect(
                try await AuditEvent.query(on: app.db)
                    .filter(\.$eventType == "vm.exec.requested")
                    .count() == 0)
        }
    }

    @Test(
        "VM attach session rejections append one precise generic refusal",
        arguments: VMAttachRejection.allCases)
    func vmAttachSessionRejectionsArePreciselyAudited(
        rejection: VMAttachRejection
    ) async throws {
        try await withRunningExecApp(includeAuditReads: true) { app, port in
            let builder = TestDataBuilder(db: app.db)
            let organization = try await builder.createOrganization(name: "Attach Status Org")
            let project = try await builder.createProject(
                name: "Attach Status Project", description: "p", organization: organization)
            let vm = try await builder.createVM(name: "attach-status-vm", project: project)
            let user = try await builder.createUser(
                username: "attach-status-admin",
                email: "attach-status-admin@example.com",
                isSystemAdmin: true)
            let apiKey = try await user.generateAPIKey(on: app.db)

            let vmID = try vm.requireID()
            let sessionID = UUID().uuidString
            let userID = try user.requireID()
            let manager = app.guestExecSessionManager

            switch rejection {
            case .invalidResourceID, .sessionNotFound:
                break
            case .sessionExpired:
                _ = manager.createPendingSession(
                    sessionId: sessionID,
                    resourceKind: .virtualMachine,
                    resourceId: vmID.uuidString,
                    agentKey: "spiffe://strato.local/agent/attach-status",
                    ownerID: userID,
                    command: ["/usr/bin/id"],
                    env: nil,
                    workingDir: nil,
                    tty: false,
                    rows: nil,
                    cols: nil,
                    now: Date().addingTimeInterval(
                        -(GuestExecSessionManager.pendingSessionTTL + 1)))
            case .sessionMismatch:
                _ = manager.createPendingSession(
                    sessionId: sessionID,
                    resourceKind: .virtualMachine,
                    resourceId: vmID.uuidString,
                    agentKey: "spiffe://strato.local/agent/attach-status",
                    ownerID: UUID(),
                    command: ["/usr/bin/id"],
                    env: nil,
                    workingDir: nil,
                    tty: false,
                    rows: nil,
                    cols: nil)
            case .alreadyAttached:
                let pending = manager.createPendingSession(
                    sessionId: sessionID,
                    resourceKind: .virtualMachine,
                    resourceId: vmID.uuidString,
                    agentKey: "spiffe://strato.local/agent/attach-status",
                    ownerID: userID,
                    command: ["/usr/bin/id"],
                    env: nil,
                    workingDir: nil,
                    tty: false,
                    rows: nil,
                    cols: nil)
                _ = try manager.attachSession(
                    sessionId: sessionID,
                    resourceKind: .virtualMachine,
                    resourceId: vmID.uuidString,
                    ownerID: pending.ownerID,
                    websocket: nil)
            }

            let resourceID =
                rejection == .invalidResourceID ? "not-a-uuid" : vmID.uuidString.lowercased()
            let path = "/api/vms/\(resourceID)/exec/\(sessionID)/attach"
            var headers = HTTPHeaders()
            headers.bearerAuthorization = .init(token: apiKey)

            if rejection == .invalidResourceID {
                do {
                    _ = try await ExecWSClient.connect(
                        url: "ws://127.0.0.1:\(port)\(path)",
                        headers: headers,
                        on: app.eventLoopGroup)
                    Issue.record("Expected the invalid VM ID handshake to fail")
                } catch {
                    // Authorization rejects the malformed resource before the
                    // upgrade; the generic fact below carries the HTTP 400.
                }
            } else {
                let browser = try await ExecWSClient.connect(
                    url: "ws://127.0.0.1:\(port)\(path)",
                    headers: headers,
                    on: app.eventLoopGroup)
                let frame = try await browser.nextControlFrame()
                #expect(frame.type == "error")
                try await browser.waitForClose()
            }

            await app.audit.flush()
            let facts = try await AuditEvent.query(on: app.db)
                .filter(\.$eventType == "api.request")
                .filter(\.$path == path)
                .all()
            #expect(facts.count == 1)
            let refusals = facts.filter { $0.status == rejection.status }
            #expect(refusals.count == 1)
            let refusal = try #require(refusals.first)
            #expect(refusal.method == "GET")
            #expect(refusal.resourceType == "vms")
            #expect(
                refusal.resourceID
                    == (rejection == .invalidResourceID ? resourceID : vmID.uuidString))
            #expect(refusal.action == "read")
            #expect(refusal.metadata == nil)
            #expect(
                try await AuditEvent.query(on: app.db)
                    .filter(\.$eventType == "vm.exec.requested")
                    .count() == 0)
        }
    }

    @Test(
        "VM and sandbox routes preserve raw framing and support multiplexed framing",
        arguments: [GuestResourceKind.sandbox, GuestResourceKind.virtualMachine].flatMap { resource in
            ExecTestOutputMode.allCases.flatMap { output in
                ExecEnd.allCases.map { (resource, output, $0) }
            }
        })
    func attachRelaysExecStartAndFrames(
        resourceKind: GuestResourceKind,
        outputMode: ExecTestOutputMode,
        end: ExecEnd
    ) async throws {
        try await withRunningExecApp { app, port in
            // A real agent socket, registered through the production handshake:
            // SPIFFE/mTLS, the only way an agent authenticates. SPIRE is enabled
            // without a trust bundle, so the XFCC `URI=` alone establishes
            // identity (as it does behind an Envoy that verified the cert), and
            // the enrollment row supplies the org scope a new agent needs.
            let agentName = "exec-attach-agent"
            app.spireService = SPIREService(
                config: SPIREServiceConfig(enabled: true, trustDomain: "strato.local"),
                logger: app.logger,
                httpClient: app.client)

            let org = Organization(name: "Exec WS Org", description: "org for exec attach test")
            try await org.save(on: app.db)
            let site = Site(
                name: "exec-ws-site",
                organizationScope: .organization(try org.requireID()))
            try await site.save(on: app.db)
            let enrollment = AgentEnrollment(
                agentName: agentName,
                spiffeID: "spiffe://strato.local/agent/\(agentName)",
                expirationHours: 1,
                siteID: try site.requireID(),
                organizationScope: .organization(try org.requireID()))
            try await enrollment.save(on: app.db)

            var agentHeaders = HTTPHeaders()
            agentHeaders.add(
                name: "X-Forwarded-Client-Cert",
                value: "URI=spiffe://strato.local/agent/\(agentName)")
            let agent = try await ExecWSClient.connect(
                url: "ws://127.0.0.1:\(port)/agent/ws?name=\(agentName)",
                headers: agentHeaders,
                on: app.eventLoopGroup)
            agent.send(binary: try encodeGuestExecAgentRegister(agentName: agentName))
            let registered = try await agent.nextEnvelope()
            #expect(registered.type == .agentRegisterResponse)

            // A user whose API key authenticates the browser socket. System
            // admin, so attach authorization flows through the
            // platform-system-admin policy without bindings.
            let builder = TestDataBuilder(db: app.db)
            let user = try await builder.createUser(
                username: "execattach",
                email: "execattach@example.com",
                displayName: "Exec Attach",
                isSystemAdmin: true
            )
            let apiKey = try await user.generateAPIKey(on: app.db)

            // A real resource in a real project: an id with no row behind it is
            // a truncated IAM chain and is denied outright, admins included.
            let project = try await builder.createProject(
                name: "Exec WS Project", description: "p", organization: org)
            let registeredAgent = try #require(
                try await Agent.query(on: app.db).filter(\.$name == agentName).first())

            let collection: String
            let resourceId: String
            switch resourceKind {
            case .unspecified, .UNRECOGNIZED:
                Issue.record("Unexpected workload kind in exec test fixture")
                return
            case .sandbox:
                let sandbox = try await builder.createSandbox(name: "exec-ws-sb", project: project)
                sandbox.hypervisorId = try registeredAgent.requireID().uuidString
                sandbox.setStatus(.running)
                sandbox.desiredStatus = .running
                // A fork, so its own variables must travel with the command.
                sandbox.restoredFromSnapshotId = UUID()
                sandbox.env = ["FORK_TASK": "a", "STR84_SECRET": "replaced by the request"]
                try await sandbox.save(on: app.db)
                collection = "sandboxes"
                resourceId = try sandbox.requireID().uuidString
            case .virtualMachine:
                let vm = try await builder.createVM(name: "exec-ws-vm", project: project)
                vm.hypervisorId = try registeredAgent.requireID().uuidString
                vm.guestAgentEnabled = true
                vm.setStatus(.running)
                try await vm.save(on: app.db)
                collection = "vms"
                resourceId = try vm.requireID().uuidString
            }

            // Exercise the public POST route rather than seeding the manager:
            // both resource kinds must mint the same single-use session shape.
            let environmentSentinel = "STR84_ENVIRONMENT_MUST_NOT_REACH_AUDIT"
            let workingDirectorySentinel = "/STR84/WORKING-DIRECTORY-MUST-NOT-REACH-AUDIT"
            let mintResponse = try await app.client.post(
                URI(string: "http://127.0.0.1:\(port)/api/\(collection)/\(resourceId)/exec")
            ) { req in
                req.headers.bearerAuthorization = .init(token: apiKey)
                try req.content.encode(
                    ExecMintRequest(
                        command: ["/bin/echo", "hello"],
                        env: ["STR84_SECRET": environmentSentinel],
                        workingDir: workingDirectorySentinel,
                        tty: true, rows: 24, cols: 80,
                        // Omission is deliberate: it proves the existing
                        // browser request remains raw without opting in.
                        outputMode: outputMode == .raw ? nil : outputMode.rawValue))
            }
            #expect(mintResponse.status == .created)
            let session = try mintResponse.content.decode(ExecMintResponse.self)
            #expect(
                session.websocketPath
                    == "/api/\(collection)/\(resourceId)/exec/\(session.sessionId)/attach")
            #expect(session.outputMode == outputMode.rawValue)

            await app.audit.flush()
            let requested = try await AuditEvent.query(on: app.db)
                .filter(\.$eventType == "vm.exec.requested")
                .all()
            switch resourceKind {
            case .unspecified, .UNRECOGNIZED:
                Issue.record("Unexpected workload kind in exec test fixture")
                return
            case .sandbox:
                #expect(requested.isEmpty)
            case .virtualMachine:
                #expect(requested.count == 1)
                let event = try #require(requested.first)
                let metadata = try #require(event.metadata)
                #expect(event.resourceType == "vms")
                #expect(event.resourceID == resourceId)
                #expect(metadata["correlationID"] == session.sessionId)
                #expect(metadata["argv"] == #"["/bin/echo","hello"]"#)
                #expect(metadata["outcome"] == "accepted")
                #expect(metadata["phase"] == "requested")
                for prohibitedKey in [
                    "env", "environment", "workingDir", "stdin", "stdout", "stderr", "output",
                    "terminalFrames",
                ] {
                    #expect(metadata[prohibitedKey] == nil)
                }
                let persistedMetadata = try JSONEncoder().encode(metadata)
                let persistedText = String(decoding: persistedMetadata, as: UTF8.self)
                #expect(!persistedText.contains(environmentSentinel))
                #expect(!persistedText.contains(workingDirectorySentinel))
            }

            // WebSocket authentication is checked before the single-use
            // token is consumed, so a rejected attach cannot burn a valid
            // session minted by the user.
            do {
                _ = try await ExecWSClient.connect(
                    url: "ws://127.0.0.1:\(port)\(session.websocketPath)",
                    headers: HTTPHeaders(),
                    on: app.eventLoopGroup)
                Issue.record("Expected the unauthenticated WebSocket handshake to fail")
            } catch {
                // Missing credentials are rejected with HTTP 401 before the
                // WebSocket upgrade; the pending session must remain usable.
            }
            #expect(app.guestExecSessionManager.hasPendingSession(sessionId: session.sessionId))

            var browserHeaders = HTTPHeaders()
            browserHeaders.bearerAuthorization = .init(token: apiKey)

            // A replica at its interactive ceiling refuses the attach with
            // "try again later" before consuming anything: the pending
            // session and, for a sandbox, its one-shot activity lease both
            // survive, so the retry below succeeds (STR-330).
            let standardAdmission = app.interactiveSessionAdmission
            app.interactiveSessionAdmission = InteractiveSessionAdmission(
                limits: InteractiveOutputLimits(
                    sessionBytes: 1024, sessionFrames: 8, replicaBytes: 4096, replicaSessions: 0),
                logger: app.logger)
            let refused = try await ExecWSClient.connect(
                url: "ws://127.0.0.1:\(port)\(session.websocketPath)",
                headers: browserHeaders,
                on: app.eventLoopGroup)
            #expect(try await refused.nextControlFrame().type == "error")
            try await refused.waitForClose()
            #expect(app.guestExecSessionManager.hasPendingSession(sessionId: session.sessionId))
            app.interactiveSessionAdmission = standardAdmission

            // The browser attaches over a real WebSocket upgrade.
            let browser = try await ExecWSClient.connect(
                url: "ws://127.0.0.1:\(port)\(session.websocketPath)",
                headers: browserHeaders,
                on: app.eventLoopGroup)

            // The agent must receive the exec start (skipping any periodic
            // desired-state syncs that share the socket).
            let start: GuestExecStartMessage = try await {
                while true {
                    let envelope = try await agent.nextEnvelope()
                    if envelope.type == .desiredState { continue }
                    #expect(envelope.type == .guestExecStart)
                    return try envelope.decode(as: GuestExecStartMessage.self)
                }
            }()
            #expect(start.sessionID == session.sessionId)
            #expect(start.resourceKind == resourceKind)
            #expect(start.resourceID == resourceId)
            #expect(start.command.values == ["/bin/echo", "hello"])
            var expectedEnvironment = ["STR84_SECRET": environmentSentinel]
            if resourceKind == .sandbox { expectedEnvironment["FORK_TASK"] = "a" }
            #expect(start.env.values == expectedEnvironment)
            #expect(start.workingDir == workingDirectorySentinel)
            #expect(start.tty == true)
            #expect(start.rows == 24)
            #expect(start.cols == 80)

            if resourceKind == .virtualMachine {
                await app.audit.flush()
                let attachSuccesses = try await AuditEvent.query(on: app.db)
                    .filter(\.$eventType == "api.request")
                    .filter(\.$path == session.websocketPath)
                    .filter(\.$status == Int(HTTPResponseStatus.switchingProtocols.code))
                    .all()
                #expect(attachSuccesses.count == 1)
                let attachSuccess = try #require(attachSuccesses.first)
                #expect(attachSuccess.resourceType == "vms")
                #expect(attachSuccess.resourceID == resourceId)
                #expect(attachSuccess.adminBypass == true)
                #expect(attachSuccess.metadata == nil)
            }

            // The first maintenance tick must see an attached database lease,
            // even before the agent has reported that the process started.
            if resourceKind == .virtualMachine {
                await app.guestExecSessionManager.maintainSessions()
            }

            // Agent reports the spawn; the browser sees the ready frame.
            agent.send(
                binary: try encodeEnvelope(
                    GuestExecStartedMessage(sessionId: session.sessionId)))
            let ready = try await browser.nextControlFrame()
            #expect(ready.type == "ready")
            await app.audit.flush()
            let startedEvents = try await AuditEvent.query(on: app.db)
                .filter(\.$eventType == "vm.exec.started")
                .all()
            switch resourceKind {
            case .unspecified, .UNRECOGNIZED:
                Issue.record("Unexpected workload kind in exec test fixture")
                return
            case .sandbox:
                #expect(startedEvents.isEmpty)
            case .virtualMachine:
                #expect(startedEvents.count == 1)
                #expect(startedEvents.first?.resourceID == resourceId)
                #expect(startedEvents.first?.metadata?["correlationID"] == session.sessionId)
                #expect(startedEvents.first?.metadata?["outcome"] == "started")
            }

            // A session token is single-use even while the first attachment
            // remains active.
            let duplicate = try await ExecWSClient.connect(
                url: "ws://127.0.0.1:\(port)\(session.websocketPath)",
                headers: browserHeaders,
                on: app.eventLoopGroup)
            let duplicateError = try await duplicate.nextControlFrame()
            #expect(duplicateError.type == "error")
            try await duplicate.waitForClose()

            // Output bytes flow to the browser as a binary frame.
            agent.send(
                binary: try encodeEnvelope(
                    GuestExecOutputMessage(
                        sessionId: session.sessionId, stream: "stdout",
                        rawData: Data("hello\n".utf8))))
            let output = try await browser.nextFrame()
            #expect(
                output
                    == .binary(
                        outputMode.frame(streamTag: 0x01, payload: Data("hello\n".utf8))))
            agent.send(
                binary: try encodeEnvelope(
                    GuestExecOutputMessage(
                        sessionId: session.sessionId, stream: "stderr",
                        rawData: Data("warning\n".utf8))))
            let errorOutput = try await browser.nextFrame()
            #expect(
                errorOutput
                    == .binary(
                        outputMode.frame(streamTag: 0x02, payload: Data("warning\n".utf8))))

            // Unknown text controls are ignored; the following valid resize
            // is the only agent-bound event produced by this pair of frames.
            browser.send(text: #"{"type":"future-control","value":1}"#)
            browser.send(text: #"{"type":"resize","cols":120,"rows":40}"#)
            let resizeEnvelope = try await agent.nextEnvelope(skipping: [.desiredState])
            #expect(resizeEnvelope.type == .guestExecResize)
            let resize = try resizeEnvelope.decode(as: GuestExecResizeMessage.self)
            #expect(resize.sessionID == session.sessionId)
            #expect(resize.cols == 120)
            #expect(resize.rows == 40)

            // Browser stdin flows to the agent as guest_exec_input.
            browser.send(binary: Data("ls\n".utf8))
            let inputEnvelope = try await agent.nextEnvelope(skipping: [.desiredState])
            #expect(inputEnvelope.type == .guestExecInput)
            let input = try inputEnvelope.decode(as: GuestExecInputMessage.self)
            #expect(input.sessionID == session.sessionId)
            #expect(input.rawData == Data("ls\n".utf8))
            #expect(input.eof == false)

            // Redirected stdin completion is an explicit control frame, not
            // an empty data frame.
            browser.send(text: #"{"type":"stdin_eof"}"#)
            let eofEnvelope = try await agent.nextEnvelope(skipping: [.desiredState])
            #expect(eofEnvelope.type == .guestExecInput)
            let eof = try eofEnvelope.decode(as: GuestExecInputMessage.self)
            #expect(eof.sessionID == session.sessionId)
            #expect(eof.rawData == nil)
            #expect(eof.eof == true)

            if resourceKind == .virtualMachine, end == .operatorTermination {
                let vmID = try #require(UUID(uuidString: resourceId))
                let live = try await VMExecSessionLimits.list(vmID: vmID, on: app.db)
                #expect(live.count == 1)
                #expect(live.first?.userId == user.id)
                let terminateURL = URI(
                    string:
                        "http://127.0.0.1:\(port)/api/vms/\(resourceId)/exec-sessions/\(session.sessionId)/terminate")
                for _ in 0..<2 {
                    let response = try await app.client.post(terminateURL) { req in
                        req.headers.bearerAuthorization = .init(token: apiKey)
                    }
                    #expect(response.status == .accepted)
                }
                await app.guestExecSessionManager.maintainSessions()
                let closed = try await agent.nextEnvelope(skipping: [.desiredState])
                #expect(closed.type == .guestExecClose)
                #expect(try closed.decode(as: GuestExecCloseMessage.self).sessionID == session.sessionId)
                #expect(try await browser.nextControlFrame().type == "error")
                try await browser.waitForClose()
                #expect(app.guestExecSessionManager.getSession(sessionId: session.sessionId) == nil)
                #expect(try await VMExecSessionLimits.list(vmID: vmID, on: app.db).isEmpty)
                // An agent terminal report after the operator claim is idempotent.
                try await app.guestExecSessionManager.agentExited(
                    session.sessionId, from: "spiffe://strato.local/agent/\(agentName)", exitCode: 0)
                await app.audit.flush()
                let ended = try await AuditEvent.query(on: app.db).filter(\.$eventType == "vm.exec.ended").all()
                #expect(ended.count == 1)
                #expect(ended.first?.metadata?["outcome"] == "terminated")
                try await agent.close()
                return
            }

            // Exit tears the session down and closes the browser socket.
            agent.send(
                binary: try encodeEnvelope(
                    GuestExecExitMessage(sessionId: session.sessionId, exitCode: 0)))
            let exit = try await browser.nextControlFrame()
            #expect(exit.type == "exit")
            #expect(exit.exitCode == 0)
            try await browser.waitForClose()
            #expect(app.guestExecSessionManager.getSession(sessionId: session.sessionId) == nil)
            await app.audit.flush()
            let endedEvents = try await AuditEvent.query(on: app.db)
                .filter(\.$eventType == "vm.exec.ended")
                .all()
            switch resourceKind {
            case .unspecified, .UNRECOGNIZED:
                Issue.record("Unexpected workload kind in exec test fixture")
                return
            case .sandbox:
                #expect(endedEvents.isEmpty)
            case .virtualMachine:
                #expect(endedEvents.count == 1)
                #expect(endedEvents.first?.resourceID == resourceId)
                #expect(endedEvents.first?.metadata?["correlationID"] == session.sessionId)
                #expect(endedEvents.first?.metadata?["outcome"] == "exited")
                #expect(endedEvents.first?.metadata?["exitCode"] == "0")
            }

            try await agent.close()
        }
    }
}
