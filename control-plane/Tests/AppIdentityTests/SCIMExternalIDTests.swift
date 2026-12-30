import AppTestSupport
import Fluent
import Foundation
import Testing
import Vapor

@testable import App

@Suite("SCIM external IDs", .serialized, .postgresFixture)
struct SCIMExternalIDTests {
    private struct Mapping: Equatable {
        let externalID: String
        let resource: UUID
    }

    private func upsert(_ mappings: [Mapping], in organizationID: UUID, on db: any Database) async throws {
        try await withThrowingTaskGroup(of: Void.self) { group in
            for mapping in mappings {
                group.addTask {
                    try await SCIMExternalID.upsert(
                        organizationID: organizationID, resourceType: .user, externalId: mapping.externalID,
                        internalId: mapping.resource, on: db)
                }
            }
            try await group.waitForAll()
        }
    }

    private func stored(on db: any Database) async throws -> [Mapping] {
        try await SCIMExternalID.query(on: db).all()
            .map { Mapping(externalID: $0.externalId, resource: $0.internalId) }
    }

    @Test("When several resources claim one external ID at once, one gets it")
    func sameExternalID() async throws {
        try await withTestApp { app in
            let organizationID = try await TestDataBuilder(db: app.db).createOrganization().requireID()
            let claims = (0..<6).map { _ in Mapping(externalID: "race", resource: UUID()) }
            try await upsert(claims, in: organizationID, on: app.db)
            let rows = try await stored(on: app.db)
            #expect(rows.count == 1)
            #expect(claims.contains(try #require(rows.first)))
        }
    }

    @Test("Simultaneous changes of one resource's external ID leave exactly one")
    func sameResource() async throws {
        try await withTestApp { app in
            let organizationID = try await TestDataBuilder(db: app.db).createOrganization().requireID()
            let resource = UUID()
            let changes = (0..<6).map { Mapping(externalID: "id-\($0)", resource: resource) }
            try await upsert(changes, in: organizationID, on: app.db)
            let rows = try await stored(on: app.db)
            #expect(rows.count == 1)
            #expect(changes.contains(try #require(rows.first)))
        }
    }

    @Test("Two resources can swap their external IDs at the same time")
    func swap() async throws {
        try await withTestApp { app in
            let organizationID = try await TestDataBuilder(db: app.db).createOrganization().requireID()
            let first = UUID(), second = UUID()
            for mapping in [Mapping(externalID: "a", resource: first), Mapping(externalID: "b", resource: second)] {
                try await upsert([mapping], in: organizationID, on: app.db)
            }
            try await upsert(
                [Mapping(externalID: "b", resource: first), Mapping(externalID: "a", resource: second)],
                in: organizationID, on: app.db)
            // Whoever comes second takes what the first one just got or left.
            let rows = try await stored(on: app.db)
            #expect(Set(rows.map(\.externalID)).count == rows.count)
            #expect(Set(rows.map(\.resource)).count == rows.count)
            #expect(rows.contains(Mapping(externalID: "a", resource: second)))
            #expect(rows.contains(Mapping(externalID: "b", resource: first)))
        }
    }

    @Test("A change that fails keeps the external ID from before")
    func rollback() async throws {
        try await withTestApp { app in
            let organizationID = try await TestDataBuilder(db: app.db).createOrganization().requireID()
            let before = Mapping(externalID: "old", resource: UUID())
            try await upsert([before], in: organizationID, on: app.db)
            await #expect(throws: Abort.self) {
                try await app.db.transaction { transaction in
                    try await SCIMExternalID.upsert(
                        organizationID: organizationID, resourceType: .user, externalId: "new",
                        internalId: before.resource, on: transaction)
                    throw Abort(.conflict)
                }
            }
            #expect(try await stored(on: app.db) == [before])
        }
    }
}
