import Foundation
import StratoShared

/// Re-measuring the one artifact family whose bytes keep growing after capture
/// (STR-181).
///
/// `SnapshotRecordStore` holds what the agent measured *at* capture, and for a
/// VM checkpoint or a sandbox snapshot that is the final answer — the artifact is
/// finished when it is written. A volume snapshot is re-read because snapshots
/// captured by builds before STR-375 were qcow2 overlays whose recorded
/// `sizeBytes` was an empty file's header; the agent flattens those into full
/// copies after capture, so only a fresh measurement reports what they occupy.
/// New snapshots are full copies whose figure does not move, which costs one
/// `stat` per report. Quota admission keeps the parent-sized bound reserved.
///
/// This is deliberately not folded back into the record: that file is the
/// durable memory of the capture, and rewriting it per heartbeat would put a
/// file write on the heartbeat path.
public enum SnapshotFootprint {

    /// How much of the filesystem a file actually occupies, or nil when it
    /// cannot be read.
    ///
    /// Allocated blocks rather than `st_size`, because the number this reports
    /// is actual storage use and what fills a hypervisor's disk is allocation — a
    /// qcow2 overlay is written sparsely, so its apparent size runs ahead of
    /// what it costs. Falls back to the apparent size on a filesystem that does
    /// not report allocation, which is still a better answer than nil.
    ///
    /// Nil is "unknown", never "empty": a footprint the agent could not measure
    /// must not silently be reported as a free one.
    public static func allocatedBytes(at path: String) -> Int64? {
        let url = URL(fileURLWithPath: path)
        if let values = try? url.resourceValues(forKeys: [.totalFileAllocatedSizeKey]),
            let allocated = values.totalFileAllocatedSize
        {
            return Int64(allocated)
        }
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: path),
            let size = attributes[.size] as? NSNumber
        else { return nil }
        return size.int64Value
    }

    /// The facts to report for one artifact: the recorded ones, plus a freshly
    /// measured `currentSizeBytes` when the family is one that keeps growing.
    ///
    /// Every other kind gets nil, which the control plane reads as "this agent
    /// does not re-measure this" and answers by leaving its own figure alone.
    public static func reported(
        _ facts: ObservedSnapshotFacts?, kind: SnapshotArtifactKind,
        measure: (String) -> Int64? = allocatedBytes(at:)
    ) -> ObservedSnapshotFacts? {
        guard kind == .volumeSnapshot, var facts, facts.hasStoragePath else { return facts }
        if let size = measure(facts.storagePath) {
            facts.currentSizeBytes = size
        } else {
            facts.clearCurrentSizeBytes()
        }
        return facts
    }
}
