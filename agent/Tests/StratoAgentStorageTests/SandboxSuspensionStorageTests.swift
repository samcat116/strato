import Testing

@testable import StratoAgentCore

@Suite("Sandbox suspension storage")
struct SandboxSuspensionStorageTests {
    private static let mebibyte: Int64 = 1024 * 1024
    private static let gibibyte = 1024 * mebibyte

    private func storage(size: Int64, occupied: Int64) throws -> SandboxSuspensionStorage {
        try #require(
            SandboxSuspensionStorage(
                memoryBytes: Self.gibibyte, configBytes: Self.mebibyte, diskSizeBytes: size,
                diskOccupiedBytes: occupied))
    }

    @Test("a mostly empty disk counts with what it occupies")
    func sparseDisk() throws {
        let storage = try storage(size: 10 * Self.gibibyte, occupied: 300 * Self.mebibyte)
        let rest = Self.gibibyte + 65 * Self.mebibyte
        #expect(storage.requiredBytes == rest + 556 * Self.mebibyte)
        #expect(storage.requestedBytes == rest + 1024 * Self.mebibyte)
    }

    @Test("a disk never counts for more than its size", arguments: [0, 60, 64, 500] as [Int64])
    func fullDisk(occupiedMebibytes: Int64) throws {
        let storage = try storage(size: 64 * Self.mebibyte, occupied: occupiedMebibytes * Self.mebibyte)
        #expect(storage.requiredBytes == Self.gibibyte + 129 * Self.mebibyte)
        #expect(storage.requestedBytes == storage.requiredBytes)
    }

    @Test("what was requested still suffices after the guest wrote some more")
    func roomForWrites() throws {
        for occupied in stride(from: Int64(0), to: 9 * Self.gibibyte, by: 200 * 1024 * 1024) {
            let before = try storage(size: 10 * Self.gibibyte, occupied: occupied)
            let after = try storage(size: 10 * Self.gibibyte, occupied: occupied + 256 * Self.mebibyte)
            #expect(after.requiredBytes <= before.requestedBytes)
        }
    }

    @Test("sizes that don't fit are refused")
    func overflow() {
        #expect(
            SandboxSuspensionStorage(
                memoryBytes: .max, configBytes: 1, diskSizeBytes: 1, diskOccupiedBytes: 1) == nil)
        #expect(
            SandboxSuspensionStorage(
                memoryBytes: 1, configBytes: 1, diskSizeBytes: .max, diskOccupiedBytes: .max) == nil)
    }
}
