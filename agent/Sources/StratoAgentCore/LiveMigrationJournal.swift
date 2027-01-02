import Foundation
import Logging
import StratoShared

/// This host's memory of one live migration (STR-13, ADR 0015).
///
/// It exists for one moment above all: a source that has handed its guest over
/// and is then restarted finds a paused VM that the control plane may still
/// want running here. Resuming it could mean two copies of one guest writing to
/// one disk, and nothing but this record says so.
public struct LiveMigrationRecord: Codable, Sendable, Equatable {
    public enum Role: String, Codable, Sendable { case source, target }

    /// The durable spelling of `VMMigrationPhase`; see the wire enum for what
    /// each one promises.
    public enum Phase: String, Codable, Sendable {
        case preparing, transferring, handedOver
        case arrived, absent
        case retained, released

        public var isSettled: Bool {
            switch self {
            case .preparing, .transferring, .handedOver: return false
            case .arrived, .absent, .retained, .released: return true
            }
        }
    }

    public let id: UUID
    public let vmId: String
    public let role: Role
    public let peerSPIFFEID: String
    public var peerEndpoint: String?
    public var volumeIds: [String]
    public var localDisk: MigrationDisk?
    public var phase: Phase = .preparing
    public var lastError: String?
    public var transferredBytes: Int64?
    public var remainingBytes: Int64?
    public var downtimeMs: Int64?
    /// A later migration of the same VM. Once this one has settled, it says
    /// nothing about the VM any more, and only its cleanup is still owed.
    public var supersededBy: UUID?

    public init(
        id: UUID, vmId: String, role: Role, peerSPIFFEID: String, peerEndpoint: String? = nil,
        volumeIds: [String] = []
    ) {
        self.id = id
        self.vmId = vmId
        self.role = role
        self.peerSPIFFEID = peerSPIFFEID
        self.peerEndpoint = peerEndpoint
        self.volumeIds = volumeIds
    }

    public init?(_ desired: DesiredVMMigration, volumeIds: [String]) {
        guard let id = UUID(uuidString: desired.migrationID), let vmId = UUID(uuidString: desired.vmID) else {
            return nil
        }
        let role: Role
        switch desired.role {
        case .source: role = .source
        case .target: role = .target
        case .unspecified, .UNRECOGNIZED: return nil
        }
        self.init(
            id: id, vmId: vmId.uuidString, role: role, peerSPIFFEID: desired.peerSpiffeID,
            peerEndpoint: desired.hasPeerEndpoint ? desired.peerEndpoint : nil, volumeIds: volumeIds)
        let local = desired.volumes.values.filter { if case .local = $0.storage.value { true } else { false } }
        if let state = local.first {
            guard local.count == 1, let disk = MigrationDisk(state) else { return nil }
            localDisk = disk
            if !self.volumeIds.contains(disk.id.uuidString) { self.volumeIds.append(disk.id.uuidString) }
        }
    }

    public var observed: ObservedVMMigration {
        var entry = ObservedVMMigration()
        entry.migrationID = id.uuidString
        entry.vmID = vmId
        entry.role = role == .source ? .source : .target
        switch phase {
        case .preparing: entry.phase = .preparing
        case .transferring: entry.phase = .transferring
        case .handedOver: entry.phase = .handedOver
        case .arrived: entry.phase = .arrived
        case .absent: entry.phase = .absent
        case .retained: entry.phase = .retained
        case .released: entry.phase = .released
        }
        if let lastError { entry.lastError = lastError }
        if let transferredBytes { entry.transferredBytes = transferredBytes }
        if let remainingBytes { entry.remainingBytes = remainingBytes }
        if let downtimeMs { entry.downtimeMs = downtimeMs }
        return entry
    }
}

public struct LiveMigrationJournal: Sendable {
    public enum Load: Sendable {
        /// A missing file is the ordinary state of a host that never migrated.
        case loaded([LiveMigrationRecord])
        /// Not the same as empty: a VM here may be one that was handed over.
        case unreadable(reason: String)
    }

    /// Beside the VM manifest, whose entries it qualifies.
    public static let fileName = "live-migrations.json"

    private struct File: Codable {
        var version = 1
        var migrations: [LiveMigrationRecord]
    }

    // Old readers ignore version numbers. A separate required key makes
    // downgrade fail closed instead of recovering a local move as shared.
    private struct DiskFile: Codable {
        let diskMigrations: [LiveMigrationRecord]
    }

    private let path: String
    private let logger: Logger

    public init(path: String, logger: Logger) {
        self.path = path
        self.logger = logger
    }

    public func load() -> Load {
        do {
            let data = try Data(contentsOf: URL(fileURLWithPath: path))
            let decoder = JSONDecoder()
            if let file = try? decoder.decode(DiskFile.self, from: data) {
                guard file.diskMigrations.contains(where: { $0.localDisk != nil }) else {
                    return .unreadable(reason: "missing local migration plan")
                }
                return .loaded(file.diskMigrations)
            }
            return .loaded(try decoder.decode(File.self, from: data).migrations)
        } catch CocoaError.fileReadNoSuchFile {
            return .loaded([])
        } catch {
            logger.error(
                "The live-migration journal is unreadable; converging no VMs until it is restored or removed",
                metadata: ["path": .string(path), "error": .string(String(describing: error))])
            return .unreadable(reason: String(describing: error))
        }
    }

    public func save(_ records: [LiveMigrationRecord]) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let file = File(migrations: records.sorted { $0.id.uuidString < $1.id.uuidString })
        let bytes = try records.contains(where: { $0.localDisk != nil })
            ? encoder.encode(DiskFile(diskMigrations: file.migrations)) : encoder.encode(file)
        try DurableFileWriter().write(bytes, to: path, permissions: 0o600)
    }
}

/// The VMs and volumes ordinary reconciliation must leave alone because a live
/// migration owns them.
public struct LiveMigrationFreeze: Sendable, Equatable {
    public var vmIds: Set<String>
    public var volumeIds: Set<String>

    public init(vmIds: Set<String> = [], volumeIds: Set<String> = []) {
        self.vmIds = vmIds
        self.volumeIds = volumeIds
    }

    public static let none = LiveMigrationFreeze()

    func covers(_ item: ReconcileWorkItem) -> Bool {
        if item.kind == .volume, contains(item.id, in: volumeIds) { return true }
        // A volume or snapshot item that needs a VM to itself names that VM as
        // one of its lanes.
        return item.laneKeys.contains { contains($0, in: vmIds) }
    }

    func covers(kind: WorkloadKind, id: String) -> Bool {
        switch kind {
        case .vm: return contains(id, in: vmIds)
        case .volume: return contains(id, in: volumeIds)
        default: return false
        }
    }

    private func contains(_ id: String, in set: Set<String>) -> Bool {
        set.contains(id) || set.contains(id.uppercased())
    }
}
