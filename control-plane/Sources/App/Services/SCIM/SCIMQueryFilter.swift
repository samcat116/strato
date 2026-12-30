import Fluent
import SQLKit
import SwiftSCIM
import Vapor

/// Shared expression traversal; handlers retain their resource-specific attributes and presence checks.
///
/// What Strato can't evaluate is refused. Leaving it out would answer with every
/// resource, and an identity provider that looks for one account takes the first.
enum SCIMQueryFilter {
    static func apply<M: Model>(
        _ filter: SCIMFilterExpression,
        to query: QueryBuilder<M>,
        attribute: (String, SCIMFilterOperator, SCIMComparisonValue, QueryBuilder<M>) throws -> QueryBuilder<M>,
        present: (String, QueryBuilder<M>) throws -> QueryBuilder<M>
    ) throws -> QueryBuilder<M> {
        switch filter {
        case .attribute(let path, let op, let value):
            return try attribute(path, op, value, query)
        case .logical(let op, let left, let right):
            switch op {
            case .and:
                let result = try apply(left, to: query, attribute: attribute, present: present)
                return try apply(right, to: result, attribute: attribute, present: present)
            case .or, .not:
                throw SCIMServerError.invalidFilter(detail: "SCIM logical filter operator '\(op)' is not supported")
            }
        case .not:
            throw SCIMServerError.invalidFilter(detail: "SCIM NOT filter is not supported")
        case .present(let path):
            return try present(path, query)
        case .group(let inner):
            return try apply(inner, to: query, attribute: attribute, present: present)
        case .empty:
            return query
        }
    }

    static func string<M: Model>(
        keyPath: KeyPath<M, FieldProperty<M, String>>,
        column: String,
        op: SCIMFilterOperator,
        value: String,
        to query: QueryBuilder<M>
    ) throws -> QueryBuilder<M> {
        switch op {
        case .equal:
            return query.filter(keyPath == value)
        case .notEqual:
            return query.filter(keyPath != value)
        case .contains:
            return query.filter(.caseInsensitiveContains(schema: M.schema, column: column, value: value))
        case .startsWith:
            return query.filter(.caseInsensitiveStartsWith(schema: M.schema, column: column, value: value))
        case .endsWith:
            return query.filter(.caseInsensitiveEndsWith(schema: M.schema, column: column, value: value))
        case .greaterThan, .greaterThanOrEqual, .lessThan, .lessThanOrEqual, .present:
            throw unsupported(op)
        }
    }

    static func id<M: Model>(
        op: SCIMFilterOperator, value: String, to query: QueryBuilder<M>
    ) throws -> QueryBuilder<M> {
        // Compared as text, so that something that is no UUID just matches nothing.
        let id: SQLQueryString = "\(ident: M.schema).\(ident: "id")::text"
        switch op {
        case .equal: return query.filter(.custom("\(id) = LOWER(\(bind: value))" as SQLQueryString))
        case .notEqual: return query.filter(.custom("\(id) <> LOWER(\(bind: value))" as SQLQueryString))
        default: throw unsupported(op)
        }
    }

    /// The identity provider's own ID of a resource, or whether it has one if `value` is nil.
    static func externalID<M: Model>(
        op: SCIMFilterOperator, value: String?, of type: SCIMExternalID.ResourceType, in organizationID: UUID,
        to query: QueryBuilder<M>
    ) throws -> QueryBuilder<M> {
        var match: SQLQueryString = ""
        switch (op, value) {
        case (.present, nil): break
        case (.equal, let value?), (.notEqual, let value?): match = " AND external.external_id = \(bind: value)"
        default: throw unsupported(op)
        }
        let exists: SQLQueryString = """
            EXISTS (
                SELECT 1 FROM scim_external_ids AS external
                WHERE external.internal_id = \(ident: M.schema).\(ident: "id")
                  AND external.organization_id = \(bind: organizationID)
                  AND external.resource_type = \(bind: type.rawValue)\(match)
            )
            """
        return query.filter(.custom(op == .notEqual ? "NOT \(exists)" as SQLQueryString : exists))
    }

    /// Sorts by the attribute in `sortBy`. Whatever has no value for it comes last in
    /// ascending order and first in descending order (RFC 7644, section 3.4.2.3),
    /// which is how PostgreSQL does it.
    static func sort<M: Model>(
        _ resources: QueryBuilder<M>, by query: SCIMServerQuery, schema: String,
        column: (String) -> SQLQueryString?
    ) throws -> QueryBuilder<M> {
        guard let sortBy = query.sortBy, !sortBy.isEmpty else { return resources }
        guard let column = column(attributeName(sortBy, schema: schema)) else {
            throw SCIMServerError.badRequest(
                detail: "SCIM can't sort by '\(sortBy)'", scimType: .invalidValue)
        }
        let order: SQLQueryString = query.sortOrder == .descending ? "\(column) DESC" : "\(column) ASC"
        return resources.sort(.custom(order))
    }

    /// Text to sort by. Upper and lower case differ, as `caseExact` in the schemas says,
    /// whatever language the database is set to.
    static func caseExact(_ text: SQLQueryString) -> SQLQueryString {
        "(\(text)) COLLATE \"C\""
    }

    /// The external ID of a resource, to sort by.
    static func externalIDColumn(
        of type: SCIMExternalID.ResourceType, schema: String, in organizationID: UUID
    ) -> SQLQueryString {
        caseExact(
            """
            SELECT MAX(external.external_id) FROM scim_external_ids AS external
                WHERE external.internal_id = \(ident: schema).\(ident: "id")
                  AND external.organization_id = \(bind: organizationID)
                  AND external.resource_type = \(bind: type.rawValue)
            """)
    }

    /// The attribute's name in lower case, without the schema that may precede it.
    static func attributeName(_ path: String, schema: String) -> String {
        let path = path.lowercased()
        let prefix = schema.lowercased() + ":"
        return path.hasPrefix(prefix) ? String(path.dropFirst(prefix.count)) : path
    }

    static func unsupported(attribute path: String) -> SCIMServerError {
        .invalidFilter(detail: "SCIM filter on '\(path)' is not supported")
    }

    static func unsupported(_ op: SCIMFilterOperator) -> SCIMServerError {
        .invalidFilter(detail: "SCIM filter operator '\(op.rawValue)' is not supported for this attribute")
    }
}
