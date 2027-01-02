import Foundation
import StratoAgentCore
import StratoShared
import Testing

@testable import StratoAgentRuntime

@Suite("Live volume growth")
struct LiveVolumeGrowthTests {
    @Test("Only a confirmed shutoff permits offline writes")
    func states() throws {
        for state: Int32 in [1, 2, 3] {
            #expect(try LiveVolumeGrowth.isLive(state))
        }
        #expect(try !LiveVolumeGrowth.isLive(5))
        for state: Int32 in [0, 4, 6, 7, 99] {
            #expect(throws: ConvergenceError.self) { try LiveVolumeGrowth.isLive(state) }
        }
    }

    @Test("S3 sleep allows live size confirmation without enabling a resize")
    func sleepingGuest() throws {
        let sleeping = LibvirtDomain.State.pmSuspended.rawValue
        #expect(try LiveVolumeGrowth.needsLiveCapacity(sleeping))
        #expect(throws: ConvergenceError.self) { try LiveVolumeGrowth.isLive(sleeping) }
        #expect(try !LiveVolumeGrowth.needsLiveCapacity(5))
        for state: Int32 in [0, 4, 6, 99] {
            #expect(throws: ConvergenceError.self) { try LiveVolumeGrowth.needsLiveCapacity(state) }
        }
    }

    @Test("Boot and hotplug targets come from the live serial and matching source")
    func targets() throws {
        let id = UUID().uuidString
        let local = DiskAttachment.file(path: "/disk.qcow2", format: .qcow2)
        let rbd = DiskAttachment.rbd(
            pool: "pool", image: "image", namespace: "project", user: "project",
            monEndpoints: ["mon:3300"], clusterId: UUID(), credentialId: UUID(), configPath: "/ceph.conf")
        for (attachment, target) in [(local, "vda"), (rbd, "vdc")] {
            let xml = try DomainDeviceXML.hotplugDisk(
                attachment: attachment, target: target, readonly: false, volumeId: id)
            let disks = try DomainDiskInventory.disks(inDomainXML: "<domain><devices>\(xml)</devices></domain>")
            #expect(try LiveVolumeGrowth.target(volumeId: id, attachment: attachment, disks: disks) == target)
            #expect(throws: ConvergenceError.self) {
                try LiveVolumeGrowth.target(volumeId: id, attachment: attachment, disks: disks + disks)
            }
            #expect(throws: ConvergenceError.self) {
                try LiveVolumeGrowth.target(
                    volumeId: id, attachment: .file(path: "/other", format: .qcow2), disks: disks)
            }
        }
    }

    @Test("A stale capacity read cannot authorize a shrink on a daemon without EXTEND")
    func legacyResize() async throws {
        var size: UInt64 = 1024
        var writes = 0
        do {
            try await LiveVolumeGrowth.grow(
                requested: 4096, backing: 1024, version: 12_002_999, domainJob: 0, blockJob: 0,
                capacity: {
                    let observed = size
                    // Another writer extends the image before the RPC arrives.
                    size = 8192
                    return observed
                },
                resize: { bytes, _ in
                    writes += 1
                    size = bytes
                })
            Issue.record("a pre-EXTEND daemon accepted the resize")
        } catch ConvergenceError.blocked {}
        #expect(writes == 0)
        #expect(size == 8192)
        // A previous write already completed. No mutating RPC is needed.
        try await LiveVolumeGrowth.grow(
            requested: 8192, backing: 8192, version: 12_000_000, domainJob: 0, blockJob: 0,
            capacity: { 8192 }, resize: { _, _ in Issue.record("unexpected replay write") })
    }

    @Test("A lost reply retries as a read with no second write")
    func replay() async throws {
        var size: UInt64 = 1024
        var writes = 0
        for _ in 0..<2 {
            try await LiveVolumeGrowth.grow(
                requested: 4096, backing: Int64(size), version: 12_003_000, domainJob: 0, blockJob: 0,
                capacity: { size },
                resize: { bytes, flags in
                    #expect(bytes == 4096)
                    #expect(flags == 5)
                    size = bytes
                    writes += 1
                })
        }
        #expect(writes == 1)
    }

    @Test("Conflicting or unknown jobs, stale sizes and unreadable capacity never write")
    func refusesUnsafeGrowth() async {
        let cases: [(Int32, Int32, Int64, UInt64)] = [
            (1, 0, 1, 1), (0, 1, 1, 1), (-1, 0, 1, 1), (0, -1, 1, 1),
            (0, 0, 3, 1), (0, 0, 1, 3), (0, 0, 1, 2), (0, 0, 1, 0),
        ]
        for (domain, block, backing, capacity) in cases {
            await #expect(throws: ConvergenceError.self) {
                try await LiveVolumeGrowth.grow(
                    requested: 2, backing: backing, version: 12_003_000, domainJob: domain, blockJob: block,
                    capacity: { capacity }, resize: { _, _ in Issue.record("unsafe resize") })
            }
        }
    }

    @Test("Cold recovery requires the live device to confirm a completed backing write")
    func coldRecovery() throws {
        #expect(throws: ConvergenceError.self) { try LiveVolumeGrowth.confirmedSize(backing: 4096, live: 1024) }
        #expect(try LiveVolumeGrowth.confirmedSize(backing: 4096, live: 4096) == 4096)
    }

    @Test("An unconfirmed write cannot report success")
    func unconfirmed() async {
        await #expect(throws: ConvergenceError.self) {
            try await LiveVolumeGrowth.grow(
                requested: 2, backing: 1, version: 12_003_000, domainJob: 0, blockJob: 0,
                capacity: { 1 }, resize: { _, _ in })
        }
    }
}
