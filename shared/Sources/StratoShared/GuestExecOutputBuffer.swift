import Foundation

/// Captured command output. Both streams draw from one byte limit in arrival order.
/// The caller owns synchronization, session lifetime and any budget across commands.
public struct GuestExecOutputBuffer: Sendable {
    public enum Stream: String, Sendable {
        case stdout
        case stderr
    }

    private let byteLimit: Int
    public private(set) var stdout = Data()
    public private(set) var stderr = Data()
    public private(set) var truncated = false

    public var byteCount: Int { stdout.count + stderr.count }

    public init(byteLimit: Int) {
        self.byteLimit = max(0, byteLimit)
    }

    /// The caller can further limit this write to the bytes still available
    /// across all commands. Only a change to the snapshot merits a new revision.
    /// - Returns: Whether the bytes or truncation flag changed.
    @discardableResult
    public mutating func append(_ data: Data, to stream: Stream, availableBytes: Int = .max) -> Bool {
        let remaining = min(byteLimit - byteCount, max(0, availableBytes))
        let accepted = data.prefix(remaining)
        let newlyTruncated = data.count > remaining && markTruncated()
        guard !accepted.isEmpty else { return newlyTruncated }
        switch stream {
        case .stdout: stdout.append(accepted)
        case .stderr: stderr.append(accepted)
        }
        return true
    }

    /// A lost stream or an incomplete source snapshot can also mean missing output.
    /// - Returns: Whether this is the first indication of missing output.
    @discardableResult
    public mutating func markTruncated() -> Bool {
        guard !truncated else { return false }
        truncated = true
        return true
    }
}
