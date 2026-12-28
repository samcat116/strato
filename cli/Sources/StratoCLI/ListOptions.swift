import ArgumentParser
import Foundation
import StratoCLICore

struct ListOptions: ParsableArguments {
    @Option(name: .long, help: "Maximum number of results across all pages (defaults to all).")
    var limit: Int?

    @Option(name: .long, help: "Skip this many results before listing.")
    var offset = 0

    func collect<Item>(
        id: @escaping (Item) -> String?,
        _ fetch: (_ limit: Int, _ offset: Int) async throws -> ([Item], Int?, Int?)
    ) async throws -> [Item] {
        try await collectListItems(limit: limit, offset: offset, id: id, fetch: fetch)
    }
}

/// Invalid filters would silently broaden the result on some endpoints.
func listFilterID(_ value: String) throws -> String {
    guard UUID(uuidString: value) != nil else { throw ValidationError("Expected a UUID.") }
    return value
}

func listFilterValue<Value: RawRepresentable & CaseIterable>(_ value: String) throws -> Value
where Value.RawValue == String {
    guard let result = Value(rawValue: value) else {
        throw ValidationError("Expected one of \(Value.allCases.map(\.rawValue).joined(separator: ", ")).")
    }
    return result
}
