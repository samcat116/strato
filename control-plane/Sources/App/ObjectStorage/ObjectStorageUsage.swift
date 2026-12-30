import Fluent
import Foundation
import SQLKit
import StratoShared
import Vapor

/// What the gateway said is in accounts and buckets.
///
/// Quotas count reserved space only, and the gateway itself holds a project to that.
/// So this is mostly to look at. It only keeps a reservation from shrinking below
/// what is there.
enum ObjectStorageUsage {
    /// From when on a project is told that its space runs out.
    static let nearlyFullRatio = 0.8

    /// Takes in what an agent measured. It repeats that in every report, and isn't a
    /// change to the bucket, so this leaves alone when that was last changed.
    static func record(
        _ report: ObservedObjectAccount, of account: ObjectStorageAccount, at instant: ClusterInstant,
        in db: any Database
    ) async throws {
        guard let usage = report.optionalUsage else { return }
        let sql = try db.requireSQL()
        // The agent repeats what it measured until it measures again.
        let agentMeasuredAt = usage.measuredAt.date
        if let last = account.agentMeasuredAt, abs(agentMeasuredAt.timeIntervalSince(last)) < 1 { return }
        // Its clock may be ahead.
        let measuredAt = min(agentMeasuredAt, instant.date)
        // Another agent may have taken over since, or this report be a late one.
        if let last = account.measuredAt, measuredAt < last { return }
        let id = try account.requireID()
        let traffic = usage.optionalTraffic
        try await sql.raw(
            """
            UPDATE object_storage_accounts SET measured_at = \(bind: measuredAt),
                agent_measured_at = \(bind: agentMeasuredAt), used_bytes = \(bind: usage.bytes),
                object_count = \(bind: usage.objects), recent_requests = \(bind: traffic?.requests),
                recent_received_bytes = \(bind: traffic?.receivedBytes),
                recent_sent_bytes = \(bind: traffic?.sentBytes)
            WHERE id = \(bind: id)
            """
        ).run()
        for bucket in report.buckets.values.sorted(by: { $0.bucketID < $1.bucketID }) {
            guard let usage = bucket.optionalUsage, let bucketID = UUID(uuidString: bucket.bucketID) else { continue }
            try await sql.raw(
                """
                UPDATE object_storage_buckets SET measured_at = \(bind: measuredAt),
                    used_bytes = \(bind: usage.bytes), object_count = \(bind: usage.objects)
                WHERE id = \(bind: bucketID) AND account_id = \(bind: id)
                """
            ).run()
        }
    }

    /// Fails if the gateway's Ceph cluster has no room for more. Strato knows that of
    /// clusters that it runs or looks at, and lets everything through on others.
    static func requireHeadroom(on gatewayID: UUID, for operation: String, in db: any Database) async throws {
        guard let clusterID = try await ObjectStorageGateway.find(gatewayID, on: db)?.clusterID,
            let cluster = try await CephCluster.query(on: db).filter(\.$fsid == clusterID).first()
        else { return }
        let assessment = CephCapacityAdmission.assess(cluster, at: try await ClusterClock.read(on: db).date)
        if let refusal = CephCapacityAdmission.refusal(assessment, by: "The site's object storage", of: operation) {
            throw refusal
        }
    }
}

/// How much is in a project's space on a gateway.
struct ObjectStorageAccountUsage: Content {
    let measuredAt: Date
    let bytes: Int64
    let objects: Int64
    /// Whether 80 percent of the reserved space or more is in use.
    let isNearlyFull: Bool
    /// What clients did with the objects in the 24 hours before.
    let recentTraffic: Traffic?

    struct Traffic: Content {
        let requests: Int64
        let receivedBytes: Int64
        let sentBytes: Int64
    }

    init?(of account: ObjectStorageAccount) {
        guard let measuredAt = account.measuredAt, let bytes = account.usedBytes, let objects = account.objectCount
        else { return nil }
        self.measuredAt = measuredAt
        self.bytes = bytes
        self.objects = objects
        isNearlyFull = Double(bytes) >= Double(account.reservedBytes) * ObjectStorageUsage.nearlyFullRatio
        if let requests = account.recentRequests, let received = account.recentReceivedBytes,
            let sent = account.recentSentBytes
        {
            recentTraffic = Traffic(requests: requests, receivedBytes: received, sentBytes: sent)
        } else {
            recentTraffic = nil
        }
    }
}

/// How much is in a bucket, with old versions and unfinished uploads.
struct ObjectStorageBucketUsage: Content {
    let measuredAt: Date
    let bytes: Int64
    let objects: Int64

    init?(of bucket: ObjectStorageBucket) {
        guard let measuredAt = bucket.measuredAt, let bytes = bucket.usedBytes, let objects = bucket.objectCount
        else { return nil }
        self.measuredAt = measuredAt
        self.bytes = bytes
        self.objects = objects
    }
}
