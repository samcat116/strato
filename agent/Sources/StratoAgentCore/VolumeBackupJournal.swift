import Foundation
import StratoShared

/// One push at a time on a host. The Agent admits work under VM and disk lanes.
/// A crash after submission must never turn the next sync into a second begin.
public struct VolumeBackup: Codable, Equatable, Sendable {
    public enum Phase: String, Codable, Sendable {
        case submitting, copying, completed, failed
    }

    public let snapshot: UUID
    public let volume: UUID
    public let vm: UUID
    public let domainID: Int32
    public let attempt: UUID
    public let bytes: Int64
    public var phase: Phase

    public init(snapshot: UUID, volume: UUID, vm: UUID, domainID: Int32, bytes: Int64) {
        self.snapshot = snapshot
        self.volume = volume
        self.vm = vm
        self.domainID = domainID
        self.bytes = bytes
        attempt = UUID()
        phase = .submitting
    }

    public func stagingPath(for path: String) -> String { path + ".push." + attempt.uuidString }

    public func conflicts(with item: ReconcileWorkItem) -> Bool {
        if item.kind == .volumeSnapshot, UUID(uuidString: item.id) == snapshot {
            return item.steps.contains(.export) && !item.steps.contains(.create)
        }
        return item.laneKeys.contains(vm.uuidString) || item.laneKeys.contains("volume/" + volume.uuidString)
    }
}

/// Updates are synchronous on the owning Agent actor. The empty record is
/// durable too, so an old intent cannot return after a power loss.
public struct VolumeBackupJournal: Sendable {
    private let path: String
    private struct State: Codable {
        let version: Int
        let jobs: [VolumeBackup]
    }

    public init(root: String) { path = root + "/volume-backup.json" }

    public func load() throws -> VolumeBackup? {
        let data: Data
        do {
            data = try Data(contentsOf: URL(fileURLWithPath: path))
        } catch where FileSystemError.isFileNotFound(error) {
            return nil
        }
        let state = try JSONDecoder().decode(State.self, from: data)
        guard state.version == 1, state.jobs.count <= 1 else {
            throw ConvergenceError.blocked("unrecognized volume backup journal")
        }
        return state.jobs.first
    }

    public func replace(_ expected: VolumeBackup?, with job: VolumeBackup?) throws {
        guard try load() == expected else { throw ConvergenceError.blocked("volume backup owner changed") }
        let state = State(version: 1, jobs: job.map { [$0] } ?? [])
        try DurableFileWriter().write(try JSONEncoder().encode(state), to: path)
    }
}
