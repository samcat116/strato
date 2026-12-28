import StratoAgentCore

/// Bookkeeping for the volume reads behind observed-state reports.
struct VolumeReportReads {
    struct Finished {
        let number: UInt64
        /// `Reconciler.appliedRevision` when the read started.
        let appliedRevision: UInt64
        let presence: [String: VolumePresence]
    }

    /// Reads that took too long for their report and are still running.
    var overdue = 0
    private var started: UInt64 = 0
    private var reported: UInt64 = 0

    /// Nil while an overdue read is running. Another one would wait for the
    /// same storage and add one more stuck command.
    mutating func begin() -> UInt64? {
        guard overdue == 0 else { return nil }
        started += 1
        return started
    }

    /// Whether the control plane has heard nothing from this read or a later one.
    func isNews(_ number: UInt64) -> Bool { number > reported }

    mutating func markReported(_ read: Finished) { reported = max(reported, read.number) }
}
