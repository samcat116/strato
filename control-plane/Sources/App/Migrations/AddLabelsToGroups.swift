import Fluent
import SQLKit

/// Labels and annotations on groups (#2003), with their history.
///
/// Whoever is in a group carries its labels, and policies can match on those. A
/// group isn't a place that policies apply to, so its changes are recorded under
/// a type that only the history knows.
struct AddLabelsToGroups: AsyncMigration {
    static let historyType = "group"

    func prepare(on database: any Database) async throws {
        guard let sql = database as? any SQLDatabase else { preconditionFailure("SQL required") }
        try await AddLabelsAndAnnotations.addColumn("labels", to: Group.schema, on: sql)
        try await AddLabelsAndAnnotations.addColumn("annotations", to: Group.schema, on: sql)
        try await RecordLabelChanges.record(on: Group.schema, named: Self.historyType, in: sql)
    }

    func revert(on database: any Database) async throws {
        guard let sql = database as? any SQLDatabase else { preconditionFailure("SQL required") }
        try await RecordLabelChanges.stopRecording(on: Group.schema, in: sql)
        try await sql.raw("ALTER TABLE groups DROP COLUMN annotations, DROP COLUMN labels").run()
    }
}
