import Foundation

/// How much storage a sandbox's suspension checkpoint takes.
///
/// The disk counts with what it occupies, not with its size: it is sparse, and
/// most of it is usually empty. What it occupies grows while the guest runs, so
/// there are two figures, and the one the control plane admits leaves room for
/// what the guest writes until the agent acts on it.
public struct SandboxSuspensionStorage: Sendable, Equatable {
    /// What the capture may take. The agent refuses to start with less.
    public let requiredBytes: Int64
    /// What the agent asks the control plane to set aside. Rounded, so a guest
    /// that writes a little doesn't change it on every report.
    public let requestedBytes: Int64

    private static let mebibyte: Int64 = 1024 * 1024
    /// For the vmstate file and filesystem metadata.
    private static let fixedMargin = 64 * mebibyte
    /// For what the guest writes between the measurement and the pause.
    private static let writeMargin = 256 * mebibyte
    private static let requestStep = 256 * mebibyte

    /// Nil when the sizes don't fit in an `Int64`.
    public init?(memoryBytes: Int64, configBytes: Int64, diskSizeBytes: Int64, diskOccupiedBytes: Int64) {
        let occupied = min(max(diskOccupiedBytes, 0), diskSizeBytes)
        let required = Self.capped(Self.sum([occupied, Self.writeMargin]), at: diskSizeBytes)
        let grown = Self.sum([occupied, occupied / 4, 2 * Self.writeMargin, Self.requestStep - 1])
        let requested = Self.capped(
            grown.map { $0 / Self.requestStep * Self.requestStep }, at: diskSizeBytes)
        guard let base = Self.sum([memoryBytes, configBytes, Self.fixedMargin]),
            let requiredTotal = Self.sum([base, required]),
            let requestedTotal = Self.sum([base, requested])
        else { return nil }
        requiredBytes = requiredTotal
        requestedBytes = requestedTotal
    }

    public init(requiredBytes: Int64, requestedBytes: Int64) {
        self.requiredBytes = requiredBytes
        self.requestedBytes = requestedBytes
    }

    private static func sum(_ values: [Int64]) -> Int64? {
        var total: Int64 = 0
        for value in values {
            let (next, overflow) = total.addingReportingOverflow(value)
            guard value >= 0, !overflow else { return nil }
            total = next
        }
        return total
    }

    /// An unrepresentable amount is more than any disk holds.
    private static func capped(_ value: Int64?, at limit: Int64) -> Int64 {
        min(value ?? limit, limit)
    }
}
