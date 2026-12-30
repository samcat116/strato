import Fluent
import SQLKit

extension Database {
    /// The control plane relies on PostgreSQL for locking, conditional writes and array types.
    func requireSQL() throws -> any SQLDatabase {
        let sql = self as? any SQLDatabase
        guard let sql, sql.dialect.name == "postgresql" else {
            throw PostgreSQLRequired(actualDialect: sql?.dialect.name)
        }
        return sql
    }
}

struct PostgreSQLRequired: Error, CustomStringConvertible {
    let actualDialect: String?

    var description: String {
        let actual = actualDialect.map { "'\($0)'" } ?? "a non-SQL database"
        return "The control plane requires PostgreSQL, but the database reports \(actual)"
    }
}
