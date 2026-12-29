import Foundation
import Logging
import StratoAgentTestSupport
import StratoShared
import Testing

@testable import StratoAgentCore

/// An update can be undone after the new agent has written its state (#2132), so
/// the version before has to understand what this one writes.
///
/// `Goldens/PreviousReleaseState` holds state files as a released version wrote
/// them. See the README there before changing one.
@Suite("State files across an agent update")
struct StateFileCompatibilityTests {
    enum StateFile: String, CaseIterable, CustomTestStringConvertible {
        case vmManifest = "vm-manifest"
        case snapshotRecords = "snapshot-records"
        case instanceMetadata = "instance-metadata"
        case liveMigrations = "live-migrations"
        case sandboxSuspension = "sandbox-suspension/6D5C4B3A-2918-4706-B5A4-938271605F4E"
        case sandboxCredentials = "sandbox-credentials/6D5C4B3A-2918-4706-B5A4-938271605F4E"
        case sandboxValidation = "sandbox-validation/0A1B2C3D-4E5F-4061-8273-8495A6B7C8D9"
        case warmSnapshot = "warm-snapshot-meta"

        var testDescription: String { rawValue }

        /// Reads the file at `path` as the agent does at its start, and writes
        /// it again.
        func rewrite(_ path: String) throws {
            let logger = Logger(label: "test.state-files")
            let directory = (path as NSString).deletingLastPathComponent
            let id = ((path as NSString).lastPathComponent as NSString).deletingPathExtension
            switch self {
            case .vmManifest:
                let store = VMManifestStore(path: path, logger: logger)
                guard case .loaded(let entries, let quarantined) = store.load() else { throw Unreadable() }
                #expect(quarantined.isEmpty)
                #expect(store.save(entries))
            case .snapshotRecords:
                let store = SnapshotRecordStore(path: path, logger: logger)
                guard case .loaded(let records) = store.load() else { throw Unreadable() }
                #expect(store.save(records))
            case .instanceMetadata:
                let store = MetadataSnapshotStore(path: path, logger: logger)
                guard case .records(let records) = store.load() else { throw Unreadable() }
                #expect(store.save(records))
            case .liveMigrations:
                let journal = LiveMigrationJournal(path: path, logger: logger)
                guard case .loaded(let records) = journal.load() else { throw Unreadable() }
                try journal.save(records)
            case .sandboxSuspension:
                let store = SandboxSuspensionStore(directory: directory)
                let sandboxId = try #require(UUID(uuidString: id))
                let record = try #require(try store.load(sandboxId: sandboxId))
                try store.save(record)
            case .sandboxCredentials:
                let ledger = SandboxCredentialLedger(directory: directory)
                let notAfter = try #require(try ledger.load(sandboxId: id))
                try FileManager.default.removeItem(atPath: path)
                try ledger.recordDelivery(sandboxId: id, notAfter: notAfter)
            case .sandboxValidation:
                let store = SandboxValidationProofStore(directory: directory)
                try store.save(#require(try store.loadAll().first))
            case .warmSnapshot:
                let url = URL(fileURLWithPath: path)
                let meta = try JSONDecoder().decode(WarmSandboxSnapshotCache.Meta.self, from: Data(contentsOf: url))
                try JSONEncoder().encode(meta).write(to: url)
            }
        }
    }

    private struct Unreadable: Error {}

    private static let recorded =
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().path + "/Goldens/PreviousReleaseState"

    @Test("What this agent writes still has everything that the version before reads", arguments: StateFile.allCases)
    func previousVersionReadsState(file: StateFile) throws {
        let directory = try makeTempDir()
        defer { try? FileManager.default.removeItem(atPath: directory) }
        let recorded = "\(Self.recorded)/\(file.rawValue).json"
        // The stores look at everything in their directory.
        let path = directory + "/" + (recorded as NSString).lastPathComponent
        try FileManager.default.copyItem(atPath: recorded, toPath: path)
        try file.rewrite(path)

        func json(_ path: String) throws -> JSONValue {
            try JSONDecoder().decode(JSONValue.self, from: Data(contentsOf: URL(fileURLWithPath: path)))
        }
        let missing = Self.differences(from: try json(recorded), to: try json(path), at: file.rawValue)
        #expect(missing.isEmpty)
    }

    /// Where `new` lacks something of `old`. More is fine: every reader ignores
    /// what it doesn't know.
    private static func differences(from old: JSONValue, to new: JSONValue, at place: String) -> [String] {
        switch (old, new) {
        case (.object(let old), .object(let new)):
            return old.sorted { $0.key < $1.key }.flatMap { key, value in
                new[key].map { differences(from: value, to: $0, at: "\(place).\(key)") } ?? ["\(place).\(key) is gone"]
            }
        case (.array(let old), .array(let new)) where old.count == new.count:
            return zip(old, new).enumerated().flatMap {
                differences(from: $1.0, to: $1.1, at: "\(place)[\($0)]")
            }
        default:
            return old == new ? [] : ["\(place) changed from \(old) to \(new)"]
        }
    }
}
