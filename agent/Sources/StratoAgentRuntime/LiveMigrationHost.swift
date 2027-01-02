import Foundation
import StratoAgentCore
import StratoAgentSPIFFE
import StratoShared

/// Where a migrating guest stands on this host, read from its hypervisor.
enum MigratingGuestPresence: Sendable, Equatable {
    /// The guest is executing here.
    case running
    /// The guest is executing here, and its hypervisor is still sending it away.
    case sending
    /// The guest's memory is here but it is not executing: an outgoing guest
    /// that was handed over, or an incoming one that has not started.
    case suspended
    /// A definition without a running guest.
    case stopped
    case absent
}

struct LiveMigrationProgress: Sendable, Equatable {
    var transferredBytes: Int64
    var remainingBytes: Int64
    /// How long the guest stood still. Only an estimate while it is being sent.
    var downtimeMs: Int64?
}

/// The source hypervisor's half of one migration. Holds the hypervisor
/// connection the migration is tied to until `close`.
protocol OutgoingMigration: Sendable {
    var offer: LiveMigrationOffer { get }
    var diskSocket: String? { get }
    /// Where the source's hypervisor will connect to send the guest.
    var socketPath: String { get }
    /// Sends the guest. Returning means the guest is paused here and complete
    /// on the target, which has not started it yet.
    func perform(accepted: LiveMigrationAcceptance) async throws -> Data
    /// How far the transfer is. Answers until `confirm`.
    func progress() async -> LiveMigrationProgress?
    /// Ends the migration on this side: removes the guest here, or resumes it.
    func confirm(moved: Bool, cookie: Data) async throws
    func close() async
}

/// The target hypervisor's half of one migration.
protocol IncomingMigration: Sendable {
    var acceptance: LiveMigrationAcceptance { get }
    var diskSocket: String? { get }
    /// Where this host's hypervisor listens for the guest.
    var socketPath: String { get }
    /// Starts the guest, or discards it. The answer is what `guestPresence`
    /// says afterwards; the returned cookie is for the source.
    func finish(succeeded: Bool, cookie: Data) async throws -> Data
    func close() async
}

/// What a live migration needs from the host it runs on. The coordinator holds
/// every decision about who may run the guest; this only carries them out.
protocol LiveMigrationHost: Sendable {
    func currentSVID() async throws -> X509SVID
    /// Waits for reconciliation already queued for the VM to finish. New work
    /// is frozen by then.
    func waitForVMLane(_ vmId: String) async
    /// Throws when the hypervisor cannot answer, which is never taken to mean
    /// that the guest is gone.
    func guestPresence(_ vmId: String) async throws -> MigratingGuestPresence

    // Source
    func prepareLocalSource(_ disk: MigrationDisk, vmId: String, move: UUID) async throws
    func finishLocalDisk(_ disk: MigrationDisk, move: UUID, remove: Bool, source: Bool) async throws
    func beginOutgoing(migrationId: UUID, vmId: String) async throws -> any OutgoingMigration
    func resumeGuest(_ vmId: String) async throws
    /// Removes everything of the guest from this host except what it shares
    /// with the target: its disks and its logical switch ports.
    func releaseGuest(_ vmId: String) async throws

    // Target
    /// Whether this host knows nothing at all about the VM. What it does know
    /// about, a failed migration must not take down with it.
    func canReceive(_ vmId: String) async throws -> Bool
    func prepareIncoming(_ desired: DesiredVMMigration, offer: LiveMigrationOffer) async throws
        -> any IncomingMigration
    /// The guest runs here: take its network ports over.
    func guestArrived(_ vmId: String) async
    /// Undoes `prepareIncoming`, in full or in part.
    func discardIncoming(_ vmId: String) async throws
    /// The control plane is done with a migration that ended here. Throwing
    /// keeps the record, and the VM frozen, until a later attempt succeeds.
    func migrationClosed(_ record: LiveMigrationRecord) async throws

    /// Something the control plane is waiting for changed.
    func liveMigrationsDidChange() async
}
