import Foundation

/// The transfer of exported volume snapshots between agents and the control
/// plane (STR-12).
///
/// An export is a list of files, each a complete `rbd diff v1` stream. An agent
/// uploads them one after another under a fresh attempt ID and then closes the
/// attempt, which makes the copy usable. A volume made from an export reads the
/// files of every layer: a whole snapshot first, then the differences to it.
///
/// Agents present their SVID on these routes. The control plane lets an agent
/// write only a snapshot that is placed on it, and read only the files that a
/// volume placed on it is being created from.
public enum VolumeSnapshotExportRoutes {
    /// PUT one file; PUT the attempt itself, with an `ExportedSnapshotAttempt`,
    /// to finish.
    public static func attempt(snapshotID: String, attemptID: UUID) -> String {
        "/agent/volume-snapshots/\(snapshotID)/exports/\(attemptID.uuidString)"
    }

    public static func part(snapshotID: String, attemptID: UUID, number: Int) -> String {
        attempt(snapshotID: snapshotID, attemptID: attemptID) + "/parts/\(number)"
    }

    /// GET the `ExportedSnapshotManifest` that a volume is created from.
    public static func source(volumeID: String) -> String {
        "/agent/volumes/\(volumeID)/source"
    }

    /// GET one file, numbered through all layers.
    public static func sourcePart(volumeID: String, number: Int) -> String {
        source(volumeID: volumeID) + "/parts/\(number)"
    }
}

/// What an agent says when it has uploaded every file of an attempt.
public struct ExportedSnapshotAttempt: Codable, Equatable, Sendable {
    public let partCount: Int
    /// Whether the files hold only the difference to the base that the desired
    /// state named. False when the agent could not compare with it and wrote the
    /// whole snapshot.
    public let incremental: Bool

    public init(partCount: Int, incremental: Bool) {
        self.partCount = partCount
        self.incremental = incremental
    }
}

/// The files that make up a volume, in the order they have to be applied.
public struct ExportedSnapshotManifest: Codable, Equatable, Sendable {
    public struct Part: Codable, Equatable, Sendable {
        public let sizeBytes: Int64
        /// Lowercase hex, computed by the control plane from what it stored.
        public let sha256: String

        public init(sizeBytes: Int64, sha256: String) {
            self.sizeBytes = sizeBytes
            self.sha256 = sha256
        }
    }

    /// The size of the volume when the snapshot was taken.
    public let volumeSizeBytes: Int64
    public let parts: [Part]

    public init(volumeSizeBytes: Int64, parts: [Part]) {
        self.volumeSizeBytes = volumeSizeBytes
        self.parts = parts
    }
}
