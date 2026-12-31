import Testing
import Vapor
import Fluent
import VaporTesting
import AppTestSupport
@testable import App

@Suite("HierarchyPathResolver Tests", .serialized, .postgresFixture)
final class HierarchyPathResolverTests {

    func withApp(_ test: (Application, TestDataBuilder) async throws -> Void) async throws {
        let app = try await Application.makeForTesting()
        do {
            TestFixtureDiagnostics.shared.configuring(app)
            try await configure(app)
            TestFixtureDiagnostics.shared.running(app)
            try await test(app, TestDataBuilder(db: app.db))
        } catch {
            TestFixtureDiagnostics.shared.report(error, on: app)
            try await app.shutdownForTesting()
            throw error
        }
        try await app.shutdownForTesting()
    }

    @Test("A path runs from the organization through its folders to the entity")
    func pathsWalkFromTheOrganization() async throws {
        try await withApp { app, builder in
            let org = try await builder.createOrganization(name: "Acme")
            let eng = try await builder.createOU(name: "Engineering", description: "d", organization: org)
            let backend = try await builder.createOU(
                name: "Backend", description: "d", organization: org, parentOU: eng)
            let nested = try await builder.createProject(name: "API", description: "d", ou: backend)
            let direct = try await builder.createProject(name: "Standalone", description: "d", organization: org)
            let vm = try await builder.createVM(name: "web-1", project: nested)

            let folders = ["organizational_unit Engineering", "organizational_unit Backend"]
            let cases: [(type: String, id: UUID, path: [String])] = [
                ("project", try nested.requireID(), ["organization Acme"] + folders + ["project API"]),
                ("vm", try vm.requireID(), ["organization Acme"] + folders + ["project API", "vm web-1"]),
                ("project", try direct.requireID(), ["organization Acme", "project Standalone"]),
                // An unknown type yields only the root.
                ("widget", UUID(), ["organization Acme"]),
            ]
            for (type, id, expected) in cases {
                let path = try await HierarchyPathResolver.buildEntityPath(
                    entityType: type, entityID: id, organizationID: org.requireID(), on: app.db)
                #expect(path.map { "\($0.type) \($0.name)" } == expected)
            }
        }
    }
}
