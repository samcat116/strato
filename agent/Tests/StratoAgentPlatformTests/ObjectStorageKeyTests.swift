import Foundation
import Logging
import StratoShared
import Synchronization
import Testing

@testable import StratoAgentCore

@Suite("Managing projects' access keys")
struct ObjectStorageKeyTests {
    private let clock = ManualClock()
    private let id = UUID()
    private var user: String { "k3mt9$key-\(id.uuidString.lowercased())" }

    private func manager(_ gateway: BucketGateway) -> ObjectStorageManager {
        ObjectStorageManager(
            makeTransport: { _ in gateway }, now: { [clock] in clock.now }, logger: Logger(label: "test"))
    }

    private func key(
        generation: Int64 = 1, isDeleted: Bool = false, secret: String? = nil, writes: Bool = false,
        buckets: [String] = ["assets"], expiresAt: Date? = nil
    ) -> DesiredObjectKey {
        DesiredObjectKey(
            keyId: id, generation: generation, isDeleted: isDeleted, accessKey: "STKEY", secretKey: secret,
            writes: writes, buckets: buckets, expiresAt: expiresAt)
    }

    private static let gatewayID = UUID()

    private func report(
        _ manager: ObjectStorageManager, _ key: DesiredObjectKey, buckets: [DesiredObjectBucket] = [],
        accountDeleted: Bool = false
    ) async throws -> ObservedObjectAccount {
        await manager.apply(
            DesiredObjectStorage(
                gatewayId: Self.gatewayID, generation: 1, endpoint: "https://s3.example.com",
                adminEndpoint: "http://10.0.0.9:7480", accessKey: "AK", secretKey: "very-secret",
                clusterId: "cluster-1",
                accounts: [
                    DesiredObjectAccount(
                        accountId: "RGW00000000000000001", tenant: "k3mt9", name: "strato-p", generation: 1,
                        maxBytes: 1 << 30, isDeleted: accountDeleted, buckets: buckets, keys: [key])
                ]))
        await manager.settle()
        return try #require(await manager.observed?.accounts.values.first)
    }

    @Test("A key is made with its secret, kept without it, and revoked")
    func lifecycle() async throws {
        let gateway = BucketGateway()
        let manager = manager(gateway)
        var report = try await report(manager, key(secret: "S3CRET"))
        #expect(report.keys.values == [ObservedObjectKey(keyId: id.uuidString, generation: 1)])
        let state = gateway.state.withLock { $0 }
        let order = try #require(state.orders[user])
        #expect((order["access-key"], order["secret-key"]) == ("STKEY", "S3CRET"))
        #expect(order["account-id"] == "RGW00000000000000001")
        let policy = try #require(state.policies[user])
        #expect(policy.contains(#""arn:aws:s3::k3mt9:assets/*""#))
        #expect(!policy.contains("PutObject") && !policy.contains("Condition"))

        // Nothing has to change without the secret, nor after a while.
        let changes = gateway.state.withLock { $0.changes }
        _ = try await self.report(manager, key())
        clock.advance(by: ObjectStorageManager.accountInterval)
        _ = try await self.report(manager, key())
        #expect(gateway.state.withLock { $0.changes } == changes)

        let end = Date(timeIntervalSince1970: 1_800_000_000)
        _ = try await self.report(manager, key(generation: 2, writes: true, expiresAt: end))
        let changed = try #require(gateway.state.withLock { $0.policies }[user])
        #expect(changed.contains("s3:PutObject"))
        #expect(changed.contains(#""DateLessThan":{"aws:CurrentTime":"2027-01-15T08:00:00Z"}"#))
        for action in ["CreateBucket", "DeleteBucket", "PutBucket", "Bypass", "PutObjectAcl", "s3:*"] {
            #expect(!changed.contains(action))
        }

        // Its last bucket is gone.
        _ = try await self.report(manager, key(generation: 3, buckets: []))
        #expect(gateway.state.withLock { $0.policies.isEmpty })

        report = try await self.report(manager, key(generation: 4, isDeleted: true))
        #expect(report.keys.values == [ObservedObjectKey(keyId: id.uuidString, generation: 4)])
        #expect(!gateway.state.withLock { $0.users }.contains(user))
        await manager.stop()
    }

    @Test("A key that the gateway lost isn't made again without its secret")
    func lost() async throws {
        let gateway = BucketGateway()
        let manager = manager(gateway)
        let report = try await report(manager, key())
        #expect(report.keys.values.first?.lastError.contains("Revoke it and make another one") == true)
        #expect(gateway.state.withLock { $0.policies.isEmpty })
        await manager.stop()
    }

    @Test("No bucket is made while a key may still name an earlier one")
    func keysFirst() async throws {
        let gateway = BucketGateway()
        let manager = manager(gateway)
        let bucket = DesiredObjectBucket(bucketId: UUID(), name: "assets", generation: 1)
        var report = try await report(manager, key(), buckets: [bucket])
        #expect(report.buckets.values.first?.lastError.contains("waits until all") == true)
        #expect(gateway.state.withLock { $0.buckets.isEmpty })
        report = try await self.report(manager, key(generation: 2, isDeleted: true), buckets: [bucket])
        #expect(report.buckets.values.first?.hasLastError == false)
        #expect(gateway.state.withLock { $0.buckets.count } == 1)
        await manager.stop()
    }

    @Test("The keys of an account go before the account does")
    func accountDeleted() async throws {
        let gateway = BucketGateway()
        let manager = manager(gateway)
        _ = try await report(manager, key(secret: "S3CRET"))
        let report = try await report(manager, key(generation: 2, isDeleted: true), accountDeleted: true)
        #expect(!report.hasLastError)
        #expect(report.keys.values == [ObservedObjectKey(keyId: id.uuidString, generation: 2)])
        #expect(gateway.state.withLock { $0.users.isEmpty })
        await manager.stop()
    }
}

@Suite("Access keys on a Ceph Object Gateway", .serialized, .enabled(if: RealGateway.settings != nil))
struct RealKeyTests {
    @Test("A key opens its bucket as far as it should, until it ends")
    func access() async throws {
        try await RealGateway.withAccount { _, client, account, manager in
            func bucket() -> DesiredObjectBucket {
                DesiredObjectBucket(bucketId: UUID(), name: "b-\(UUID().uuidString.lowercased())", generation: 1)
            }
            var buckets = [bucket(), bucket()]
            for bucket in buckets { try await client.realize(bucket, in: account, as: manager) }
            let own = "/\(buckets[0].name)"
            let other = "/\(buckets[1].name)"
            let credentials = S3Credentials(
                accessKey: "ST" + String(UUID().uuidString.replacing("-", with: "").prefix(18)),
                secretKey: UUID().uuidString)
            func status(
                _ method: String, _ path: String, _ query: [String: String] = [:], as user: S3Credentials? = nil
            ) async throws -> Int {
                try await client.signed(
                    method, at: client.endpoint, path: path, query: query,
                    body: Data(method == "PUT" ? "x".utf8 : "".utf8),
                    credentials: user ?? credentials
                ).status
            }
            for bucket in [own, other] { #expect(try await status("PUT", bucket + "/a", as: manager) == 200) }

            let id = UUID()
            func realize(
                secret: String? = nil, writes: Bool = true, expiresAt: Date? = nil
            ) async throws -> DesiredObjectKey {
                let key = DesiredObjectKey(
                    keyId: id, generation: 1, accessKey: credentials.accessKey, secretKey: secret, writes: writes,
                    buckets: [buckets[0].name], expiresAt: expiresAt)
                try await client.realize(key, in: account, as: manager)
                return key
            }
            _ = try await realize(secret: credentials.secretKey, writes: false)
            _ = try await realize(writes: false)
            #expect(try await status("GET", own + "/a") == 200)
            #expect(try await status("GET", own) == 200)
            #expect(try await status("PUT", own + "/b") == 403)
            #expect(try await status("DELETE", own + "/a") == 403)
            #expect(try await status("GET", other + "/a") == 403)
            #expect(try await status("GET", other) == 403)

            _ = try await realize()
            #expect(try await status("PUT", own + "/b") == 200)
            #expect(try await status("DELETE", own + "/b") == 204)
            #expect(try await status("PUT", other + "/b") == 403)
            #expect(try await status("DELETE", own) == 403)
            #expect(try await status("PUT", "/b-\(UUID().uuidString.lowercased())") == 403)
            #expect(try await status("PUT", own, ["policy": ""]) == 403)
            #expect(try await status("PUT", own, ["versioning": ""]) == 403)

            _ = try await realize(expiresAt: Date().addingTimeInterval(5))
            #expect(try await status("GET", own + "/a") == 200)
            try await Task.sleep(for: .seconds(6))
            #expect(try await status("GET", own + "/a") == 403)
            let key = try await realize()
            #expect(try await status("GET", own + "/a") == 200)

            try await client.revoke(key, in: account)
            try await client.revoke(key, in: account)
            #expect(try await status("GET", own + "/a") == 403)
            await #expect(throws: ObjectGatewayError.lostKey) { _ = try await realize() }

            for index in buckets.indices {
                #expect(try await status("DELETE", "/\(buckets[index].name)/a", as: manager) == 204)
                buckets[index].isDeleted = true
                try await client.realize(buckets[index], in: account, as: manager)
            }
        }
    }
}
