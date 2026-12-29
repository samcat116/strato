import Fluent
import FluentSQL
import Vapor

/// One condition on a resource's own labels or annotations (issue #1840),
/// spelled the same in every list and in a fleet run's selector:
///
/// - `label:<key>=<value>`: the label has this value.
/// - `label:<key>`: the label is there, whatever its value.
/// - `!label:<key>`: the label is missing.
///
/// and the same with `annotation:`. The first `=` ends the key; one that belongs
/// to the key is written `\=`, and a backslash `\\`. An empty value is a value, so
/// `label:<key>=` finds the label set to nothing. Nothing is inherited, so a
/// project's labels don't match the VMs in it.
///
/// Which rows match is not an access decision: the caller still has to be
/// allowed to read each one.
struct MetadataFilter: Sendable, Equatable {
    enum Kind: String, Sendable, CaseIterable {
        case label, annotation

        fileprivate var column: String { "\(rawValue)s" }
    }

    enum Condition: Sendable, Equatable {
        case equals(String)
        case present
        case missing
    }

    let kind: Kind
    let key: String
    let condition: Condition

    /// The most conditions one request may combine.
    static let maxCount = 20

    init(kind: Kind, key: String, condition: Condition) {
        self.kind = kind
        self.key = key
        self.condition = condition
    }

    /// Nil when `term` isn't about labels or annotations at all. Throws when it
    /// is, but isn't one of the forms above.
    init?(parsing term: some StringProtocol) throws {
        var body = Substring(term)
        let isMissing = body.hasPrefix("!")
        if isMissing { body.removeFirst() }
        guard let kind = Kind.allCases.first(where: { body.hasPrefix("\($0.rawValue):") }) else { return nil }
        let (key, value) = Self.split(body.dropFirst(kind.rawValue.count + 1))
        guard !key.isEmpty, !term.unicodeScalars.contains("\0") else {
            throw Abort(.badRequest, reason: "'\(term)' names no key")
        }
        switch (isMissing, value) {
        case (false, let value?): self.init(kind: kind, key: key, condition: .equals(value))
        case (false, nil): self.init(kind: kind, key: key, condition: .present)
        case (true, nil): self.init(kind: kind, key: key, condition: .missing)
        case (true, _?):
            throw Abort(
                .badRequest, reason: "'!\(kind.rawValue):<key>' finds what lacks a key, so it takes no value")
        }
    }

    /// The key, and what follows the first `=` that no backslash is in front of.
    private static func split(_ text: Substring) -> (key: String, value: String?) {
        var key = ""
        var rest = text
        while let character = rest.popFirst() {
            if character == "=" { return (key, String(rest)) }
            if character == "\\", let next = rest.first, next == "=" || next == "\\" {
                key.append(rest.removeFirst())
            } else {
                key.append(character)
            }
        }
        return (key, nil)
    }

    /// The condition in SQL, on the rows of `table`. `@>` can use the column's
    /// index; the other two are evaluated on the rows that the rest of the
    /// query leaves.
    func predicate(on table: String) throws -> SQLQueryString {
        let column: SQLQueryString = "\(ident: table).\(ident: kind.column)"
        switch condition {
        case .equals(let value):
            let json = String(decoding: try JSONEncoder().encode([key: value]), as: UTF8.self)
            return "\(column) @> \(bind: json)::jsonb"
        case .present: return "jsonb_exists(\(column), \(bind: key))"
        case .missing: return "NOT jsonb_exists(\(column), \(bind: key))"
        }
    }
}

extension QueryBuilder where Model: LabeledResource {
    /// Keeps the rows that match every one of `filters`.
    @discardableResult
    func filter(_ filters: [MetadataFilter]) throws -> Self {
        for filter in filters {
            self.filter(.sql(embed: try filter.predicate(on: Model.schemaOrAlias)))
        }
        return self
    }
}

extension Request {
    /// The `filter` query parameters of a list, all of which have to match.
    ///
    /// Read from the raw query, because Vapor's form decoder splits a repeated
    /// parameter at commas, which a value may contain.
    func metadataFilters() throws -> [MetadataFilter] {
        let filters = try (url.query ?? "").split(separator: "&").compactMap { pair -> MetadataFilter? in
            let parts = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            guard parts[0].removingPercentEncoding == "filter" else { return nil }
            let raw = parts.count == 2 ? parts[1].replacing("+", with: " ") : ""
            guard let term = raw.removingPercentEncoding, let filter = try MetadataFilter(parsing: term) else {
                throw Abort(
                    .badRequest,
                    reason: "'filter' must be label:<key>=<value>, label:<key> or !label:<key>, "
                        + "or the same with annotation:")
            }
            return filter
        }
        guard filters.count <= MetadataFilter.maxCount else {
            throw Abort(.badRequest, reason: "At most \(MetadataFilter.maxCount) filters can be combined")
        }
        return filters
    }
}
