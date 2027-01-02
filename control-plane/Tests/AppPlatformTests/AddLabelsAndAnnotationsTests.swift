import AppTestSupport
import Fluent
import Foundation
import SQLKit
import Testing
import Vapor

@testable import App

@Suite("Add labels and annotations migration", .serialized, .postgresFixture)
struct AddLabelsAndAnnotationsTests {
    private static let containers = ["organizations", "organizational_units", "projects"]

    @Test("Existing VM tags become annotations, none becomes a label, and reverting restores them")
    func tagsBecomeAnnotations() async throws {
        let app = try await Application.makeForBareDatabaseTesting()
        do {
            let sql = try #require(app.db as? any SQLDatabase)
            let id = UUID()
            for table in Self.containers {
                try await sql.raw("CREATE TABLE \(ident: table) (id uuid PRIMARY KEY)").run()
                try await sql.raw("INSERT INTO \(ident: table) (id) VALUES (\(bind: id))").run()
            }
            try await sql.raw("CREATE TABLE vms (id uuid PRIMARY KEY, tags jsonb NOT NULL DEFAULT '{}')").run()
            try await sql.raw("CREATE INDEX idx_vms_fleet_tags ON vms USING gin (tags jsonb_path_ops)").run()
            try await sql.raw("INSERT INTO vms (id, tags) VALUES (\(bind: id), '{\"role\": \"web\"}')").run()

            func text(_ column: String, _ table: String) async throws -> String? {
                try await sql.raw("SELECT \(ident: column)::text AS value FROM \(ident: table)")
                    .first(decodingColumn: "value", as: String.self)
            }

            try await AddLabelsAndAnnotations().prepare(on: app.db)
            #expect(try await text("annotations", "vms") == "{\"role\": \"web\"}")
            #expect(try await text("labels", "vms") == "{}")
            for table in Self.containers {
                #expect(try await text("labels", table) == "{}")
                #expect(try await text("annotations", table) == "{}")
            }

            let indexes = try await sql.raw(
                "SELECT indexname FROM pg_indexes WHERE indexdef LIKE '%USING gin%'"
            ).all(decodingColumn: "indexname", as: String.self)
            #expect(
                Set(indexes)
                    == Set(
                        (["vms"] + Self.containers).flatMap { ["idx_\($0)_labels", "idx_\($0)_annotations"] }))

            try await AddLabelsAndAnnotations().revert(on: app.db)
            #expect(try await text("tags", "vms") == "{\"role\": \"web\"}")
        } catch {
            try? await app.shutdownForTesting()
            throw error
        }
        try await app.shutdownForTesting()
    }

    @Test("Existing site labels become annotations, none stays a label, and reverting restores them")
    func siteLabelsBecomeAnnotations() async throws {
        try await withTestApp { app in
            let builder = TestDataBuilder(db: app.db)
            let organization = try await builder.createOrganization(name: "Site Labels Org")
            _ = try await builder.createSite(organizationScope: .organization(organization.requireID()))
            let sql = try #require(app.db as? any SQLDatabase)
            func text(_ column: String) async throws -> String? {
                try await sql.raw("SELECT \(ident: column)::text AS value FROM sites")
                    .first(decodingColumn: "value", as: String.self)
            }

            try await AddLabelsToGroups().revert(on: app.db)
            try await AddManagedObjectStorageGateways().revert(on: app.db)
            try await AddPrivateObjectStorage().revert(on: app.db)
            try await AddObjectStorageUsage().revert(on: app.db)
            try await CreateServiceBucketRoles().revert(on: app.db)
            try await CreateObjectStorageRoles().revert(on: app.db)
            try await CreateObjectStorageKeys().revert(on: app.db)
            try await CreateObjectStorageBuckets().revert(on: app.db)
            try await RecordLabelChanges().revert(on: app.db)
            try await AddLabelsToNetworkResources().revert(on: app.db)
            try await sql.raw("UPDATE sites SET labels = '{\"provider\": \"equinix\"}'").run()
            try await AddLabelsToNetworkResources().prepare(on: app.db)
            #expect(try await text("annotations") == "{\"provider\": \"equinix\"}")
            #expect(try await text("labels") == "{}")

            try await AddLabelsToNetworkResources().revert(on: app.db)
            #expect(try await text("labels") == "{\"provider\": \"equinix\"}")
            try await sql.raw("UPDATE sites SET labels = jsonb_build_object(E'rack\\r\\nrow', 'a', 'b', 'c')").run()
            try await AddLabelsToNetworkResources().prepare(on: app.db)
            #expect(try await text("annotations") == "{\"b\": \"c\", \"rack row\": \"a\"}")

            try await AddLabelsToNetworkResources().revert(on: app.db)
            try await sql.raw("UPDATE sites SET labels = jsonb_build_object(E'a\\nb', '1', E'a\\rb', '2', 'a b', '3')")
                .run()
            try await AddLabelsToNetworkResources().prepare(on: app.db)
            let json = try #require(try await text("annotations"))
            let kept = try JSONDecoder().decode([String: String].self, from: Data(json.utf8))
            #expect(kept.count == 3 && kept["a b"] == "3" && Set(kept.values) == ["1", "2", "3"])
            #expect(kept.keys.allSatisfy { !$0.contains(where: \.isNewline) })

            // The longest keys stay short enough to be saved again.
            try await AddLabelsToNetworkResources().revert(on: app.db)
            try await sql.raw(
                """
                UPDATE sites SET labels = jsonb_build_object(
                    repeat('a', 126) || E'\\nb', '1', repeat('a', 126) || E'\\rb', '2')
                """
            ).run()
            try await AddLabelsToNetworkResources().prepare(on: app.db)
            let long = try JSONDecoder().decode(
                [String: String].self, from: Data(#require(await text("annotations")).utf8))
            #expect(Set(long.values) == ["1", "2"])
            try Validate.labels(nil, annotations: long)
        }
    }
}
