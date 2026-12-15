import Vapor

/// Offset pagination for resource list endpoints (issue #700).
///
/// Every list endpoint pages by default: `limit` (default 50, max 500) and
/// `offset` (default 0) query parameters select the slice, and the response is
/// always a `PagedResponse` envelope. The page is sliced *after* authorization
/// filtering, so `total` counts the rows the caller is allowed to see —
/// SQL-level LIMIT/OFFSET can't compose with the in-memory `canFilter` scoping
/// and would return short pages.
struct ListPaging: Sendable {
    let limit: Int
    let offset: Int

    static let defaultLimit = 50
    static let maxLimit = 500

    /// Decodes `limit` alone, for the cursor-paged lists that take no offset.
    static func decodeLimit(from req: Request) throws -> Int {
        try req.intQuery("limit", default: defaultLimit, in: 1...maxLimit)
    }

    /// How many candidates one cursor-mode request may authorize (STR-346):
    /// four pages' worth, within [200, 2000]. A caller whose readable rows
    /// are sparse gets a short (even empty) page and a cursor to continue
    /// from, instead of a request whose work grows with the whole table.
    static func cursorScanBudget(limit: Int) -> Int {
        min(max(limit * 4, 200), 2000)
    }

    /// Decodes `limit`/`offset` from the request, clamping to sane bounds.
    /// Non-integer values are a 400, not a silent fallback.
    static func decode(from req: Request) throws -> ListPaging {
        ListPaging(
            limit: try req.intQuery("limit", default: defaultLimit, in: 1...maxLimit),
            offset: try req.intQuery("offset", default: 0, in: 0...Int.max)
        )
    }

    /// Wraps an already authorization-filtered, deterministically ordered list
    /// in the envelope, echoing the clamped limit/offset actually applied.
    func page<Item: Content & Sendable>(_ items: [Item]) -> PagedResponse<Item> {
        PagedResponse(items: slice(items), total: items.count, limit: limit, offset: offset)
    }

    /// Slice lightweight candidates before loading their response graphs.
    func slice<Item>(_ items: [Item]) -> [Item] {
        guard offset < items.count else { return [] }
        return Array(items[offset..<(offset + min(limit, items.count - offset))])
    }
}

/// The paged envelope: the requested slice plus the post-authorization total.
struct PagedResponse<Item: Content & Sendable>: Content {
    let items: [Item]
    let total: Int
    let limit: Int
    let offset: Int
}

/// A position in a newest-first keyset walk: a row's creation time in whole
/// microseconds, then its id. Opaque on the wire (`v1.<micros>.<uuid>`); a
/// malformed one is a 400.
struct ListCursor: Sendable, Equatable {
    let createdMicros: Int64
    let id: UUID

    init(createdMicros: Int64, id: UUID) {
        self.createdMicros = createdMicros
        self.id = id
    }

    init(decoding raw: String) throws {
        let parts = raw.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3, parts[0] == "v1",
            let micros = Int64(parts[1]),
            let id = UUID(uuidString: String(parts[2]))
        else {
            throw Abort(.badRequest, reason: "Invalid cursor")
        }
        self.init(createdMicros: micros, id: id)
    }

    var encoded: String { "v1.\(createdMicros).\(id.uuidString.lowercased())" }
}

/// The VM list page (STR-346). Offset mode fills `total` and `offset`; cursor
/// mode fills `nextCursor` instead, set until the walk is done.
struct VMListPage: Content, Sendable {
    let items: [VMDetailResponse]
    let total: Int?
    let limit: Int
    let offset: Int?
    let nextCursor: String?

    init(items: [VMDetailResponse], total: Int, limit: Int, offset: Int) {
        self.items = items
        self.total = total
        self.limit = limit
        self.offset = offset
        self.nextCursor = nil
    }

    init(items: [VMDetailResponse], limit: Int, nextCursor: String?) {
        self.items = items
        self.total = nil
        self.limit = limit
        self.offset = nil
        self.nextCursor = nextCursor
    }
}
