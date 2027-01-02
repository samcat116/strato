import Foundation
import StratoShared

/// A migration owns one non-shared disk. The agent derives every path locally.
public struct MigrationDisk: Codable, Equatable, Sendable {
    public let id: UUID
    public let format: DiskFormat
    public let size: Int64

    public init?(_ state: DesiredVolumeState) {
        guard case .local = state.storage.value, state.desiredStatus == .present,
            let id = UUID(uuidString: state.volumeID), let format = DiskFormat(rawValue: state.format),
            state.sizeBytes > 0
        else { return nil }
        self.id = id
        self.format = format
        size = state.sizeBytes
    }
}
