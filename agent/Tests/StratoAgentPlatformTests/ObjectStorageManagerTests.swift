import Foundation
import Logging
import NIOCore
import NIOPosix
import StratoShared
import Synchronization
import Testing

@testable import StratoAgentCore

/// Answers as a Ceph Object Gateway 20.2.6 does.
final class ScriptedGateway: ObjectGatewayTransport {
    struct Script {
        var server: String? = "Ceph Object Gateway (tentacle)"
        var user = (
            200,
            #"{"user_id":"strato","caps":[{"type":"accounts","perm":"*"},{"type":"buckets","perm":"*"},{"type":"info","perm":"read"},{"type":"users","perm":"*"}]}"#
        )
        /// Takes the place of what `accounts` says.
        var account: (Int, String)?
        var cluster = "cluster-1"
        var accounts: [String: Account] = [:]
        var refusesAccounts = false
        var root = (
            200,
            #"<?xml version="1.0" encoding="UTF-8"?><ListAllMyBucketsResult><Buckets></Buckets></ListAllMyBucketsResult>"#
        )
        var failure: ObjectGatewayError?
    }

    struct Account: Equatable {
        var tenant: String
        var name: String
        var maxSize: Int64 = -1

        func json(_ id: String) -> String {
            #"{"id":"\#(id)","tenant":"\#(tenant)","name":"\#(name)","quota":{"enabled":\#(maxSize >= 0),"#
                + #""max_size":\#(maxSize),"max_objects":-1}}"#
        }
    }

    let script: Mutex<Script>
    let requests = Mutex<[ObjectGatewayHTTPRequest]>([])

    init(_ change: (inout Script) -> Void = { _ in }) {
        var script = Script()
        change(&script)
        self.script = Mutex(script)
    }

    func send(_ request: ObjectGatewayHTTPRequest) async throws -> ObjectGatewayHTTPResponse {
        requests.withLock { $0.append(request) }
        let script = script.withLock { $0 }
        if let failure = script.failure { throw failure }
        let (status, body) =
            request.url.contains("uid=")
            // Nobody made users for the accounts.
            ? (404, #"{"Code":"NoSuchUser"}"#)
            : request.url.contains("/admin/user")
                ? script.user
                : request.url.contains("/admin/info")
                    ? (200, #"{"info":{"storage_backends":[{"name":"rados","cluster_id":"\#(script.cluster)"}]}}"#)
                    : request.url.contains("/admin/account")
                        ? script.account ?? self.script.withLock { Self.account(request, &$0) } : script.root
        return ObjectGatewayHTTPResponse(status: status, server: script.server, body: Data(body.utf8))
    }

    private static func account(_ request: ObjectGatewayHTTPRequest, _ script: inout Script) -> (Int, String) {
        let items = URLComponents(string: request.url)?.queryItems ?? []
        let query = Dictionary(uniqueKeysWithValues: items.map { ($0.name, $0.value ?? "") })
        let id = query["id"] ?? ""
        if request.method != "GET", script.refusesAccounts { return (500, #"{"Code":"InternalError"}"#) }
        switch request.method {
        case "POST": script.accounts[id] = Account(tenant: query["tenant"] ?? "", name: query["name"] ?? "")
        case "PUT": script.accounts[id]?.maxSize = Int64(query["max-size"] ?? "") ?? -1
        case "DELETE":
            return script.accounts.removeValue(forKey: id) == nil ? (404, #"{"Code":"NoSuchKey"}"#) : (200, "")
        default: break
        }
        return script.accounts[id].map { (200, $0.json(id)) } ?? (404, #"{"Code":"NoSuchKey"}"#)
    }

    /// The changes that were asked for, without the looks.
    var changes: [String] { requests.withLock { $0.map(\.method).filter { $0 != "GET" } } }

    func close() async {}
}

extension ObjectStorageManager {
    init(_ gateway: any ObjectGatewayTransport, clock: ManualClock) {
        self.init(makeTransport: { _ in gateway }, now: { clock.now }, logger: Logger(label: "test"))
    }
}

@Suite("Managing a site's object storage gateway")
struct ObjectStorageManagerTests {
    private let clock = ManualClock()
    private let desired = DesiredObjectStorage(
        gatewayId: UUID(), generation: 3, endpoint: "https://s3.example.com", adminEndpoint: "http://10.0.0.9:7480",
        accessKey: "AK", secretKey: "very-secret")

    private func outcome(_ change: (inout ScriptedGateway.Script) -> Void) async throws -> ObservedObjectStorage {
        let manager = ObjectStorageManager(ScriptedGateway(change), clock: clock)
        await manager.apply(desired)
        await manager.settle()
        let observed = try #require(await manager.observed)
        await manager.stop()
        return observed
    }

    @Test("A gateway that works is reported with its release, and looked at once a minute")
    func healthy() async throws {
        let gateway = ScriptedGateway()
        let manager = ObjectStorageManager(gateway, clock: clock)
        await manager.apply(desired)
        await manager.settle()
        let observed = try #require(await manager.observed)
        #expect((observed.gatewayID, observed.generation) == (desired.gatewayID, 3))
        #expect(observed.release == "tentacle")
        #expect(!observed.hasLastError)
        let requests = gateway.requests.withLock { $0 }
        #expect(requests.map(\.url).contains("https://s3.example.com/"))
        #expect(requests.first { $0.url == "https://s3.example.com/" }?.headers["authorization"] == nil)
        #expect(requests[0].headers["host"] == "10.0.0.9:7480")
        #expect(!"\(requests)".contains("very-secret"))

        await manager.apply(desired)
        await manager.settle()
        #expect(gateway.requests.withLock { $0.count } == 4)
        clock.advance(by: .seconds(61))
        await manager.apply(desired)
        await manager.settle()
        #expect(gateway.requests.withLock { $0.count } == 8)

        await manager.apply(nil)
        #expect(await manager.observed == nil)
        await manager.stop()
    }

    @Test("Each thing that can be wrong with a gateway has its own explanation")
    func problems() async throws {
        #expect(
            try await outcome { $0.user = (403, #"{"Code":"InvalidAccessKeyId"}"#) }.lastError
                == ObjectGatewayError.unknownAccessKey.description)
        #expect(
            try await outcome { $0.user = (403, #"{"Code":"SignatureDoesNotMatch"}"#) }.lastError
                == ObjectGatewayError.wrongSecretKey.description)
        #expect(
            try await outcome { $0.user = (403, #"{"Code":"AccessDenied"}"#) }.lastError
                .contains("accounts=*;buckets=read;info=read;users=*"))
        #expect(
            try await outcome {
                $0.user = (403, #"{"Code":"AccessDenied"}"#)
                $0.root = (403, "<Error><Code>AccessDenied</Code></Error>")
            }.lastError == ObjectGatewayError.unknownKeys.description)
        #expect(
            try await outcome {
                $0.user = (200, #"{"caps":[{"type":"users","perm":"*"},{"type":"buckets","perm":"read"}]}"#)
            }
            .lastError.contains("accounts=*;info=read"))
        #expect(try await outcome { $0.server = "Ceph Object Gateway (reef)" }.lastError.contains("'reef'"))
        #expect(
            try await outcome {
                $0.server = nil
                $0.account = (405, #"{"Code":"MethodNotAllowed"}"#)
            }.lastError.contains("older release"))
        #expect(
            try await outcome { $0.root = (404, "<Error><Code>NoSuchBucket</Code></Error>") }.lastError
                .contains("'s3.example.com' for the name of a bucket"))
        #expect(
            try await outcome {
                $0.server = "nginx"
                $0.user = (404, "<html>")
            }.lastError == "http://10.0.0.9:7480 isn't a Ceph Object Gateway")
        #expect(try await outcome { $0.root = (200, "<html>") }.lastError.contains("https://s3.example.com isn't"))
        #expect(try await outcome { $0.failure = .unreachable("no route") }.lastError.hasSuffix("no route"))
    }

    @Test("An agent that the control plane stopped talking to leaves the gateway alone")
    func lease() async throws {
        let gateway = ScriptedGateway()
        let manager = ObjectStorageManager(gateway, clock: clock)
        await manager.apply(desired)
        await manager.settle()
        #expect(await manager.observed != nil)
        clock.advance(by: ObjectStorageManager.lease)
        // Reports keep going out, and must not pass this off as news.
        #expect(await manager.observed == nil)
        await manager.followUpNow()
        await manager.settle()
        #expect(gateway.requests.withLock { $0.count } == 4)
        await manager.apply(desired)
        await manager.settle()
        #expect(gateway.requests.withLock { $0.count } == 8)
        await manager.stop()
    }

    private func account(
        _ id: String = "RGW00000000000000001", generation: Int64 = 1, bytes: Int64 = 5 << 30, isDeleted: Bool = false
    ) -> DesiredObjectAccount {
        DesiredObjectAccount(
            accountId: id, tenant: "k3mt9", name: "strato-p", generation: generation, maxBytes: bytes,
            isDeleted: isDeleted)
    }

    private func desired(_ accounts: [DesiredObjectAccount], cluster: String? = "cluster-1") -> DesiredObjectStorage {
        var desired = desired
        desired.accounts.values = accounts
        desired.optionalClusterID = cluster
        return desired
    }

    @Test("Accounts are made, resized and deleted, and one that is right is left alone")
    func accounts() async throws {
        let gateway = ScriptedGateway()
        let manager = ObjectStorageManager(gateway, clock: clock)
        func reported(_ desired: DesiredObjectStorage) async -> [ObservedObjectAccount]? {
            await manager.apply(desired)
            await manager.settle()
            return await manager.observed?.accounts.values
        }
        let id = account().accountID
        #expect(await reported(desired([account()])) == [ObservedObjectAccount(accountId: id, generation: 1)])
        #expect(await manager.observed?.clusterID == "cluster-1")
        #expect(
            gateway.script.withLock { $0.accounts[id] }
                == .init(tenant: "k3mt9", name: "strato-p", maxSize: 5 << 30))
        #expect(gateway.changes == ["POST", "PUT"])

        // A minute later nothing is looked up again.
        clock.advance(by: .seconds(61))
        let count = gateway.requests.withLock { $0.count }
        _ = await reported(desired([account()], cluster: "cluster-1"))
        #expect(gateway.requests.withLock { $0.count } == count + 4)

        _ = await reported(desired([account(generation: 2, bytes: 1 << 30)]))
        #expect(gateway.script.withLock { $0.accounts[id]?.maxSize } == 1 << 30)
        #expect(gateway.changes == ["POST", "PUT", "PUT"])

        // Somebody else's change is put right after a while.
        gateway.script.withLock { $0.accounts[id]?.maxSize = -1 }
        clock.advance(by: ObjectStorageManager.accountInterval)
        _ = await reported(desired([account(generation: 2, bytes: 1 << 30)]))
        #expect(gateway.script.withLock { $0.accounts[id]?.maxSize } == 1 << 30)

        let gone = account(generation: 3, isDeleted: true)
        #expect(await reported(desired([gone])) == [ObservedObjectAccount(accountId: id, generation: 3)])
        #expect(gateway.script.withLock { $0.accounts.isEmpty })
        await manager.stop()
    }

    @Test("One account's problem is its own, and is tried again a minute later")
    func accountProblems() async throws {
        let other = "RGW00000000000000002"
        let gateway = ScriptedGateway { $0.accounts[other] = .init(tenant: "else", name: "theirs", maxSize: 1) }
        let manager = ObjectStorageManager(gateway, clock: clock)
        await manager.apply(desired([account(), account(other), account(other, isDeleted: true)]))
        await manager.settle()
        var reports = try #require(await manager.observed?.accounts.values)
        #expect(!reports[0].hasLastError)
        #expect(reports[1].lastError.contains("didn't make"))
        #expect(reports[2].lastError.contains("didn't make"))
        #expect(gateway.script.withLock { $0.accounts[other] } == .init(tenant: "else", name: "theirs", maxSize: 1))
        #expect(await manager.observed?.hasLastError == false)

        gateway.script.withLock { $0.refusesAccounts = true }
        let bigger = desired([account(generation: 2, bytes: 9 << 30)])
        await manager.apply(bigger)
        await manager.settle()
        reports = try #require(await manager.observed?.accounts.values)
        #expect(reports[0].lastError.contains("InternalError"))
        gateway.script.withLock { $0.refusesAccounts = false }
        clock.advance(by: .seconds(61))
        await manager.apply(bigger)
        await manager.settle()
        #expect(await manager.observed?.accounts.values.first?.hasLastError == false)
        await manager.stop()
    }

    @Test("No account is made before the control plane knows the gateway's cluster")
    func unknownCluster() async throws {
        let gateway = ScriptedGateway()
        let manager = ObjectStorageManager(gateway, clock: clock)
        await manager.apply(desired([account()], cluster: nil))
        await manager.settle()
        #expect(await manager.observed?.clusterID == "cluster-1")
        #expect(await manager.observed?.accounts.values.isEmpty == true)
        #expect(gateway.changes.isEmpty)
        // The answer doesn't have to wait for the next minute.
        await manager.apply(desired([account()]))
        await manager.settle()
        #expect(await manager.observed?.accounts.values.count == 1)
        #expect(gateway.changes == ["POST", "PUT"])
        await manager.stop()
    }

    @Test("A gateway of another cluster gets no accounts")
    func otherCluster() async throws {
        let gateway = ScriptedGateway { $0.cluster = "cluster-2" }
        let manager = ObjectStorageManager(gateway, clock: clock)
        await manager.apply(desired([account()], cluster: "cluster-1"))
        await manager.settle()
        #expect(await manager.observed?.lastError.contains("another Ceph cluster, cluster-2") == true)
        #expect(gateway.changes.isEmpty)
        await manager.stop()
    }

    @Test("Polls that bring nothing new keep an agent on the gateway")
    func renewal() async throws {
        let gateway = ScriptedGateway()
        let manager = ObjectStorageManager(gateway, clock: clock)
        // Nothing to renew before the first sync.
        await manager.renew(at: clock.now)
        await manager.apply(desired)
        await manager.settle()
        for looks in 2...6 {
            clock.advance(by: .seconds(61))
            await manager.renew(at: clock.now)
            await manager.settle()
            #expect(gateway.requests.withLock { $0.count } == 4 * looks)
            #expect(await manager.observed != nil)
        }
        // One that had to wait counts from when it was heard.
        let heardAt = clock.now
        clock.advance(by: ObjectStorageManager.lease)
        await manager.renew(at: heardAt)
        await manager.settle()
        #expect(gateway.requests.withLock { $0.count } == 24)
        #expect(await manager.observed == nil)
        await manager.stop()
    }

    @Test("A sync that had to wait counts from when it arrived")
    func lateSync() async throws {
        let gateway = ScriptedGateway()
        let manager = ObjectStorageManager(gateway, clock: clock)
        let heardAt = clock.now
        clock.advance(by: ObjectStorageManager.lease)
        await manager.apply(desired, heardAt: heardAt)
        await manager.settle()
        #expect(gateway.requests.withLock { $0.isEmpty })
        // The next one is on time.
        await manager.apply(desired)
        await manager.settle()
        #expect(gateway.requests.withLock { $0.count } == 4)
        await manager.stop()
    }

    @Test("Signatures match the example in Amazon's documentation")
    func signature() {
        let signature = AWSRequestSignature(
            credentials: S3Credentials(
                accessKey: "AKIAIOSFODNN7EXAMPLE", secretKey: "wJalrXUtnFEMI/K7MDENG/bPxRfiCYEXAMPLEKEY"))
        let headers = signature.headers(
            method: "GET", host: "examplebucket.s3.amazonaws.com", path: "/", query: ["max-keys": "2", "prefix": "J"],
            body: Data(), at: Date(timeIntervalSince1970: 1_369_353_600))
        #expect(headers["x-amz-date"] == "20130524T000000Z")
        #expect(
            headers["authorization"]?.hasSuffix(
                "Signature=34b48302e7b5fa45bde8084f4b7868a86f0a534bc59db6670ed5711ef69dc6f7") == true)
        #expect(AWSRequestSignature.queryString(["quota": "", "uid": "org$a b"]) == "quota=&uid=org%24a%20b")
    }
}

@Suite("Requests to a gateway")
struct ObjectGatewayTransportTests {
    /// Answers every request, except that it closes the connection instead of
    /// answering the numbers in `drops`.
    private final class Dropping: ChannelInboundHandler, Sendable {
        typealias InboundIn = ByteBuffer
        typealias OutboundOut = ByteBuffer
        let drops: Set<Int>
        let requests = Mutex(0)

        init(drops: Set<Int>) { self.drops = drops }

        func channelRead(context: ChannelHandlerContext, data: NIOAny) {
            let number = requests.withLock {
                $0 += 1
                return $0
            }
            guard !drops.contains(number) else { return context.close(promise: nil) }
            let answer = ByteBuffer(string: "HTTP/1.1 200 OK\r\ncontent-length: 2\r\n\r\nok")
            context.writeAndFlush(wrapOutboundOut(answer), promise: nil)
        }
    }

    @Test("A request whose connection was closed is sent once more, not for ever")
    func closedConnection() async throws {
        let gateway = Dropping(drops: [2, 4, 5])
        let listener = try await ServerBootstrap(group: .singletonMultiThreadedEventLoopGroup)
            .childChannelInitializer { $0.pipeline.addHandler(gateway) }
            .bind(host: "127.0.0.1", port: 0).get()
        let port = try #require(listener.localAddress?.port)
        let transport = try HTTPObjectGatewayTransport(caCertificates: nil)
        func send() async throws -> Int {
            try await transport.send(
                ObjectGatewayHTTPRequest(method: "GET", url: "http://127.0.0.1:\(port)/", headers: [:], body: Data())
            ).status
        }
        #expect(try await send() == 200)
        #expect(try await send() == 200)
        #expect(gateway.requests.withLock { $0 } == 3)
        await #expect(throws: ObjectGatewayError.self) { _ = try await send() }
        #expect(gateway.requests.withLock { $0 } == 5)
        await transport.close()
        try await listener.close().get()
    }
}

/// Runs against a real gateway. `STRATO_TEST_RGW` holds its URL, and an
/// administrator's access key and secret key, separated by spaces.
@Suite("Ceph Object Gateway", .serialized, .enabled(if: RealGateway.settings != nil))
struct RealObjectGatewayTests {
    @Test("Checking a real gateway")
    func check() async throws {
        let gateway = try RealGateway()
        #expect(try await gateway.client().check() != nil)
        for (client, reason) in [
            (try gateway.client(secretKey: "nonsense"), ObjectGatewayError.wrongSecretKey),
            (try gateway.client(accessKey: "nobody"), .unknownAccessKey),
        ] {
            let error = await #expect(throws: ObjectGatewayError.self) { _ = try await client.check() }
            // With `rgw_s3_auth_use_sts`, it doesn't tell the two apart.
            #expect(error == reason || error == .unknownKeys)
        }
        await #expect(throws: ObjectGatewayError.self) {
            _ = try await gateway.client(endpoint: "http://127.0.0.1:1").check()
        }
        // It knows itself by its address and by its own name only.
        await #expect(throws: ObjectGatewayError.unknownEndpointName("localhost")) {
            _ = try await gateway.client(endpoint: gateway.url.replacing("127.0.0.1", with: "localhost")).check()
        }
        await gateway.transport.close()
    }

    @Test("An account of a real gateway, from its making to its end")
    func account() async throws {
        let gateway = try RealGateway()
        let client = gateway.client()
        #expect(try await !client.clusterID().isEmpty)
        var account = DesiredObjectAccount(
            accountId: "RGW9" + String(Int.random(in: 1_000_000_000_000_000...9_999_999_999_999_999)),
            tenant: "stratotest", name: "strato-\(UUID().uuidString.lowercased())-000001", generation: 1,
            maxBytes: 5 << 30, isDeleted: false)
        try await client.realize(account)
        try await client.realize(account)
        account.maxBytes = 3 << 30
        try await client.realize(account)
        let shown = try await client.admin("GET", "/account", ["id": account.accountID])
        #expect(String(decoding: shown.body, as: UTF8.self).contains(#""max_size":\#(3 << 30),"#))

        var foreign = account
        foreign.name = "other"
        await #expect(throws: ObjectGatewayError.foreignAccount(account.accountID)) {
            try await client.realize(foreign)
        }
        account.isDeleted = true
        try await client.realize(account)
        try await client.realize(account)
        #expect(try await client.admin("GET", "/account", ["id": account.accountID]).status == 404)
        await gateway.transport.close()
    }
}

struct RealGateway {
    static let settings = ProcessInfo.processInfo.environment["STRATO_TEST_RGW"]?.split(separator: " ").map(String.init)

    let url: String
    let administrator: S3Credentials
    let transport: any ObjectGatewayTransport

    init() throws {
        let settings = try #require(Self.settings)
        url = settings[0]
        administrator = S3Credentials(accessKey: settings[1], secretKey: settings[2])
        transport = try HTTPObjectGatewayTransport(caCertificates: nil)
    }

    func client(endpoint: String? = nil, accessKey: String? = nil, secretKey: String? = nil) -> ObjectGatewayClient {
        ObjectGatewayClient(
            endpoint: endpoint ?? url, adminEndpoint: url,
            administrator: S3Credentials(
                accessKey: accessKey ?? administrator.accessKey, secretKey: secretKey ?? administrator.secretKey),
            transport: transport)
    }

    /// An account that is gone afterwards.
    static func withAccount(
        _ test: (RealGateway, ObjectGatewayClient, DesiredObjectAccount, S3Credentials) async throws -> Void
    ) async throws {
        let gateway = try RealGateway()
        do {
            try await gateway.withAccount(test)
        } catch {
            // One that is left open ends the whole test run.
            await gateway.transport.close()
            throw error
        }
        await gateway.transport.close()
    }

    private func withAccount(
        _ test: (RealGateway, ObjectGatewayClient, DesiredObjectAccount, S3Credentials) async throws -> Void
    ) async throws {
        let client = client()
        var account = DesiredObjectAccount(
            accountId: "RGW8" + String(Int.random(in: 1_000_000_000_000_000...9_999_999_999_999_999)),
            tenant: "stratotest", name: "strato-\(UUID().uuidString.lowercased())-000001", generation: 1,
            maxBytes: 1 << 30, isDeleted: false)
        try await client.realize(account)
        let manager = try await client.manager(of: account)
        #expect(try await client.manager(of: account).accessKey == manager.accessKey)
        try await test(self, client, account, manager)
        account.isDeleted = true
        try await client.realize(account)
        #expect(try await client.admin("GET", "/account", ["id": account.accountID]).status == 404)
    }
}

extension ObjectStorageManager {
    /// A sync that arrived just now.
    func apply(_ desired: DesiredObjectStorage?) { apply(desired, heardAt: now()) }
}
