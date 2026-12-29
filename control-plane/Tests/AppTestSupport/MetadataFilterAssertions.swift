import Foundation
import Testing
import Vapor
import VaporTesting

/// Checks the `filter` parameter of the list at `path`, which has to contain
/// the resource `id` with exactly `metadataFilterLabels` and
/// `metadataFilterAnnotations` (issue #1840).
package func expectMetadataFilters(
    _ app: Application, list path: String, find id: UUID, as token: String,
    sourceLocation: SourceLocation = #_sourceLocation
) async throws {
    func get(
        _ filters: [String], as token: String, parameter: String = "filter"
    ) async throws -> (status: HTTPStatus, ids: Set<String>) {
        var url = path
        for filter in filters {
            let encoded = try #require(filter.addingPercentEncoding(withAllowedCharacters: .alphanumerics))
            url += (url.contains("?") ? "&" : "?") + "\(parameter)=\(encoded)"
        }
        var result: (HTTPStatus, Set<String>) = (.internalServerError, [])
        try await app.test(.GET, url) { req in
            req.headers.bearerAuthorization = BearerAuthorization(token: token)
        } afterResponse: { response in
            let json = try? JSONSerialization.jsonObject(with: Data(response.body.string.utf8))
            let rows = json as? [[String: Any]] ?? (json as? [String: Any])?["items"] as? [[String: Any]] ?? []
            result = (response.status, Set(rows.compactMap { ($0["id"] as? String)?.uppercased() }))
        }
        return result
    }

    #expect(
        try await get([], as: token).ids.contains(id.uuidString), "The unfiltered list", sourceLocation: sourceLocation)
    let matching = [
        ["label:team=web"], ["annotation:owner=Kim, R&D = 1+1"], ["label:team"], ["annotation:owner"],
        ["!label:owner"], ["!annotation:team"],
        [#"annotation:a\=b\\c=1=1"#], [#"annotation:a\=b\\c"#], [#"annotation:a\=b\c"#],
        ["label:team=web", "label:tier=prod", "annotation:owner", "!label:data"],
    ]
    for filters in matching {
        let found = try await get(filters, as: token)
        #expect(found.status == .ok, "\(filters)", sourceLocation: sourceLocation)
        #expect(found.ids.contains(id.uuidString), "\(filters)", sourceLocation: sourceLocation)
    }
    let other = [
        ["label:team=db"], ["label:team="], ["annotation:team=web"], ["label:owner"], ["!label:team"],
        ["!annotation:owner"], ["label:team=web", "label:tier=dev"], ["annotation:a=b\\c=1=1"],
        [#"!annotation:a\=b\\c"#],
    ]
    for filters in other {
        let found = try await get(filters, as: token)
        #expect(found.status == .ok, "\(filters)", sourceLocation: sourceLocation)
        #expect(!found.ids.contains(id.uuidString), "\(filters)", sourceLocation: sourceLocation)
    }
    for filter in ["team=web", "label:", "label:=web", "!label:team=web", ""] {
        #expect(try await get([filter], as: token).status == .badRequest, "'\(filter)'", sourceLocation: sourceLocation)
    }
    // The parameter's own name can be percent-encoded too.
    let spelled = try await get(["label:team=db"], as: token, parameter: "%66ilter")
    #expect(!spelled.ids.contains(id.uuidString), "%66ilter=", sourceLocation: sourceLocation)

    // A filter finds nothing that its caller couldn't list without it, and a
    // wrong one is refused even where there is nothing to list.
    let name = "filter-outsider-\(UUID().uuidString.prefix(8))"
    let outsider = try await TestDataBuilder(db: app.db).createUser(username: name, email: "\(name)@example.com")
    let outsiderToken = try await outsider.generateAPIKey(on: app.db)
    let hidden = try await get(["label:team=web"], as: outsiderToken)
    #expect(hidden.ids.isEmpty, "Someone without access", sourceLocation: sourceLocation)
    let wrong = try await get(["team=web"], as: outsiderToken)
    #expect(wrong.status != .ok, "A wrong filter with nothing to list", sourceLocation: sourceLocation)
}

package let metadataFilterLabels = ["team": "web", "tier": "prod"]
package let metadataFilterAnnotations = ["owner": "Kim, R&D = 1+1", #"a=b\c"#: "1=1"]
