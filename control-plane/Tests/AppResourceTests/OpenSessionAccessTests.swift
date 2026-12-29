import AppTestSupport
import Fluent
import Foundation
import NIOCore
import NIOPosix
import SQLKit
import StratoShared
import Testing
import Vapor

@testable import App

/// Shells and consoles end when the sign-in or the permission they were opened
/// with is gone, instead of lasting until the browser closes them (#1949).
@Suite("Access of open sessions", .serialized, .postgresFixture)
struct OpenSessionAccessTests {

    enum Loss: CaseIterable, Sendable {
        case account, key, role

        func happen(to user: User, on db: any Database) async throws {
            switch self {
            case .account:
                user.disabledAt = Date()
                try await user.save(on: db)
            case .key:
                let id = try user.requireID()
                try await APIKey.query(on: db).filter(\.$user.$id == id).set(\.$isActive, to: false).update()
            case .role:
                user.isSystemAdmin = false
                try await user.save(on: db)
            }
        }
    }

    private func withFixture(_ test: (Application, Int, ExecFixture, User) async throws -> Void) async throws {
        try await withRunningExecApp { app, port in
            app.openSessionCheckInterval = .milliseconds(100)
            let fixture = try await ExecFixture.make(on: app, agentApp: app, agentPort: port)
            let user = try #require(try await User.find(fixture.userID, on: app.db))
            // The server waits for open sockets when it stops, and the agent's
            // would outlast the database.
            do {
                try await test(app, port, fixture, user)
            } catch {
                try? await fixture.agent.close()
                throw error
            }
            try await fixture.agent.close()
        }
    }

    @Test("A shell ends, and so does its command", arguments: Loss.allCases)
    func shell(loss: Loss) async throws {
        try await withFixture { app, port, fixture, user in
            let minted = try await fixture.mint(.sandbox, port: port, on: app)
            let client = try await fixture.attach(
                minted.content.decode(ExecMintResponse.self), port: port, on: app)
            #expect(try await fixture.nextForAgent().type == .guestExecStart)
            // Several checks pass without a word.
            try await Task.sleep(for: .milliseconds(500))

            try await loss.happen(to: user, on: app.db)
            let frame = try await client.nextControlFrame()
            #expect(frame.type == "error")
            #expect(frame.message == "You no longer have access to this sandbox")
            try await client.waitForClose()
            #expect(try await fixture.nextForAgent().type == .guestExecClose)
        }
    }

    @Test("A shell survives a short outage of the store that knows its sign-in, but not a long one")
    func outage() async throws {
        try await withFixture { app, port, fixture, _ in
            app.openSessionCheckInterval = .milliseconds(500)
            let minted = try await fixture.mint(.sandbox, port: port, on: app)
            let client = try await fixture.attach(
                minted.content.decode(ExecMintResponse.self), port: port, on: app)
            #expect(try await fixture.nextForAgent().type == .guestExecStart)
            let database = try #require(app.db as? any SQLDatabase)

            // Long enough for one or two checks, and four end it.
            try await database.raw("ALTER TABLE api_keys RENAME TO away").run()
            try await Task.sleep(for: .milliseconds(700))
            try await database.raw("ALTER TABLE away RENAME TO api_keys").run()
            try await Task.sleep(for: .seconds(2))

            try await database.raw("ALTER TABLE api_keys RENAME TO away").run()
            let start = ContinuousClock.now
            #expect(try await client.nextControlFrame().message == "You no longer have access to this sandbox")
            // It would be there at once if the short outage had ended it.
            #expect(ContinuousClock.now - start > .seconds(1))
            try await client.waitForClose()
        }
    }

    /// Uses the real ValkeySessionDriver and injects a failing store beneath it,
    /// so the watch fails at the session read (not at a user or API-key query).
    private actor TestSessionStore: SessionStore {
        enum Unavailable: Error { case read }
        private var entries: [String: ByteBuffer] = [:]
        private var unavailable = false
        private(set) var failedReads = 0

        func failReads() { unavailable = true }

        func read(_ key: String, refreshingTTL ttl: Int?) async throws -> ByteBuffer? {
            if unavailable {
                failedReads += 1
                throw Unavailable.read
            }
            return entries[key]
        }

        func write(_ key: String, value: ByteBuffer, ttl: Int, replacing expected: ByteBuffer?) async throws {
            entries[key] = value
        }

        func delete(_ key: String) async throws {
            entries[key] = nil
        }
    }

    @Test("A browser sign-in ends at the first failed session-store read")
    func sessionStoreOutage() async throws {
        try await withFixture { app, _, fixture, user in
            let store = TestSessionStore()
            let driver = ValkeySessionDriver(store: store, ttl: 900)
            app.sessions.use { _ in driver }
            let request = Request(application: app, on: app.eventLoopGroup.any())
            let session = Session(id: nil, data: SessionData())
            session.authenticate(user)
            let id = try await driver.createSession(session.data, for: request).get()
            let signIn = RequestSignIn(
                principalType: .user, principalID: fixture.userID, sessionEpoch: user.sessionEpoch,
                source: .session(id: id.string))
            let node = IAMNode(type: .sandbox, id: fixture.sandboxID)

            #expect(try await signIn.allows("sandbox:exec", on: node, path: "/exec", app: app))
            await store.failReads()
            try await signIn.lapse(of: "sandbox:exec", on: node, path: "/exec", app: app)
            #expect(await store.failedReads == 1)
        }
    }

    @Test("A VM's shell ends")
    func virtualMachineShell() async throws {
        try await withFixture { app, port, fixture, user in
            let minted = try await fixture.mint(.virtualMachine, port: port, on: app)
            let client = try await fixture.attach(
                minted.content.decode(ExecMintResponse.self), port: port, on: app)
            #expect(try await fixture.nextForAgent().type == .guestExecStart)
            try await Loss.key.happen(to: user, on: app.db)
            #expect(try await client.nextControlFrame().message == "You no longer have access to this VM")
            try await client.waitForClose()
        }
    }

    @Test("The serial and the graphics console end", arguments: [false, true])
    func console(graphics: Bool) async throws {
        try await withFixture { app, port, fixture, user in
            var headers = HTTPHeaders()
            headers.bearerAuthorization = .init(token: fixture.apiKey)
            var path = "\(fixture.path(.virtualMachine))/console"
            if graphics {
                let vm = try #require(try await VM.find(fixture.vmID, on: app.db))
                vm.graphicsConsole = true
                try await vm.save(on: app.db)
                let minted = try await app.client.post(
                    URI(string: "http://127.0.0.1:\(port)\(path)/vnc"), headers: headers)
                #expect(minted.status == .created)
                path = try minted.content.decode(VNCWebSocketController.VNCSessionResponse.self).websocketPath
            }
            let client = try await ExecWSClient.connect(
                url: "ws://127.0.0.1:\(port)\(path)", headers: headers, on: app.eventLoopGroup)
            #expect(try await fixture.nextForAgent().type == .consoleConnect)
            try await Task.sleep(for: .milliseconds(500))

            try await Loss.role.happen(to: user, on: app.db)
            if !graphics {
                #expect(
                    try await client.nextFrame() == .text("error: You no longer have access to this VM console"))
            }
            try await client.waitForClose()
            #expect(try await fixture.nextForAgent().type == .consoleDisconnect)
        }
    }

    @Test("A client that never answers the close loses the console all the same", arguments: [false, true])
    func consoleWithoutCloseHandshake(graphics: Bool) async throws {
        try await withFixture { app, port, fixture, user in
            var path = "\(fixture.path(.virtualMachine))/console"
            if graphics {
                let vm = try #require(try await VM.find(fixture.vmID, on: app.db))
                vm.graphicsConsole = true
                try await vm.save(on: app.db)
                let minted = try await app.client.post(
                    URI(string: "http://127.0.0.1:\(port)\(path)/vnc"),
                    headers: ["Authorization": "Bearer \(fixture.apiKey)"])
                path = try minted.content.decode(VNCWebSocketController.VNCSessionResponse.self).websocketPath
            }
            // Upgrades, and then ignores every frame it gets.
            let channel = try await ClientBootstrap(group: MultiThreadedEventLoopGroup.singleton)
                .connect(host: "127.0.0.1", port: port).get()
            try await channel.writeAndFlush(
                ByteBuffer(
                    string: "GET \(path) HTTP/1.1\r\nHost: 127.0.0.1\r\nAuthorization: Bearer \(fixture.apiKey)\r\n"
                        + "Connection: Upgrade\r\nUpgrade: websocket\r\nSec-WebSocket-Version: 13\r\n"
                        + "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n\r\n"))
            let connect = try await fixture.nextForAgent().decode(as: ConsoleConnectMessage.self)

            try await Loss.role.happen(to: user, on: app.db)
            #expect(try await fixture.nextForAgent().type == .consoleDisconnect)
            #expect(app.consoleSessionManager.getSession(sessionId: connect.sessionId) == nil)
            #expect(channel.isActive)
            try await channel.close()
        }
    }
}
