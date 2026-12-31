import Testing
import StratoAgentCore

@testable import StratoAgentRuntime

@Suite("host disk commitment baseline")
struct HostResourcesTests {
    private static let gib: Int64 = 1_073_741_824

    /// Sizes in GiB, on a filesystem of 100.
    struct Usage: Sendable, CustomTestStringConvertible {
        let testDescription: String
        let free: Int64
        /// Blocks that managed volumes have allocated, and the sizes promised to them.
        let allocated: Int64, committed: Int64
        let unmanaged: Int64, available: Int64
    }

    @Test(
        "Everything on the filesystem is charged once",
        arguments: [
            Usage(
                testDescription: "unmanaged use reduces what is available", free: 30, allocated: 0, committed: 0,
                unmanaged: 70, available: 30),
            Usage(
                testDescription: "allocated managed blocks are not charged twice", free: 50, allocated: 10,
                committed: 20, unmanaged: 40, available: 40),
            Usage(
                testDescription: "managed allocation is bounded by total physical use", free: 30, allocated: 80,
                committed: 80, unmanaged: 0, available: 20),
        ])
    func chargedOnce(_ usage: Usage) {
        let unmanaged = HostResources.unmanagedDiskUsage(
            total: 100 * Self.gib, free: usage.free * Self.gib, managedAllocated: usage.allocated * Self.gib)
        let snapshot = HostCapacitySnapshot(
            total: HostReservation(diskBytes: 100 * Self.gib),
            reserved: HostReservation(diskBytes: usage.committed * Self.gib + unmanaged))

        #expect(unmanaged == usage.unmanaged * Self.gib)
        #expect(snapshot.available.diskBytes == usage.available * Self.gib)
    }

    @Test(
        "The larger estimate counts when volumes grew or were discarded between two samples",
        arguments: [([30, 0], 60), ([30, 60], 30)] as [([Int64], Int64)])
    func racesAreConservative(free: [Int64], unmanaged: Int64) {
        let estimate = HostResources.conservativeUnmanagedDiskUsage(
            capacitySamples: free.map { (total: 100 * Self.gib, free: $0 * Self.gib) },
            managedAllocated: 40 * Self.gib)

        #expect(estimate == unmanaged * Self.gib)
    }

    /// Sizes in GiB.
    struct Sweeps: Sendable, CustomTestStringConvertible {
        let testDescription: String
        let first: [String: Int64], second: [String: Int64]
        let used: Int64
        let accepted: Int64?
    }

    @Test(
        "Managed allocations count only when two sweeps agree and fit into what is used",
        arguments: [
            Sweeps(
                testDescription: "time-skewed", first: ["a": 70, "b": 40], second: ["a": 30, "b": 40], used: 100,
                accepted: nil),
            Sweeps(
                testDescription: "stable but impossible", first: ["a": 70, "b": 40], second: ["a": 70, "b": 40],
                used: 100, accepted: nil),
            Sweeps(
                testDescription: "stable and possible", first: ["a": 20, "b": 20], second: ["a": 20, "b": 20],
                used: 70, accepted: 40),
        ])
    func validatesSweeps(_ sweeps: Sweeps) {
        let sample = (total: 150 * Self.gib, free: (150 - sweeps.used) * Self.gib)
        let accepted = HostResources.validatedManagedDiskAllocation(
            first: sweeps.first.mapValues { $0 * Self.gib }, second: sweeps.second.mapValues { $0 * Self.gib },
            capacitySamples: [sample, sample, sample])

        #expect(accepted == sweeps.accepted.map { $0 * Self.gib })
    }
}
