import AppTestSupport
import Crypto
import Fluent
import Foundation
import NIOCore
import NIOHTTP1
import NIOPosix
import StratoShared
import Testing
import Vapor

@testable import App

@Suite("Sandbox previews", .serialized, .postgresFixture)
struct SandboxPreviewTests {
    @Test("A preview opens with a ticket and then with its cookie, and the server sees a local request")
    func browser() async throws {
        try await PreviewFixture.run(
            origin: "https://*.previews.test", servers: [3000: SimulatedHTTP.echoingRequest()]
        ) { fixture in
            let preview = try await fixture.open(port: 3000, path: "/app?x=1")
            let id = try fixture.streams.sandboxID()
            #expect(preview.origin == "https://3000-\(id).previews.test")
            let opened = try await fixture.get(preview.url.dropping(preview.origin), host: "3000-\(id).previews.test")
            #expect(opened.status == 303)
            #expect(opened.headers["location"] == ["/app?x=1"])
            let again = try await fixture.get(preview.url.dropping(preview.origin), host: "3000-\(id).previews.test")
            #expect(again.status == 401)
            #expect(again.headers["set-cookie"].isEmpty)
            let cookie = try #require(opened.headers.first(name: "set-cookie"))
            #expect(cookie.hasPrefix("__Host-strato-preview="))
            for attribute in ["; Path=/", "; HttpOnly", "; SameSite=Lax", "; Secure"] {
                #expect(cookie.contains(attribute))
            }

            let page = try await fixture.send(
                """
                POST /app?x=1 HTTP/1.1
                Host: 3000-\(id).previews.test
                Origin: \(preview.origin)
                Cookie: theme=dark; \(cookie.prefix { $0 != ";" }); vapor-session=secret; __Host-strato-dbsc=private
                X-Forwarded-Host: 3000-\(id).previews.test
                Tailscale-User-Login: someone@example.com
                Content-Length: 5

                hello
                """)
            #expect(page.status == 200)
            #expect(
                page.body == """
                    POST /app?x=1 HTTP/1.1\r
                    Host: localhost:3000\r
                    Origin: http://localhost:3000\r
                    Content-Length: 5\r
                    Cookie: theme=dark\r
                    Connection: close\r
                    \r
                    hello
                    """)
            try await expectEventually { await fixture.streams.app.sandboxStreams.openStreams == 0 }
        }
    }

    @Test("Without sign-in a page load goes to Strato, and anything else is refused")
    func signedOut() async throws {
        try await PreviewFixture.run(
            origin: "https://*.previews.test", servers: [3000: SimulatedHTTP.echoingRequest()]
        ) { fixture in
            let id = try fixture.streams.sandboxID()
            let host = "3000-\(id).previews.test"
            let navigation = try await fixture.get("/a?b=c&d", host: host, headers: "Accept: text/html")
            #expect(navigation.status == 302)
            #expect(
                navigation.headers["location"] == [
                    "http://localhost:8080/sandboxes/open?sandbox=\(id)&port=3000&path=%2Fa%3Fb%3Dc%26d"
                ])
            #expect(try await fixture.get("/", host: host).status == 401)
            #expect(try await fixture.get("/", host: "elsewhere.test").status == 421)
            #expect(try await fixture.send("GARBAGE\n\n").status == 400)

            // A pass opens the port it was made for and no other.
            let token = try await fixture.open(port: 3000).token
            let header = "X-Strato-Preview-Token: \(token)"
            #expect(try await fixture.get("/", host: host, headers: header).status == 200)
            #expect(try await fixture.get("/", host: "3001-\(id).previews.test", headers: header).status == 401)
            #expect(try await fixture.get("/", host: host, headers: header + "x").status == 401)
        }
    }

    @Test("Pages at other addresses cannot use a visitor's cookie to change things")
    func otherOrigins() async throws {
        try await PreviewFixture.run(
            origin: "https://*.previews.test", servers: [3000: SimulatedHTTP.echoingRequest()]
        ) { fixture in
            let host = "3000-\(try fixture.streams.sandboxID()).previews.test"
            let cookie = "Cookie: __Host-strato-preview=\(try await fixture.open(port: 3000).token)"
            let foreign = "Origin: https://3000-\(UUID().uuidString.lowercased()).previews.test"
            for request in ["POST / HTTP/1.1", "GET / HTTP/1.1\nUpgrade: websocket\nConnection: Upgrade"] {
                let response = try await fixture.send("\(request)\nHost: \(host)\n\(cookie)\n\(foreign)\n\n")
                #expect(response.status == 403)
            }
            #expect(try await fixture.get("/", host: host, headers: "\(cookie)\n\(foreign)").status == 200)
        }
    }

    @Test("Losing the permission or the account closes previews that are open")
    func lostAccess() async throws {
        try await PreviewFixture.run(
            origin: "https://*.previews.test", servers: [3000: SimulatedHTTP.echoingRequest()]
        ) { fixture in
            let app = fixture.streams.app
            let member = try await fixture.streams.builder.createUser(username: "member", email: "m@example.com")
            try await fixture.streams.builder.addUserToOrganization(
                user: member, organization: fixture.streams.organization, role: "admin")
            let target = SandboxPreviewTarget(sandboxID: try fixture.streams.sandbox.requireID(), port: 3000)
            let key = try await member.generateAPIKey(on: app.db)
            let keyRow = try #require(
                try await APIKey.query(on: app.db).filter(\.$user.$id == member.requireID()).first())
            _ = key
            let keyID = try keyRow.requireID()

            func pass(_ user: User, epoch: Int = 0, from source: SandboxPreviewPass.Source) throws
                -> SandboxPreviewPass
            {
                SandboxPreviewPass(
                    kind: .access, target: target, principalType: .user, principalID: try user.requireID(),
                    sessionEpoch: epoch, source: source, expiresAt: Date() + 60)
            }
            // A new instance each time, because answers are kept for a while.
            func allows(_ pass: SandboxPreviewPass) async throws -> Bool {
                try await SandboxPreviewAccess(app: app).allows(pass)
            }
            let session = try await fixture.signIn(member)
            #expect(try await allows(pass(member, from: session)))
            #expect(try await allows(pass(member, from: .apiKey(id: keyID))))
            #expect(try await !allows(pass(member, epoch: 1, from: session)))
            #expect(try await !allows(pass(member, from: .session(id: "unknown"))))
            #expect(try await !allows(pass(member, from: fixture.signIn(fixture.streams.admin))))

            keyRow.isActive = false
            try await keyRow.save(on: app.db)
            #expect(try await !allows(pass(member, from: .apiKey(id: keyID))))
            #expect(try await allows(pass(member, from: session)))

            let stranger = try await fixture.streams.builder.createUser(username: "other", email: "o@example.com")
            #expect(try await !allows(pass(stranger, from: fixture.signIn(stranger))))

            member.disabledAt = Date()
            try await member.save(on: app.db)
            #expect(try await !allows(pass(member, from: session)))
        }
    }

    @Test("Signing out of Strato ends the previews that this browser opened")
    func signOut() async throws {
        try await PreviewFixture.run(
            origin: "https://*.previews.test", servers: [3000: SimulatedHTTP.echoingRequest()],
            accessAnswerLifetime: .zero
        ) { fixture in
            guard case .session(let sessionID) = try await fixture.signIn(fixture.streams.admin) else { return }
            let sandboxID = try fixture.streams.sandboxID()
            func post(_ path: String) async throws -> ClientResponse {
                try await fixture.streams.app.client.post(
                    URI(string: fixture.streams.baseURL + path), headers: ["Cookie": "vapor-session=\(sessionID)"])
            }
            let opened = try await post("/api/sandboxes/\(sandboxID)/ports/3000/preview")
            let preview = try opened.content.decode(SandboxPortController.PreviewResponse.self)
            func status(accept: String = "*/*") async throws -> Int {
                try await fixture.get(
                    "/", host: "3000-\(sandboxID).previews.test",
                    headers: "Accept: \(accept)\nCookie: __Host-strato-preview=\(preview.token)"
                ).status
            }
            #expect(try await status() == 200)
            #expect(try await post("/auth/logout").status == .ok)
            #expect(try await status() == 403)
            // A person gets to sign in again.
            #expect(try await status(accept: "text/html") == 302)
        }
    }

    @Test("A page in a preview cannot wake a suspended sandbox by downloading from it")
    func downloadFromPreview() async throws {
        try await PreviewFixture.run(origin: "https://*.previews.test", servers: [:]) { fixture in
            let app = fixture.streams.app
            guard case .session(let sessionID) = try await fixture.signIn(fixture.streams.admin) else { return }
            fixture.streams.sandbox.setDesiredStatus(.suspended)
            try await fixture.streams.sandbox.save(on: app.db)
            let id = try fixture.streams.sandboxID()
            let url = URI(string: "\(fixture.streams.baseURL)/api/sandboxes/\(id)/files?path=/")
            func desiredStatus() async throws -> DesiredSandboxStatus? {
                try await Sandbox.find(fixture.streams.sandbox.id, on: app.db)?.desiredStatus
            }
            func download(from site: String) async throws -> HTTPStatus {
                try await app.client.get(
                    url, headers: ["Cookie": "vapor-session=\(sessionID)", "Sec-Fetch-Site": site]
                ).status
            }
            #expect(try await download(from: "same-site") == .forbidden)
            #expect(try await desiredStatus() == .suspended)
            #expect(try await download(from: "same-origin") == .serviceUnavailable)
            #expect(try await desiredStatus() == .running)
        }
    }

    @Test("Removing a workload's registration ends its previews")
    func removedRegistration() async throws {
        try await PreviewFixture.run(origin: "https://*.previews.test", servers: [:]) { fixture in
            let app = fixture.streams.app
            let project = fixture.streams.sandbox.$project.id
            let account = ServiceAccount(name: "ci", projectID: project)
            try await account.save(on: app.db)
            let accountID = try account.requireID()
            try await RoleBinding(
                principalType: .serviceAccount, principalID: accountID, role: .admin,
                nodeType: .project, nodeID: project
            ).save(on: app.db)
            let spiffeID = "spiffe://strato.local/ci"
            let registration = WorkloadRegistration(
                spiffeID: spiffeID, kind: .serviceAccount, serviceAccountID: accountID)
            try await registration.save(on: app.db)

            let pass = SandboxPreviewPass(
                kind: .access,
                target: SandboxPreviewTarget(sandboxID: try fixture.streams.sandbox.requireID(), port: 3000),
                principalType: .serviceAccount, principalID: accountID, sessionEpoch: nil,
                source: .workload(spiffeID: spiffeID), expiresAt: Date() + 60)
            #expect(try await SandboxPreviewAccess(app: app).allows(pass))
            try await registration.delete(on: app.db)
            #expect(try await !SandboxPreviewAccess(app: app).allows(pass))
        }
    }

    @Test("A connection that stays open ends when its visitor loses access or the pass expires")
    func lostAccessWhileOpen() async throws {
        let events: SimulatedServer = { stream in
            _ = try await SimulatedHTTP.readHead(stream)
            try await stream.write(Data("HTTP/1.1 200 OK\r\n\r\nevent".utf8))
            try await Task.sleep(for: .seconds(60))
        }
        try await PreviewFixture.run(
            origin: "https://*.previews.test", servers: [3000: events], accessAnswerLifetime: .milliseconds(100)
        ) { fixture in
            let app = fixture.streams.app
            let previews = try #require(app.sandboxPreviews)
            let host = "3000-\(try fixture.streams.sandboxID()).previews.test"
            let admin = fixture.streams.admin
            let session = try await fixture.signIn(admin)
            func request(credentialExpiresAt: Date?) throws -> String {
                let pass = SandboxPreviewPass(
                    kind: .access,
                    target: SandboxPreviewTarget(sandboxID: try fixture.streams.sandbox.requireID(), port: 3000),
                    principalType: .user, principalID: try admin.requireID(), sessionEpoch: admin.sessionEpoch,
                    source: session, credentialExpiresAt: credentialExpiresAt, expiresAt: Date())
                let token = try previews.token(for: pass).token
                return "GET / HTTP/1.1\nHost: \(host)\nX-Strato-Preview-Token: \(token)\n\n"
            }
            // Each of these reads until Strato closes the connection.
            #expect(try await fixture.send(request(credentialExpiresAt: Date() + 1)).body == "event")

            async let open = fixture.send(request(credentialExpiresAt: nil))
            try await expectEventually { await app.sandboxStreams.openStreams == 1 }
            try await Task.sleep(for: .milliseconds(500))
            #expect(await app.sandboxStreams.openStreams == 1)
            admin.disabledAt = Date()
            try await admin.save(on: app.db)
            #expect(try await open.body == "event")
            try await expectEventually { await app.sandboxStreams.openStreams == 0 }
        }
    }

    @Test("An upgraded connection carries bytes both ways")
    func upgrade() async throws {
        let server: SimulatedServer = { stream in
            let head = try await SimulatedHTTP.readHead(stream)
            #expect(head.contains("Connection: Upgrade"))
            try await stream.write(
                Data("HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n\r\nhi".utf8))
            // What follows the head may have arrived with it.
            var received = Data(try #require(head.range(of: "\r\n\r\n").map { head[$0.upperBound...] }).utf8)
            while received.count < 4, let more = try await stream.read() { received += more }
            try await stream.write(Data("got ".utf8) + received)
        }
        try await PreviewFixture.run(origin: "https://*.previews.test", servers: [3000: server]) { fixture in
            let host = "3000-\(try fixture.streams.sandboxID()).previews.test"
            let token = try await fixture.open(port: 3000).token
            let response = try await fixture.send(
                "GET /ws HTTP/1.1\nHost: \(host)\nUpgrade: websocket\nConnection: Upgrade\n"
                    + "X-Strato-Preview-Token: \(token)\n\nping")
            #expect(response.status == 101)
            #expect(response.headers["connection"] == ["Upgrade"])
            #expect(response.body == "higot ping")
        }
    }

    @Test("A large response arrives whole, and a client that leaves ends the connection inside the sandbox")
    func largeResponse() async throws {
        let servers: [UInt16: SimulatedServer] = [
            3000: { stream in
                _ = try await SimulatedHTTP.readHead(stream)
                try await stream.write(Data("HTTP/1.0 200 OK\r\n\r\n".utf8))
                for _ in 0..<100 { try await stream.write(Data(repeating: 65, count: 50_000)) }
            },
            3001: { stream in
                _ = try await SimulatedHTTP.readHead(stream)
                try await stream.write(Data("HTTP/1.1 200 OK\r\n\r\nevent".utf8))
                try await Task.sleep(for: .seconds(60))
            },
        ]
        try await PreviewFixture.run(origin: "https://*.previews.test", servers: servers) { fixture in
            let id = try fixture.streams.sandboxID()
            func request(_ port: Int, body: String = "") async throws -> String {
                "POST / HTTP/1.1\nHost: \(port)-\(id).previews.test\nContent-Length: \(body.utf8.count)\n"
                    + "X-Strato-Preview-Token: \(try await fixture.open(port: port).token)\n\n\(body)"
            }
            let response = try await fixture.send(request(3000))
            #expect(response.body.utf8.count == 5_000_000)

            let partial = try await fixture.send(request(3001), until: "event")
            #expect(partial.body == "event")
            try await expectEventually { await fixture.streams.app.sandboxStreams.openStreams == 0 }

            // Also in the middle of an upload that the server does not take.
            let upload = String(repeating: "u", count: 4 * SandboxStreamLimits.window)
            let stuck = try await fixture.send(request(3001, body: upload), until: "event")
            #expect(stuck.body == "event")
            try await expectEventually { await fixture.streams.app.sandboxStreams.openStreams == 0 }
        }
    }

    @Test("Failures are explained")
    func failures() async throws {
        let servers: [UInt16: SimulatedServer] = [
            3000: { try await $0.write(Data("SSH-2.0-OpenSSH\r\n\r\n".utf8)) }
        ]
        try await PreviewFixture.run(origin: "https://*.previews.test", servers: servers) { fixture in
            let id = try fixture.streams.sandboxID()
            func get(_ port: Int) async throws -> RawResponse {
                let token = try await fixture.open(port: port).token
                return try await fixture.get(
                    "/", host: "\(port)-\(id).previews.test",
                    headers: "Accept: text/html\nX-Strato-Preview-Token: \(token)")
            }
            let notHTTP = try await get(3000)
            #expect(notHTTP.status == 502)
            #expect(notHTTP.body.contains("does not speak HTTP"))

            let refused = try await get(4000)
            #expect(refused.status == 502)
            #expect(refused.headers["refresh"] == ["3"])
            #expect(refused.body.contains("Nothing is listening on port 4000"))

            fixture.streams.sandbox.setStatus(.stopped)
            try await fixture.streams.sandbox.save(on: fixture.streams.app.db)
            #expect(try await get(4000).status == 503)
        }
    }

    @Test("Opening a preview needs the permission to run commands, and a path inside it")
    func opening() async throws {
        try await PreviewFixture.run(origin: "https://*.previews.test", servers: [:]) { fixture in
            let viewer = try await fixture.streams.builder.createUser(username: "viewer", email: "v@example.com")
            try await fixture.streams.builder.addUserToOrganization(
                user: viewer, organization: fixture.streams.organization, role: "viewer")
            let viewerKey = try await viewer.generateAPIKey(on: fixture.streams.app.db)
            #expect(try await fixture.post(port: 3000, key: viewerKey).status == .forbidden)
            #expect(try await fixture.post(port: 3000, key: nil).status == .unauthorized)
            for path in ["//evil.test", "/\\evil.test", "https://evil.test", "", "/a\r\nb"] {
                #expect(try await fixture.post(port: 3000, path: path).status == .badRequest, "\(path)")
            }
        }
    }

    @Test("A preview ends with the CLI or workload token that asked for it")
    func tokenExpiry() async throws {
        try await PreviewFixture.run(origin: "https://*.previews.test", servers: [:]) { fixture in
            let app = fixture.streams.app
            let expiry = Date(timeIntervalSinceNow: 600)
            let token = CLISession.generateAccessToken()
            try await CLISession(
                userID: try fixture.streams.admin.requireID(), clientName: "cli",
                accessTokenHash: CLISession.hashToken(token), accessTokenPrefix: "st_",
                accessTokenExpiresAt: expiry, refreshTokenHash: "unused", refreshTokenExpiresAt: expiry
            ).save(on: app.db)
            let response = try await fixture.post(port: 3000, key: token)
            let preview = try response.content.decode(SandboxPortController.PreviewResponse.self)
            #expect(abs(preview.expiresAt.timeIntervalSince(expiry)) < 2)

            let request = Request(application: app, on: app.eventLoopGroup.any())
            #expect(request.tokenExpiresAt == nil)
            let id = UUID()
            request.authenticatedWorkload = AuthenticatedWorkload(
                spiffeID: SPIFFEIdentity(trustDomain: "strato.local", path: "/workload/test"),
                resolved: .serviceAccount(id: id), principal: .serviceAccount(id), expiresAt: expiry)
            #expect(request.tokenExpiresAt == expiry)
        }
    }

    @Test("Without an address there are no previews")
    func disabled() async throws {
        try await SandboxStreamFixture.run(servers: [:]) { streams in
            let response = try await PreviewFixture(streams: streams, port: 0).post(port: 3000)
            #expect(response.status == .notImplemented)
        }
    }

    @Test(
        "Strato refuses changes that other pages make with a visitor's session",
        arguments: [
            ("Origin: https://strato.test:8444\nSec-Fetch-Site: same-site", 403),
            ("Origin: https://strato.test:8444", 403),
            ("Sec-Fetch-Site: cross-site", 403),
            ("Sec-Fetch-Site: same-site\nAuthorization: Basic dTpw", 403),
            ("Sec-Fetch-Site: same-site\nAuthorization: Bearer sk_none", 401),
            ("Origin: http://localhost:8080\nSec-Fetch-Site: same-origin", 401),
            ("Origin: http://localhost:8080", 401),
            ("Origin: http://strato.test", 401),
            ("X-Other: 1", 401),
        ])
    func crossOrigin(headers: String, status: Int) async throws {
        try await withTestApp { app in
            for (request, isGuarded) in [("POST", true), ("GET", false)] {
                try await app.test(
                    HTTPMethod(rawValue: request), "/api/sandboxes",
                    beforeRequest: { req in
                        req.headers.replaceOrAdd(name: .cookie, value: "vapor-session=none")
                        req.headers.replaceOrAdd(name: .host, value: "strato.test")
                        for line in headers.split(separator: "\n") {
                            let parts = line.split(separator: ":", maxSplits: 1)
                            req.headers.add(
                                name: String(parts[0]), value: parts[1].trimmingCharacters(in: .whitespaces))
                        }
                    },
                    afterResponse: { response in
                        #expect(Int(response.status.code) == (isGuarded ? status : 401))
                    })
            }
        }
    }
}

@Suite("Sandbox preview addresses and messages")
struct SandboxPreviewPartsTests {
    private let id = UUID(uuidString: "9d4c5a1e-3a3b-4c59-8d1b-2f5b1f1f0a11")!

    @Test("Host names lead to a port of a sandbox")
    func wildcard() throws {
        let address = try SandboxPreviewAddress("https://*.Previews.example.com:8444")
        let target = SandboxPreviewTarget(sandboxID: id, port: 5173)
        let host = "5173-\(id.uuidString.lowercased()).previews.example.com"
        #expect(address.origin(of: target) == "https://\(host):8444")
        #expect(address.resolve(host: "\(host):8444") == target)
        #expect(address.resolve(host: host.uppercased()) == target)
        for wrong in [
            "previews.example.com", "0-\(id).previews.example.com", "05173-\(id).previews.example.com",
            "a.\(host)", "\(host).evil.test", "5173-\(id).other.example.com", "", ":",
        ] {
            #expect(address.resolve(host: wrong) == nil, "\(wrong)")
        }
    }

    @Test("An address that is no wildcard origin is refused")
    func invalid() {
        for origin in [
            "previews.example.com", "ftp://*.example.com", "https://*.example.com/", "https://*", "https://*.",
            "https://a.*.example.com", "https://*.example.com:0", "https://strato.example.com:8444",
        ] {
            #expect(throws: SandboxPreviewAddress.Invalid.self, "\(origin)") {
                try SandboxPreviewAddress(origin)
            }
        }
    }

    @Test("A head is read however it is split, and what follows it is left alone")
    func head() throws {
        let text = "GET / HTTP/1.1\r\nHost: a\r\nX-Name:  \u{e9} b \r\n\r\nrest"
        let bytes = text.unicodeScalars.map { UInt8($0.value) }
        var buffer = ByteBuffer()
        var head: HTTPMessageHead?
        for byte in bytes.dropLast(4) {
            #expect(head == nil)
            buffer.writeInteger(byte)
            head = try HTTPMessageHead.read(from: &buffer)
        }
        #expect(head?.startLine == "GET / HTTP/1.1")
        #expect(head?.headers["x-name"] == ["\u{e9} b"])
        #expect(buffer.readableBytes == 0)
        var whole = ByteBuffer(bytes: bytes)
        let again = try HTTPMessageHead.read(from: &whole)
        #expect(again == head)
        #expect(whole == ByteBuffer(string: "rest"))
        #expect(head?.serialized.readableBytesView.contains(0xe9) == true)
    }

    @Test(
        "Malformed heads are refused",
        arguments: [
            "GET / HTTP/1.1\r\nHost : a\r\n\r\n", "GET / HTTP/1.1\r\n folded\r\n\r\n",
            "GET / HTTP/1.1\nHost: a\r\n\r\n", "GET / HTTP/1.1\r\nHost: a\rb\r\n\r\n",
            "GET / HTTP/1.1\r\nHost: a\0\r\n\r\n",
            String(repeating: "a", count: 70_000),
        ])
    func malformedHead(text: String) {
        #expect(throws: HTTPMessageHead.ParseError.self) {
            var buffer = ByteBuffer(string: text)
            _ = try HTTPMessageHead.read(from: &buffer)
        }
    }

    @Test("Responses lose what would reach beyond the preview")
    func response() {
        let rewriting = SandboxPreviewRewriting(
            target: SandboxPreviewTarget(sandboxID: id, port: 3000), origin: "https://p.test")
        func rewritten(_ headers: HTTPHeaders) -> HTTPHeaders {
            rewriting.response(HTTPMessageHead(startLine: "HTTP/1.1 302 Found", headers: headers)).headers
        }
        let headers = rewritten([
            "Set-Cookie": "vapor-session=x; Path=/", "set-cookie": "mine=1; HttpOnly", "Connection": "keep-alive",
            "Strict-Transport-Security": "max-age=1", "Clear-Site-Data": "\"cookies\"", "Transfer-Encoding": "chunked",
        ])
        #expect(headers["set-cookie"] == ["mine=1; HttpOnly"])
        #expect(rewritten(["Set-Cookie": "__Host-strato-dbsc=x; Secure; Path=/"])["set-cookie"].isEmpty)
        #expect(headers["connection"] == ["close"])
        #expect(headers["transfer-encoding"] == ["chunked"])
        #expect(headers.count == 3)

        for (location, expected) in [
            ("http://localhost:3000/a?b#c", "https://p.test/a?b#c"), ("http://127.0.0.1:3000", "https://p.test"),
            ("/a", "/a"), ("http://localhost:4000/", "http://localhost:4000/"),
            ("https://example.com/", "https://example.com/"),
        ] {
            #expect(rewritten(["Location": location])["location"] == [expected])
        }

        // A server on its scheme's own port leaves the port out.
        let web = SandboxPreviewRewriting(
            target: SandboxPreviewTarget(sandboxID: id, port: 80), origin: "https://p.test")
        for (location, expected) in [
            ("http://localhost/login", "https://p.test/login"), ("http://localhost:80/", "https://p.test/"),
            ("https://localhost/", "https://localhost/"),
        ] {
            let head = HTTPMessageHead(startLine: "HTTP/1.1 302 Found", headers: ["Location": location])
            #expect(web.response(head).headers["location"] == [expected])
        }
    }

    @Test("A pass is refused when it is forged, expired or of the other kind")
    func passes() throws {
        let sealer = SandboxPreviewSealer(key: SymmetricKey(size: .bits256))
        let pass = SandboxPreviewPass(
            kind: .access, target: SandboxPreviewTarget(sandboxID: id, port: 1), principalType: .user,
            principalID: id, sessionEpoch: 3, source: .session(id: "secret"), expiresAt: Date() + 60)
        #expect(pass.issued(as: .access).expiresAt > Date() + 3600)
        var brief = pass
        brief.credentialExpiresAt = Date(timeIntervalSinceNow: 600)
        #expect(brief.issued(as: .access).expiresAt == brief.credentialExpiresAt)
        #expect(brief.issued(as: .ticket).expiresAt < Date() + 61)

        let token = try sealer.seal(pass)
        // Neither the session nor anything else can be read from it.
        let bytes = try #require(
            Data(
                base64Encoded: token.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
                    + String(repeating: "=", count: (4 - token.count % 4) % 4)))
        #expect(bytes.range(of: Data("secret".utf8)) == nil)
        for last in "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_" where last != token.last {
            #expect(sealer.open(token.dropLast() + String(last), as: .access) == nil)
        }
        #expect(sealer.open(token, as: .access)?.principalID == id)
        #expect(sealer.open(token, as: .ticket) == nil)
        #expect(sealer.open(token, as: .access, now: Date() + 61) == nil)
        #expect(SandboxPreviewSealer(key: SymmetricKey(size: .bits256)).open(token, as: .access) == nil)
        #expect(sealer.open("", as: .access) == nil)
        #expect(sealer.open("a.b.c", as: .access) == nil)
    }
}

// MARK: - Fixture

/// `SandboxStreamFixture` with a preview listener.
private struct PreviewFixture {
    let streams: SandboxStreamFixture
    let port: Int

    static func run(
        origin: String, servers: [UInt16: SimulatedServer],
        accessAnswerLifetime: Duration = SandboxPreviewAccess.defaultAnswerLifetime,
        _ test: (PreviewFixture) async throws -> Void
    ) async throws {
        try await SandboxStreamFixture.run(servers: servers) { streams in
            let app = streams.app
            try await app.configureSandboxPreviews(
                origin: origin, stratoOrigin: "http://localhost:8080", accessAnswerLifetime: accessAnswerLifetime)
            try await app.startSandboxPreviews(host: "127.0.0.1", port: 0)
            let listener = try #require(app.sandboxPreviewListener)
            do {
                try await test(PreviewFixture(streams: streams, port: try #require(listener.localAddress?.port)))
            } catch {
                await listener.stop()
                throw error
            }
            await listener.stop()
        }
    }

    /// A browser session of `user`.
    func signIn(_ user: User) async throws -> SandboxPreviewPass.Source {
        let id = SessionID(string: UUID().uuidString)
        let session = Session(id: id)
        session.authenticate(user)
        session.data[UserSecurityMiddleware.sessionEpochKey] = String(user.sessionEpoch)
        try await SessionRecord(key: id, data: session.data).save(on: streams.app.db)
        return .session(id: id.string)
    }

    func post(port: Int, path: String? = nil, key: String?) async throws -> ClientResponse {
        let id = try streams.sandboxID()
        return try await streams.app.client.post(
            URI(string: "\(streams.baseURL)/api/sandboxes/\(id)/ports/\(port)/preview")
        ) { request in
            if let key { request.headers.bearerAuthorization = .init(token: key) }
            if let path { try request.content.encode(["path": path], as: .json) }
        }
    }

    func post(port: Int, path: String? = nil) async throws -> ClientResponse {
        try await post(port: port, path: path, key: streams.apiKey)
    }

    func open(port: Int, path: String? = nil) async throws -> SandboxPortController.PreviewResponse {
        let response = try await post(port: port, path: path)
        #expect(response.status == .ok)
        return try response.content.decode(SandboxPortController.PreviewResponse.self)
    }

    func get(_ path: String, host: String, headers: String? = nil) async throws -> RawResponse {
        try await send("GET \(path) HTTP/1.1\nHost: \(host)\n" + (headers.map { $0 + "\n" } ?? "") + "\n")
    }

    /// Sends `request`, whose head has plain newlines, and reads until the
    /// connection ends or `marker` arrives.
    func send(_ request: String, until marker: String? = nil) async throws -> RawResponse {
        let parts = request.split(separator: "\n\n", maxSplits: 1, omittingEmptySubsequences: false)
        let wire =
            parts[0].replacingOccurrences(of: "\n", with: "\r\n") + "\r\n\r\n"
            + (parts.count > 1 ? String(parts[1]) : "")
        let connection = try await ClientBootstrap(group: streams.app.eventLoopGroup)
            .connect(host: "127.0.0.1", port: port) { channel in
                channel.eventLoop.makeCompletedFuture {
                    try NIOAsyncChannel<ByteBuffer, ByteBuffer>(wrappingChannelSynchronously: channel)
                }
            }
        return try await connection.executeThenClose { inbound, outbound in
            try await outbound.write(ByteBuffer(string: wire))
            var received = ByteBuffer()
            for try await var bytes in inbound {
                received.writeBuffer(&bytes)
                if let marker, String(buffer: received).hasSuffix(marker) { break }
            }
            let head = try #require(try HTTPMessageHead.read(from: &received))
            return RawResponse(
                status: try #require(head.status), headers: head.headers, body: String(buffer: received))
        }
    }
}

private struct RawResponse: Sendable {
    let status: Int
    let headers: HTTPHeaders
    let body: String
}

private enum SimulatedHTTP {
    static func readHead(_ stream: FlowControlledStream) async throws -> String {
        var received = ""
        while !received.contains("\r\n\r\n"), let more = try await stream.read() {
            received += String(decoding: more, as: UTF8.self)
        }
        return received
    }

    /// Answers with the request it got.
    static func echoingRequest() -> SimulatedServer {
        { stream in
            var request = try await readHead(stream)
            if request.contains("Content-Length: 5") {
                while !request.hasSuffix("hello"), let more = try await stream.read() {
                    request += String(decoding: more, as: UTF8.self)
                }
            }
            try await stream.write(
                Data("HTTP/1.1 200 OK\r\nContent-Length: \(request.utf8.count)\r\n\r\n\(request)".utf8))
        }
    }
}

extension String {
    fileprivate func dropping(_ prefix: String) -> String { hasPrefix(prefix) ? String(dropFirst(prefix.count)) : self }
}
