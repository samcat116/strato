import Fluent
import SQLKit

/// Records, per sandbox checkpoint, when the last identity credential its guest
/// was handed expires (STR-382). Existing rows stay null, which is "no record":
/// harmless for them, because none of their guests had an identity channel.
struct AddSandboxSnapshotGuestCredentialExpiry: AsyncMigration {
    func prepare(on database: any Database) async throws {
        guard let sql = database as? any SQLDatabase else {
            preconditionFailure("AddSandboxSnapshotGuestCredentialExpiry requires SQLKit")
        }
        try await sql.raw(
            "ALTER TABLE sandbox_snapshots ADD COLUMN guest_credential_not_after timestamp with time zone"
        ).run()
    }

    func revert(on database: any Database) async throws {
        guard let sql = database as? any SQLDatabase else {
            preconditionFailure("AddSandboxSnapshotGuestCredentialExpiry requires SQLKit")
        }
        try await sql.raw(
            "ALTER TABLE sandbox_snapshots DROP COLUMN guest_credential_not_after"
        ).run()
    }
}
