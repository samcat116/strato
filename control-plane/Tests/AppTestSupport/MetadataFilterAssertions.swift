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
    func get(_ filters: [String], as token: String) async throws -> (status: HTTPStatus, ids: Set<String>) {
        var url = path
        for filter in filters {
            let encoded = try #require(filter.addingPercentEncoding(withAllowedCharacters: .alphanumerics))
            url += (url.contains("?") ? "&" : "?") + "filter=\(encoded)"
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
        ["label:team=web", "label:tier=prod", "annotation:owner", "!label:data"],
    ]
    for filters in matching {
        let found = try await get(filters, as: token)
        #expect(found.status == .ok, "\(filters)", sourceLocation: sourceLocation)
        #expect(found.ids.contains(id.uuidString), "\(filters)", sourceLocation: sourceLocation)
    }
    let other = [
        ["label:team=db"], ["label:team="], ["annotation:team=web"], ["label:owner"], ["!label:team"],
        ["!annotation:owner"], ["label:team=web", "label:tier=dev"],
    ]
    for filters in other {
        let found = try await get(filters, as: token)
        #expect(found.status == .ok, "\(filters)", sourceLocation: sourceLocation)
        #expect(!found.ids.contains(id.uuidString), "\(filters)", sourceLocation: sourceLocation)
    }
    for filter in ["team=web", "label:", "label:=web", "!label:team=web", ""] {
        #expect(try await get([filter], as: token).status == .badRequest, "'\(filter)'", sourceLocation: sourceLocation)
    }

    // A filter finds nothing that its caller couldn't list without it.
    let name = "filter-outsider-\(UUID().uuidString.prefix(8))"
    let outsider = try await TestDataBuilder(db: app.db).createUser(username: name, email: "\(name)@example.com")
    let hidden = try await get(["label:team=web"], as: outsider.generateAPIKey(on: app.db))
    #expect(hidden.ids.isEmpty, "Someone without access", sourceLocation: sourceLocation)
}

package let metadataFilterLabels = ["team": "web", "tier": "prod"]
package let metadataFilterAnnotations = ["owner": "Kim, R&D = 1+1"]
