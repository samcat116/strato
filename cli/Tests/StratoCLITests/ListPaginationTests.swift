import Testing

@testable import StratoCLICore

@Suite("List pagination")
struct ListPaginationTests {
    @Test("An unbounded list includes every page", arguments: [0, 500, 501, 1001])
    func allPages(total: Int) async throws {
        var offsets: [Int] = []
        let rows = try await collectListItems { size, offset in
            offsets.append(offset)
            #expect(size == 500)
            return (Array(offset..<min(total, offset + size)), total, offset)
        }
        #expect(rows == Array(0..<total))
        #expect(offsets == Array(stride(from: 0, to: max(total, 1), by: 500)))
    }

    @Test("A limit applies to the entire result, advancing by actual page length")
    func limitAndOffset() async throws {
        var sizes: [Int] = []
        let rows = try await collectListItems(limit: 550, offset: 11) { size, offset in
            sizes.append(size)
            return (Array(offset..<(offset + min(size, 300))), 1000, offset)
        }
        #expect(rows == Array(11..<561))
        #expect(sizes == [500, 250])
    }

    @Test("Invalid bounds fail before the first request")
    func invalidBounds() async {
        for (limit, offset) in [(0, 0), (10, -1), (-1, 0), (1, Int.max)] {
            await #expect(throws: CLIError.self) {
                try await collectListItems(limit: limit, offset: offset) { _, _ in
                    Issue.record("Unexpected request")
                    return ([Int](), 0, 0)
                }
            }
        }
    }

    @Test("A second-page failure or a stalled walk never returns partial results")
    func partialFailure() async {
        for scenario in ["failed", "empty", "replayed", "changed", "no total"] {
            await #expect(throws: CLIError.self) {
                try await collectListItems { _, offset in
                    if offset == 0 { return ([1], 2, 0) }
                    switch scenario {
                    case "failed": throw CLIError.network("offline")
                    case "changed": return ([2], 3, 1)
                    case "empty": return ([], 2, 1)
                    case "replayed": return ([1], 2, 0)
                    default: return ([2], nil, 1)
                    }
                }
            }
        }
    }

    @Test("Reordered resources across pages fail even when the count is stable")
    func reordered() async {
        await #expect(throws: CLIError.self) {
            try await collectListItems(id: { (item: String) in item }) { _, offset in
                (offset == 0 ? ["a", "b"] : ["b"], 3, offset)
            }
        }
    }

    @Test("Cursor walks continue past empty pages and reject loops")
    func cursorWalks() async throws {
        let rows = try await collectCursorItems { cursor -> ([Int], String?) in
            switch cursor {
            case "": return ([1], "a")
            case "a": return ([], "b")
            default: return ([2], nil)
            }
        }
        #expect(rows == [1, 2])
        await #expect(throws: CLIError.self) {
            try await collectCursorItems { _ in ([1], "again") }
        }
    }
}
