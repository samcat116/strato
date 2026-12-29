import Fluent
import Foundation
import StratoShared
import Testing
import Vapor
import VaporTesting

import AppTestSupport
@testable import App

@Suite("How much is in buckets", .serialized, .postgresFixture)
struct ObjectStorageUsageTests {
    private struct ErrorBody: Content { let reason: String }

    private func account(_ space: ObjectStorageSpace) async throws -> ObjectStorageAccountResponse {
        let path =
            "/api/projects/\(try space.fixture.project.requireID())/object-storage/\(try space.fixture.site.requireID())"
        return try await space.send(.GET, path).content.decode(ObjectStorageAccountResponse.self)
    }

    private func report(
        _ space: ObjectStorageSpace, at time: Date, _ bytes: Int64, traffic: ObservedObjectAccountTraffic? = nil
    ) async throws {
        try await space.report(
            space.desired(), { $0.usage = ObservedObjectBucketUsage(bytes: bytes, objects: 3) },
            usage: ObservedObjectAccountUsage(measuredAt: time, bytes: bytes, objects: 3, traffic: traffic))
    }

    @Test("What the agent measured is shown with its time")
    func measured() async throws {
        try await withObjectStorageSpace { space in
            let made = try await space.made()
            #expect(made.usage == nil)
            try await space.report(try await space.desired())
            #expect(try await account(space).usage == nil)
            let changed = try await space.current(made.id).updatedAt

            let early = Date(timeIntervalSinceNow: -600)
            try await report(
                space, at: early, 1000, traffic: .init(requests: 5, receivedBytes: 700, sentBytes: 900))
            var usage = try #require(try await account(space).usage)
            #expect(abs(usage.measuredAt.timeIntervalSince(early)) < 1)
            #expect((usage.bytes, usage.objects, usage.isNearlyFull) == (1000, 3, false))
            let traffic = try #require(usage.recentTraffic)
            #expect((traffic.requests, traffic.receivedBytes, traffic.sentBytes) == (5, 700, 900))
            let bucket = try await space.current(made.id)
            #expect((bucket.usage?.bytes, bucket.usage?.objects) == (1000, 3))
            #expect(bucket.updatedAt == changed)

            // 80 percent of one GiB, by a clock that is an hour ahead.
            let ahead = Date(timeIntervalSinceNow: 3600)
            try await report(space, at: ahead, 858_993_460)
            usage = try #require(try await account(space).usage)
            #expect(usage.isNearlyFull && usage.recentTraffic == nil)
            #expect(usage.measuredAt < Date(timeIntervalSinceNow: 60))

            // Told again later, it isn't a newer measurement.
            try await Task.sleep(for: .seconds(1.5))
            try await report(space, at: ahead, 858_993_460)
            #expect(try await account(space).usage?.measuredAt == usage.measuredAt)

            // A late report doesn't bring back what was.
            try await report(space, at: early, 1000)
            #expect(try await account(space).usage?.bytes == 858_993_460)
            #expect(try await space.current(made.id).usage?.bytes == 858_993_460)
        }
    }

    @Test("A reservation can't become smaller than what is stored in it")
    func shrinking() async throws {
        try await withObjectStorageSpace { space in
            let path =
                "/api/projects/\(try space.fixture.project.requireID())/object-storage/"
                + "\(try space.fixture.site.requireID())"
            #expect(try await space.send(.PUT, path, #"{"reservedGB":3}"#).status == .ok)
            try await report(space, at: Date(), 2 << 30)
            let refused = try await space.send(.PUT, path, #"{"reservedGB":1}"#)
            #expect(refused.status == .conflict)
            #expect(try refused.content.decode(ErrorBody.self).reason.contains("stores 2.0 GB"))
            #expect(try await space.send(.PUT, path, #"{"reservedGB":2}"#).status == .ok)
        }
    }

    @Test("A Ceph cluster that is nearly full takes no new buckets and no more space")
    func nearlyFull() async throws {
        try await withObjectStorageSpace { space in
            let (fixture, gib) = (space.fixture, Int64(1) << 30)
            try await space.report(try await space.desired())
            let secret = StoredSecret(
                purpose: .cephClusterObserverKeyring,
                encryptedValue: try fixture.app.secretsEncryption.encrypt("[client.observer]"))
            try await secret.save(on: fixture.app.db)
            let cluster = CephCluster(
                siteID: try fixture.site.requireID(), fsid: "cluster-1", monEndpoints: ["10.0.0.1:3300"],
                clientName: "client.observer", keyringSecretRef: try secret.requireID(), capacityBytes: 100 * gib,
                usedBytes: 90 * gib, observedAt: Date())
            try await cluster.save(on: fixture.app.db)

            let refused = try await space.create()
            #expect(refused.status == .conflict)
            #expect(try refused.content.decode(ErrorBody.self).reason.contains("its Ceph cluster is 90% full"))
            let path =
                "/api/projects/\(try fixture.project.requireID())/object-storage/\(try fixture.site.requireID())"
            #expect(try await space.send(.PUT, path, #"{"reservedGB":2}"#).status == .conflict)
            // This asks for nothing new.
            #expect(try await space.send(.PUT, path, #"{"reservedGB":1}"#).status == .ok)

            cluster.usedBytes = 50 * gib
            try await cluster.save(on: fixture.app.db)
            #expect(try await space.create().status == .ok)
            #expect(try await space.send(.PUT, path, #"{"reservedGB":2}"#).status == .ok)
        }
    }
}
