/// The server-side page-size cap (ListLimitQuery).
public let listPageLimit = 500

/// For a command that filters the whole list and cuts the slice itself.
public func requireListSlice(limit: Int?, offset: Int) throws {
    guard offset >= 0 else { throw CLIError.config("--offset must be nonnegative.") }
    if let limit, limit <= 0 { throw CLIError.config("--limit must be positive.") }
}

/// Collect the requested slice before printing anything, so a later request
/// failure can't leave a partial inventory on stdout.
public func collectListItems<Item>(
    limit: Int? = nil,
    offset: Int = 0,
    id: ((Item) -> String?)? = nil,
    fetch: (_ limit: Int, _ offset: Int) async throws -> ([Item], Int?, Int?)
) async throws -> [Item] {
    try requireListSlice(limit: limit, offset: offset)

    var items: [Item] = []
    var expectedTotal: Int?
    var seen: Set<String> = []
    var next = offset
    while true {
        try Task.checkCancellation()
        let size = min(listPageLimit, (limit ?? Int.max) - items.count)
        guard next <= Int.max - size else { throw CLIError.config("Page offset is too large.") }
        let (batch, total, returnedOffset) = try await fetch(size, next)
        guard let total, total >= 0, returnedOffset == next, batch.count <= size,
            batch.count <= max(0, total - next)
        else {
            throw CLIError.unexpectedResponse("The server returned an inconsistent list page at offset \(next).")
        }
        if let expectedTotal, expectedTotal != total {
            throw CLIError.config("The inventory changed during pagination. Run the list command again.")
        }
        // An item moving to an earlier page can repeat a row at a page
        // boundary without affecting the total number of results.
        if let id {
            for item in batch {
                if let key = id(item), !seen.insert(key).inserted {
                    throw CLIError.config("A resource appeared twice during pagination. Run the list command again.")
                }
            }
        }
        expectedTotal = total
        items.append(contentsOf: batch)
        next += batch.count
        if next >= total || items.count == limit { return items }
        guard !batch.isEmpty else {
            throw CLIError.unexpectedResponse("The server returned an empty list page before the end of the list.")
        }
    }
}

/// A sparse page can contain zero visible VMs and still have a continuation.
public func collectCursorItems<Item>(
    fetch: (_ cursor: String) async throws -> ([Item], String?)
) async throws -> [Item] {
    var rows: [Item] = []
    var visited: Set<String> = []
    var cursor = ""
    while visited.insert(cursor).inserted {
        try Task.checkCancellation()
        let (batch, next) = try await fetch(cursor)
        rows.append(contentsOf: batch)
        guard let next else { return rows }
        cursor = next
    }
    throw CLIError.unexpectedResponse("The server returned a repeated list cursor.")
}
