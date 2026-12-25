import AppTestSupport
import FluentPostgresDriver
import Foundation
import SQLKit
import Testing
import Vapor

@testable import App

@Suite("Remove backends with their interface migration", .serialized, .postgresFixture)
struct RemoveBackendsWithTheirInterfaceMigrationTests {
    @Test("Existing leftovers are removed, and later interface deletions take their backend along")
    func removesLeftoversAndCascades() async throws {
        var environment = Environment.testing
        environment.arguments = ["vapor"]
        let app = try await Application.make(
            environment,
            .shared(PostgresTestDatabases.appEventLoopGroup)
        )
        let databaseName = Environment.get("DATABASE_NAME") ?? "strato_test"
        await (try PostgresFixtureScope.requireCurrent()).register(app)
        app.databases.use(
            .postgres(configuration: PostgresTestDatabases.configuration(database: databaseName)),
            as: .psql
        )

        let schemaName = "lb_backend_cascade_\(UUID().uuidString.replacingOccurrences(of: "-", with: ""))"
        do {
            let sql = try #require(app.db as? any SQLDatabase)
            try await sql.raw("CREATE SCHEMA \(ident: schemaName)").run()

            try await app.db.withConnection { database in
                let connection = try #require(database as? any SQLDatabase)
                try await connection.raw("SET search_path TO \(ident: schemaName)").run()
                try await connection.raw("CREATE TABLE load_balancers (id uuid PRIMARY KEY)").run()
                try await connection.raw("CREATE TABLE vm_network_interfaces (id uuid PRIMARY KEY)").run()
                try await CreateLoadBalancerBackend().prepare(on: database)

                let loadBalancer = UUID()
                try await connection.raw("INSERT INTO load_balancers VALUES (\(bind: loadBalancer))").run()
                func addInterfaceBackend() async throws -> (interface: UUID, backend: UUID) {
                    let interface = UUID()
                    let backend = UUID()
                    try await connection.raw(
                        "INSERT INTO vm_network_interfaces VALUES (\(bind: interface))"
                    ).run()
                    try await connection.raw(
                        """
                        INSERT INTO load_balancer_backends (id, load_balancer_id, interface_id, health_status)
                        VALUES (\(bind: backend), \(bind: loadBalancer), \(bind: interface), 'online')
                        """
                    ).run()
                    return (interface, backend)
                }
                func deleteInterface(_ id: UUID) async throws {
                    try await connection.raw("DELETE FROM vm_network_interfaces WHERE id = \(bind: id)").run()
                }
                func backends() async throws -> Set<UUID> {
                    try await Set(
                        connection.raw("SELECT id FROM load_balancer_backends")
                            .all(decodingColumn: "id", as: UUID.self))
                }

                let leftover = try await addInterfaceBackend()
                let live = try await addInterfaceBackend()
                let address = UUID()
                try await connection.raw(
                    """
                    INSERT INTO load_balancer_backends (id, load_balancer_id, address, health_status)
                    VALUES (\(bind: address), \(bind: loadBalancer), '10.0.0.9', 'unknown')
                    """
                ).run()
                try await deleteInterface(leftover.interface)
                #expect(try await backends() == [leftover.backend, live.backend, address])

                let migration = RemoveBackendsWithTheirInterface()
                try await migration.prepare(on: database)
                #expect(try await backends() == [live.backend, address])

                try await deleteInterface(live.interface)
                #expect(try await backends() == [address])

                try await migration.revert(on: database)
                let reverted = try await addInterfaceBackend()
                try await deleteInterface(reverted.interface)
                #expect(try await backends() == [reverted.backend, address])
            }

            try await sql.raw("DROP SCHEMA \(ident: schemaName) CASCADE").run()
        } catch {
            if let sql = app.db as? any SQLDatabase {
                try? await sql.raw("DROP SCHEMA IF EXISTS \(ident: schemaName) CASCADE").run()
            }
            try? await app.asyncShutdown()
            throw error
        }
        try await app.asyncShutdown()
    }
}
