import AppTestSupport
import Foundation
import Testing
import Vapor
import VaporTesting

@testable import App

@Suite("Double fire", .postgresFixture)
struct DoubleFireTests {
    /// The seeded hosts are as alive as when the world was made.
    static let alive = """
        UPDATE agents SET last_heartbeat = now(), dependency_observations_received_at = now(),
          dependency_observations = ARRAY(
            SELECT jsonb_set(o::jsonb, '{checkedAt}', to_jsonb(extract(epoch FROM now()) - 978307200))
            FROM unnest(dependency_observations) o)
        WHERE name <> 'deadhost';
        UPDATE storage_devices SET last_seen_at = now();
        UPDATE vm_exec_sessions SET expires_at = now() + interval '2 minutes'
        """

    @Test("A write that is fired twice at once behaves like two writes in a row", arguments: DoubleFireRequest.selected)
    func writes(_ request: DoubleFireRequest) async throws {
        let world = try await DoubleFireWorld.shared()
        let call = Self.call(request, in: world)
        let before = [Self.alive, request.before.map(world.fill)].compactMap(\.self)

        let sequential = try await DoubleFire.run(.sequential, world: world, before: before, call)
        let first = try #require(sequential.responses.first)
        try #require((200..<300).contains(first.status), "a single call failed: \(first.status) \(first.body)")

        let simultaneous = try await DoubleFire.run(.simultaneous, world: world, before: before, call)
        let differences = DoubleFireDiff.between(sequential.rows, simultaneous.rows, world: world)
        let repeats = DoubleFireDiff.between(sequential.rowsAfterFirst, sequential.rows, world: world)
        DoubleFire.report(
            "DF|\(request.testDescription)|seq \(sequential.statuses)|sim \(simultaneous.statuses)"
                + "|met \(simultaneous.met)|skew \(simultaneous.skew)|repeat \(repeats.keys.sorted())"
                + "|race \(differences.keys.sorted())")
        #expect(
            repeats.isEmpty == (request.repeats == nil),
            "What a second call in a row adds is not what the case says: \(repeats.keys.sorted())")
        if world.takesKey(request) {
            // With a key, two calls have to leave exactly what one call leaves.
            let keyed = Self.call(request, in: world, key: "double-fire")
            let twice = try await DoubleFire.run(.sequential, world: world, before: before, keyed)
            let together = try await DoubleFire.run(.simultaneous, world: world, before: before, keyed)
            for (shape, outcome) in [("in a row", twice), ("at once", together)] {
                let extra = DoubleFireDiff.between(sequential.rowsAfterFirst, outcome.rows, world: world)
                DoubleFire.report("DF-KEY|\(request.line)|\(shape)|\(outcome.statuses)|\(extra.keys.sorted())")
                #expect(outcome.statuses.allSatisfy { (200..<300).contains($0) || $0 == 409 }, "with a key, \(shape)")
                for (table, difference) in extra {
                    Issue.record("with a key, \(shape), \(table): \(difference)")
                }
            }
        }
        for reply in simultaneous.responses where reply.status >= 500 {
            Issue.record("\(reply.status) \(reply.body.prefix(400))")
        }
        for (table, difference) in differences.sorted(by: { $0.key < $1.key }) {
            Issue.record("\(table): \(difference)")
        }
    }

    @Test("Every write endpoint is fired, or says why not")
    func coverage() async throws {
        try await withTestApp { app in
            let writes: [HTTPMethod] = [.POST, .PUT, .PATCH, .DELETE]
            var missing: [String] = []
            for route in app.routes.all where writes.contains(route.method) {
                let line = "\(route.method) /\(route.path.map(\.description).joined(separator: "/"))"
                let fired = DoubleFireRequest.all.contains { $0.matches(route) }
                let excused = DoubleFireRequest.excused[line] != nil
                if fired == excused { missing.append(fired ? "\(line) is excused and fired" : line) }
            }
            #expect(missing.isEmpty, "\(missing.sorted().joined(separator: "\n"))")
        }
    }

    static func call(_ request: DoubleFireRequest, in world: DoubleFireWorld, key: String? = nil) -> DoubleFire.Call {
        { app in
            var reply: DoubleFire.Reply?
            var cookies: HTTPCookies?
            if let session = request.session {
                cookies = try await signIn(UUID(uuidString: world.fill(session))!, on: app)
            }
            // Only a request from a socket can show a proxy's client certificate.
            let tester = try app.testing(method: request.agent == nil ? .inMemory : .running(port: 0))
            try await tester.test(request.method, world.fill(request.path)) { req in
                req.headers.cookie = cookies
                if let agent = request.agent {
                    req.headers.add(
                        name: "X-Forwarded-Client-Cert", value: "URI=spiffe://strato.local/agent/\(agent)")
                }
                if let token = request.token {
                    req.headers.bearerAuthorization = BearerAuthorization(token: world.fill(token))
                }
                if let key { req.headers.replaceOrAdd(name: "Idempotency-Key", value: key) }
                for (name, value) in request.headers { req.headers.replaceOrAdd(name: name, value: world.fill(value)) }
                if let body = request.body {
                    req.headers.contentType = request.type
                    req.body = ByteBuffer(string: world.fill(body))
                }
            } afterResponse: { res in
                reply = DoubleFire.Reply(status: res.status.code, body: res.body.string)
            }
            return try #require(reply)
        }
    }

    /// A browser session of the user on this replica.
    private static func signIn(_ userID: UUID, on app: Application) async throws -> HTTPCookies {
        let user = try #require(try await User.find(userID, on: app.db))
        var data = SessionData()
        data["_UserSession"] = userID.uuidString
        data[UserSecurityMiddleware.sessionEpochKey] = String(user.sessionEpoch)
        let session = try await app.sessions.driver.createSession(
            data, for: Request(application: app, on: app.eventLoopGroup.any())
        ).get()
        var cookies = HTTPCookies()
        cookies["vapor-session"] = HTTPCookies.Value(string: session.string)
        return cookies
    }
}

/// Compares the rows two runs left behind, ignoring what is random in both.
enum DoubleFireDiff {
    private static let uuid = try! NSRegularExpression(
        pattern: "[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}")
    private static let time = try! NSRegularExpression(
        pattern: #"\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d(\.\d+)?([+-]\d\d:\d\d|Z)?"#)
    private static let checked = try! NSRegularExpression(pattern: #""[a-zA-Z]+At(Ms)?": [\d.]+"#)
    /// Networks without an IPv6 range get a random one.
    private static let privateRange = try! NSRegularExpression(pattern: #""fd[0-9a-f]*:[0-9a-f:]*(/64)?""#)
    /// Accounts on an S3 gateway.
    private static let account = try! NSRegularExpression(pattern: #"RGW\d{17}"#)
    private static let accessKey = try! NSRegularExpression(pattern: #""ST[A-Z0-9]{18}""#)
    /// A Ceph plan lists its clients in the order of their random names.
    private static let clients = try! NSRegularExpression(pattern: #""clients": \[\{[^\[\]]*\}\]"#)
    private static let secretColumns = try! NSRegularExpression(
        pattern:
            #""([a-z_]*(hash|token|secret|prefix|mac_address|code|storage_path|payload|digest|public_key|challenge|encrypted_value|last_polled_at|traceparent)[a-z_]*)": ("(\\.|[^"\\])*"|null)"#
    )

    /// The next number of a sequence, which the request that lost may have taken
    /// first.
    private static let siteEpoch = try! NSRegularExpression(pattern: #""network_controller_epoch": \d+"#)

    static func between(
        _ first: [String: [String]], _ second: [String: [String]], world: DoubleFireWorld
    ) -> [String: String] {
        let known = Set(world.values.values.map { $0.lowercased() })
        var result: [String: String] = [:]
        for table in Set(first.keys).union(second.keys) {
            let left = (first[table] ?? []).map { normalize($0, known: known) }.sorted()
            let right = (second[table] ?? []).map { normalize($0, known: known) }.sorted()
            guard left != right else { continue }
            let difference = right.difference(from: left)
            let lines = difference.map { change -> String in
                switch change {
                case .insert(_, let row, _): "+ \(row)"
                case .remove(_, let row, _): "- \(row)"
                }
            }
            result[table] = "\(left.count) rows, then \(right.count)\n" + lines.joined(separator: "\n")
        }
        return result
    }

    static func normalize(_ row: String, known: Set<String>) -> String {
        var text = replace(time, in: row) { _ in "<time>" }
        text = replace(checked, in: text) { _ in "<time>" }
        text = replace(privateRange, in: text) { _ in "<range>" }
        text = replace(siteEpoch, in: text) { _ in "\"network_controller_epoch\": <number>" }
        text = replace(account, in: text) { _ in "<account>" }
        text = replace(accessKey, in: text) { _ in "<accessKey>" }
        text = replace(uuid, in: text) { known.contains($0.lowercased()) ? $0.lowercased() : "<id>" }
        text = replace(clients, in: text) { list in
            list.dropFirst(#""clients": [{"#.count).dropLast(2).components(separatedBy: "}, {").sorted().joined(
                separator: "}, {")
        }
        return replace(secretColumns, in: text) { match in
            match.hasSuffix("null") && !match.hasPrefix("\"last_polled_at")
                ? match : "\(match.prefix { $0 != ":" }): <secret>"
        }
    }

    private static func replace(
        _ regex: NSRegularExpression, in text: String, _ transform: (String) -> String
    ) -> String {
        let source = text as NSString
        var result = ""
        var end = 0
        for match in regex.matches(in: text, range: NSRange(location: 0, length: source.length)) {
            result += source.substring(with: NSRange(location: end, length: match.range.location - end))
            result += transform(source.substring(with: match.range))
            end = match.range.location + match.range.length
        }
        return result + source.substring(from: end)
    }
}
