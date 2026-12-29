import Fluent
import Foundation
import StratoShared
import Vapor

struct ConsoleWebSocketController: RouteCollection {
    func boot(routes: RoutesBuilder) throws {
        // WebSocket endpoint for VM console: /api/vms/:vmID/console
        let vmRoutes = routes.grouped("api", "vms")
        vmRoutes.get(":vmID", "console", use: connect)
    }

    /// The console is a keyboard: frames received on the socket are forwarded to
    /// the VM as keystrokes. So this GET takes `vm:viewConsole`, an editor
    /// action, and a credential's restriction is intersected against that and
    /// not against the request's method (STR-115).
    private func connect(req: Request) async throws -> Response {
        let userID = try req.auth.require(User.self).requireID()
        let vmID = try req.requireUUIDParameter("vmID", reason: "Invalid VM ID")
        let vm = try await req.authorizedVM(vmID, action: "vm:viewConsole")
        return try req.upgradeToWebSocket { ws in
            serve(ws, vm: vm, vmId: vmID, userId: userID.uuidString, req: req)
        }
    }

    // Non-async handler - runs on WebSocket's event loop
    private func serve(_ ws: WebSocket, vm: VM, vmId: UUID, userId: String, req: Request) {
        let vmIdString = vmId.uuidString

        // Generate unique session ID
        let sessionId = UUID().uuidString

        Task {
            guard let agentKey = await agentKey(for: vm, req: req, ws: ws) else {
                return
            }

            req.logger.info(
                "Console WebSocket connection established",
                metadata: [
                    "strato.vm.id": .string(vmIdString),
                    "strato.session.kind": .string("console"), "strato.session.id": .string(sessionId),
                    "strato.agent.identity": .string(agentKey),
                ])

            // Create session in ConsoleSessionManager. This also supersedes
            // any earlier serial viewer of the VM, telling that browser why.
            do {
                try req.consoleSessionManager.createSession(
                    sessionId: sessionId,
                    vmId: vmIdString,
                    agentKey: agentKey,
                    userId: userId,
                    websocket: ws
                )
            } catch {
                // The replica-wide interactive ceiling refused the session;
                // the refusal is already counted and logged. 1013 is "try
                // again later".
                try? await ws.send("error: \(error.localizedDescription)")
                try? await ws.close(code: .unknown(1013))
                return
            }

            // WebSocketKit's frame-callback setters are loop-bound
            // (`NIOLoopBoundBox`): calling them from this task — which runs on
            // the concurrent executor, not the socket's event loop — trips
            // `EventLoop.preconditionInEventLoop` and kills the whole process.
            // Register them via an explicit hop to the socket's event loop.
            // Input reaches the agent through one serial pump: the frame
            // handlers yield synchronously, preserving WebSocket arrival order,
            // and a single task relays them one at a time. A Task per frame —
            // what this did before — lets the scheduler transpose rapid input,
            // scrambling a paste or a held key. The graphics console shares the
            // discipline, where the same reordering is unrecoverable rather
            // than merely wrong (issue #566).
            let (inputs, inputContinuation) = AsyncStream.makeStream(of: Data.self)
            Task {
                for await data in inputs {
                    do {
                        try await req.consoleSessionManager.routeToAgent(sessionId: sessionId, data: data)
                    } catch {
                        req.logger.error("Failed to route console input to agent: \(error)")
                    }
                }
            }

            ws.eventLoop.execute {
                // Set up message handlers for user input
                ws.onBinary { _, buffer in
                    // User is typing - send to agent
                    let bytes = buffer.getBytes(at: 0, length: buffer.readableBytes) ?? []
                    inputContinuation.yield(Data(bytes))
                }

                ws.onText { _, text in
                    // User input as text - convert to data and send to agent
                    guard let data = text.data(using: .utf8) else { return }
                    inputContinuation.yield(data)
                }
            }

            let stopWatchingAccess = req.watchAccess("vm:viewConsole", on: IAMNode(type: .virtualMachine, id: vmId)) {
                inputContinuation.finish()
                req.consoleSessionManager.revokeSession(
                    sessionId: sessionId, reason: "You no longer have access to this VM console")
            }

            ws.onClose.whenComplete { result in
                stopWatchingAccess()
                switch result {
                case .success:
                    req.logger.info(
                        "Console WebSocket connection closed normally",
                        metadata: [
                            "strato.vm.id": .string(vmIdString),
                            "strato.session.kind": .string("console"), "strato.session.id": .string(sessionId),
                        ])
                case .failure(let error):
                    req.logger.error(
                        "Console WebSocket connection closed with error: \(error)",
                        metadata: [
                            "strato.vm.id": .string(vmIdString),
                            "strato.session.kind": .string("console"), "strato.session.id": .string(sessionId),
                        ])
                }

                // Stop accepting input, then notify the agent to disconnect the
                // console before removing the session.
                inputContinuation.finish()
                Task {
                    defer {
                        req.consoleSessionManager.removeSession(sessionId: sessionId)
                    }
                    try? await req.consoleSessionManager.sendConsoleDisconnect(sessionId: sessionId)
                }
            }

            // Send console connect message to agent
            do {
                try await req.consoleSessionManager.sendConsoleConnect(
                    sessionId: sessionId,
                    vmId: vmIdString,
                    agentKey: agentKey
                )
            } catch {
                req.logger.error("Failed to connect to agent console: \(error)")
                try? await ws.send("error: Failed to connect to VM console")
                try? await ws.close(code: .unexpectedServerError)
            }
        }
    }

    /// The identity key of the agent that runs the VM. On any failure it
    /// reports the error over the socket, closes it, and returns nil.
    private func agentKey(for vm: VM, req: Request, ws: WebSocket) async -> String? {
        do {
            // Check if VM is running
            guard vm.status == .running else {
                try? await ws.send("error: VM is not running")
                try? await ws.close(code: .unacceptableData)
                return nil
            }

            // Check if VM has an assigned hypervisor (agent UUID)
            guard let agentIdString = vm.hypervisorId,
                let agentId = UUID(uuidString: agentIdString)
            else {
                try? await ws.send("error: VM has no assigned hypervisor")
                try? await ws.close(code: .unexpectedServerError)
                return nil
            }

            // Look up the agent for its identity key: agent sockets are keyed
            // by full SPIFFE ID, not by bare name (issue #613).
            guard let agent = try await Agent.find(agentId, on: req.db) else {
                try? await ws.send("error: Agent not found for VM")
                try? await ws.close(code: .unexpectedServerError)
                return nil
            }

            return agent.identity.key
        } catch {
            req.logger.error("Console WebSocket handler error: \(error)")
            try? await ws.close(code: .unexpectedServerError)
            return nil
        }
    }
}
