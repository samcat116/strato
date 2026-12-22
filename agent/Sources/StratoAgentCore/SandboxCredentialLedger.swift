import Foundation
import StratoShared

/// How long the identity credentials a sandbox has been handed can stay valid
/// (STR-382).
///
/// A checkpoint copies guest memory, and with it the private key of every
/// X.509-SVID any process in the guest still holds. Nothing can scrub a
/// workload's heap and SVIDs cannot be revoked one by one, so expiry is the
/// only bound on what a fork of that checkpoint could impersonate. This is
/// where the host keeps that bound, and each capture reports it.
///
/// Two rules make the answer trustworthy:
///
/// - **Record, then deliver.** Whatever hands a guest an SVID calls
///   ``recordDelivery(sandboxId:notAfter:)`` first and does not deliver if it
///   throws. A crash between the two over-reports, which only delays a fork.
/// - **The bound never moves back**, for the sandbox's whole life on this host.
///   A restore in place brings back older memory with older credentials, and an
///   agent restart forgets what it delivered; neither may shorten it.
public struct SandboxCredentialLedger: Sendable {
    /// Recorded for a sandbox that has been handed no credential. An instant
    /// that is always in the past, so every comparison works without a special
    /// case, and distinct from having no record at all.
    public static let noneHeld = Date(timeIntervalSince1970: 0)

    private struct Record: Codable {
        let version: Int
        /// Whole seconds since the Unix epoch, rounded up.
        let latestNotAfter: Int64
    }

    public enum LedgerError: Error, Equatable {
        case unreadable
        case invalidExpiry
    }

    private let directory: String

    public init(directory: String) { self.directory = directory }

    /// Start a sandbox's record. Keeps an existing one, because checkpoints
    /// taken before a re-create can still be restored into it. That includes an
    /// unreadable one: overwriting it would turn "unknown" into "none held".
    public func open(sandboxId: String) throws {
        guard !FileManager.default.fileExists(atPath: recordPath(sandboxId)) else { return }
        try save(sandboxId: sandboxId, notAfter: Self.noneHeld)
    }

    /// Durably note a credential about to be delivered.
    ///
    /// Nothing calls this yet, on purpose: guests have no identity channel
    /// until STR-170 adds one, and that channel must call this before every
    /// delivery.
    public func recordDelivery(sandboxId: String, notAfter: Date) throws {
        guard notAfter > Self.noneHeld, notAfter < .distantFuture else { throw LedgerError.invalidExpiry }
        if let recorded = try load(sandboxId: sandboxId), recorded >= notAfter { return }
        try save(sandboxId: sandboxId, notAfter: notAfter)
    }

    /// The recorded bound, or nil when this sandbox has no record.
    public func load(sandboxId: String) throws -> Date? {
        let data: Data
        do {
            data = try Data(contentsOf: URL(fileURLWithPath: recordPath(sandboxId)))
        } catch CocoaError.fileReadNoSuchFile {
            return nil
        }
        guard let record = try? JSONDecoder().decode(Record.self, from: data), record.version == 1,
            record.latestNotAfter >= 0
        else { throw LedgerError.unreadable }
        return Date(timeIntervalSince1970: TimeInterval(record.latestNotAfter))
    }

    /// What a checkpoint of this sandbox reports. Nil refuses forks of it.
    ///
    /// A missing record is harmless only when the guest has no identity channel
    /// at all, which is every sandbox adopted from an agent predating this
    /// ledger. A record that exists but cannot be read is never harmless.
    public func notAfterForCapture(sandboxId: String, guestControlProtocolVersion: Int) -> Date? {
        do {
            if let recorded = try load(sandboxId: sandboxId) { return recorded }
        } catch {
            return nil
        }
        return SandboxGuestControlProtocol.canHoldIdentityCredential(guestControlProtocolVersion)
            ? nil : Self.noneHeld
    }

    /// Drop the record of a guest that is gone but was never deleted, such as a
    /// failed create, so it does not outlive the sandbox. Only "none held" may
    /// go, because the next create writes the same thing back. A real expiry
    /// still bounds the sandbox's earlier checkpoints, and an unreadable record
    /// might be one.
    public func removeIfNoneHeld(sandboxId: String) throws {
        guard let recorded = try? load(sandboxId: sandboxId), recorded == Self.noneHeld else { return }
        try remove(sandboxId: sandboxId)
    }

    public func remove(sandboxId: String) throws {
        let path = recordPath(sandboxId)
        guard FileManager.default.fileExists(atPath: path) else { return }
        try FileManager.default.removeItem(atPath: path)
        try DurableFileWriter().synchronizeRemoval(at: path)
    }

    private func save(sandboxId: String, notAfter: Date) throws {
        let record = Record(
            version: 1, latestNotAfter: Int64(notAfter.timeIntervalSince1970.rounded(.up)))
        try DurableFileWriter().write(
            JSONEncoder().encode(record), to: recordPath(sandboxId), permissions: 0o600)
    }

    private func recordPath(_ sandboxId: String) -> String { directory + "/" + sandboxId + ".json" }
}
