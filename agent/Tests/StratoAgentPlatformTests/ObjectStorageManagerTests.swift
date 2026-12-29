import Foundation
import Logging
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
            #"{"user_id":"strato","caps":[{"type":"accounts","perm":"*"},{"type":"buckets","perm":"*"},{"type":"users","perm":"*"}]}"#
        )
        var account = (404, #"{"Code":"NoSuchKey","Message":"","RequestId":"tx","HostId":"h"}"#)
        var root = (
            200,
            #"<?xml version="1.0" encoding="UTF-8"?><ListAllMyBucketsResult><Buckets></Buckets></ListAllMyBucketsResult>"#
        )
        var failure: ObjectGatewayError?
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
            request.url.contains("/admin/user")
            ? script.user
            : request.url.contains("/admin/account") ? script.account : script.root
        return ObjectGatewayHTTPResponse(status: status, server: script.server, body: Data(body.utf8))
    }

    func close() async {}
}

@Suite("Managing a site's object storage gateway")
struct ObjectStorageManagerTests {
    private let clock = ManualClock()
    private let desired = DesiredObjectStorage(
        gatewayId: UUID(), generation: 3, endpoint: "https://s3.example.com", adminEndpoint: "http://10.0.0.9:7480",
        accessKey: "AK", secretKey: "very-secret")

    private func manager(_ gateway: ScriptedGateway) -> ObjectStorageManager {
        ObjectStorageManager(
            makeTransport: { _ in gateway }, now: { [clock] in clock.now }, logger: Logger(label: "test"))
    }

    private func outcome(_ change: (inout ScriptedGateway.Script) -> Void) async throws -> ObservedObjectStorage {
        let manager = manager(ScriptedGateway(change))
        await manager.apply(desired)
        await manager.settle()
        let observed = try #require(await manager.observed)
        await manager.stop()
        return observed
    }

    @Test("A gateway that works is reported with its release, and looked at once a minute")
    func healthy() async throws {
        let gateway = ScriptedGateway()
        let manager = manager(gateway)
        await manager.apply(desired)
        await manager.settle()
        let observed = try #require(await manager.observed)
        #expect((observed.gatewayID, observed.generation) == (desired.gatewayID, 3))
        #expect(observed.release == "tentacle")
        #expect(!observed.hasLastError)
        let requests = gateway.requests.withLock { $0 }
        #expect(requests.map(\.url).last == "https://s3.example.com/")
        #expect(requests.last?.headers["authorization"] == nil)
        #expect(requests[0].headers["host"] == "10.0.0.9:7480")
        #expect(!"\(requests)".contains("very-secret"))

        await manager.apply(desired)
        await manager.settle()
        #expect(gateway.requests.withLock { $0.count } == 3)
        clock.advance(by: .seconds(61))
        await manager.apply(desired)
        await manager.settle()
        #expect(gateway.requests.withLock { $0.count } == 6)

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
                .contains("accounts=*;buckets=*;users=*"))
        #expect(
            try await outcome {
                $0.user = (200, #"{"caps":[{"type":"users","perm":"*"},{"type":"buckets","perm":"read"}]}"#)
            }
            .lastError.contains("accounts=*;buckets=*"))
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
        let manager = manager(gateway)
        await manager.apply(desired)
        await manager.settle()
        #expect(await manager.observed != nil)
        clock.advance(by: ObjectStorageManager.lease)
        // Reports keep going out, and must not pass this off as news.
        #expect(await manager.observed == nil)
        await manager.followUpNow()
        await manager.settle()
        #expect(gateway.requests.withLock { $0.count } == 3)
        await manager.apply(desired)
        await manager.settle()
        #expect(gateway.requests.withLock { $0.count } == 6)
        await manager.stop()
    }

    @Test("Polls that bring nothing new keep an agent on the gateway")
    func renewal() async throws {
        let gateway = ScriptedGateway()
        let manager = manager(gateway)
        // Nothing to renew before the first sync.
        await manager.renew(at: clock.now)
        await manager.apply(desired)
        await manager.settle()
        for looks in 2...6 {
            clock.advance(by: .seconds(61))
            await manager.renew(at: clock.now)
            await manager.settle()
            #expect(gateway.requests.withLock { $0.count } == 3 * looks)
            #expect(await manager.observed != nil)
        }
        // One that had to wait counts from when it was heard.
        let heardAt = clock.now
        clock.advance(by: ObjectStorageManager.lease)
        await manager.renew(at: heardAt)
        await manager.settle()
        #expect(gateway.requests.withLock { $0.count } == 18)
        #expect(await manager.observed == nil)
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

/// Runs against a real gateway. `STRATO_TEST_RGW` holds its URL, and an
/// administrator's access key and secret key, separated by spaces.
@Suite("Ceph Object Gateway", .serialized, .enabled(if: RealGateway.settings != nil))
struct RealObjectGatewayTests {
    @Test("Checking a real gateway")
    func check() async throws {
        let gateway = try RealGateway()
        #expect(try await gateway.client().check() != nil)
        await #expect(throws: ObjectGatewayError.wrongSecretKey) {
            _ = try await gateway.client(secretKey: "nonsense").check()
        }
        await #expect(throws: ObjectGatewayError.unknownAccessKey) {
            _ = try await gateway.client(accessKey: "nobody").check()
        }
        await #expect(throws: ObjectGatewayError.self) {
            _ = try await gateway.client(endpoint: "http://127.0.0.1:1").check()
        }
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
}
