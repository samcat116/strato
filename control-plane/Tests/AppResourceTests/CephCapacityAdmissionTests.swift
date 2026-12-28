import Foundation
import Testing

@testable import App

@Suite("Ceph capacity admission")
struct CephCapacityAdmissionTests {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private let gib: Int64 = 1 << 30

    @Test("A cluster with no observation is unobserved and admits new storage")
    func unobservedFailsOpen() {
        for (capacity, used, observedAt) in [
            (nil, nil, nil),
            (100 * gib, nil, now),
            (nil, 90 * gib, now),
            (100 * gib, 90 * gib, nil),
            (0, 0, now),
        ] as [(Int64?, Int64?, Date?)] {
            let assessment = CephCapacityAdmission.assess(
                capacityBytes: capacity, usedBytes: used, observedAt: observedAt, at: now)
            #expect(assessment.state == .unobserved)
            #expect(assessment.usedRatio == nil)
            #expect(assessment.acceptsNewStorage)
        }
    }

    @Test("Usage at or above the ceiling refuses; just below it admits")
    func ceilingBoundary() {
        let capacity: Int64 = 100 * gib
        let atCeiling = Int64(Double(capacity) * CephCapacityAdmission.admissionCeilingRatio)
        let below = CephCapacityAdmission.assess(
            capacityBytes: capacity, usedBytes: atCeiling - 1, observedAt: now, at: now)
        #expect(below.state == .available)
        #expect(below.acceptsNewStorage)

        let at = CephCapacityAdmission.assess(
            capacityBytes: capacity, usedBytes: atCeiling, observedAt: now, at: now)
        #expect(at.state == .nearFull)
        #expect(!at.acceptsNewStorage)
        #expect(at.admissionCeilingRatio == 0.85)

        let full = CephCapacityAdmission.assess(
            capacityBytes: capacity, usedBytes: capacity, observedAt: now, at: now)
        #expect(full.state == .nearFull)
        #expect(full.usedRatio == 1)
    }

    @Test("A full disk wins over near-full checks and the cluster usage ceiling")
    func fullDiskTakesPrecedence() {
        let assessment = CephCapacityAdmission.assess(
            capacityBytes: 100 * gib, usedBytes: 90 * gib, observedAt: now,
            checks: ["OSD_NEARFULL", "OSD_FULL", "OSD_BACKFILLFULL"], at: now)
        #expect(assessment.state == .full)
    }

    @Test(
        "One disk that is nearly full refuses, however much room the others have",
        arguments: [
            ("OSD_NEARFULL", CephCapacityState.nearFull), ("OSD_BACKFILLFULL", .nearFull), ("OSD_FULL", .full),
            ("OSD_DOWN", .available),
        ])
    func singleDisk(check: String, state: CephCapacityState) {
        let assessment = CephCapacityAdmission.assess(
            capacityBytes: 100 * gib, usedBytes: 60 * gib, observedAt: now, checks: [check], at: now)
        #expect(assessment.state == state)
        #expect(assessment.acceptsNewStorage == (state == .available))
    }

    @Test("A stale observation admits even when it last read near-full")
    func staleFailsOpen() {
        let edge = now.addingTimeInterval(-CephCapacityAdmission.observationStaleAfter)
        let fresh = CephCapacityAdmission.assess(
            capacityBytes: 100 * gib, usedBytes: 95 * gib, observedAt: edge, at: now)
        #expect(fresh.state == .nearFull)

        let stale = CephCapacityAdmission.assess(
            capacityBytes: 100 * gib, usedBytes: 95 * gib,
            observedAt: edge.addingTimeInterval(-1), at: now)
        #expect(stale.state == .stale)
        #expect(stale.acceptsNewStorage)
        #expect(stale.usedRatio == 0.95)
    }

    @Test("The tenant-facing pool status carries no byte counts")
    func poolStatusOmitsBytes() throws {
        let assessment = CephCapacityAdmission.assess(
            capacityBytes: 100 * gib, usedBytes: 90 * gib, observedAt: now, at: now)
        let status = StoragePoolCapacityStatus(assessment)
        #expect(status.state == .nearFull)
        #expect(!status.acceptsNewStorage)
        let json = String(decoding: try JSONEncoder().encode(status), as: UTF8.self)
        #expect(json.contains("\"near_full\""))
        #expect(!json.contains("Bytes"))
        #expect(!json.contains("usedRatio"))
    }
}
