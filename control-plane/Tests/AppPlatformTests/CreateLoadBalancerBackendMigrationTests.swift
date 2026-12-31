import AppTestSupport
import SQLKit
import Testing
import Vapor

@testable import App

@Suite("Create load balancer backend migration", .serialized, .postgresFixture)
struct CreateLoadBalancerBackendMigrationTests {
    @Test("Creates both composite unique constraints with distinct short names")
    func createsCompositeUniqueConstraints() async throws {
        let app = try await Application.makeForBareDatabaseTesting()
        do {
            let sql = try #require(app.db as? any SQLDatabase)
            try await sql.raw("CREATE TABLE load_balancers (id uuid PRIMARY KEY)").run()
            try await sql.raw("CREATE TABLE vm_network_interfaces (id uuid PRIMARY KEY)").run()

            try await CreateLoadBalancerBackend().prepare(on: app.db)

            let constraints = try await sql.raw(
                """
                SELECT conname AS name, pg_get_constraintdef(oid, true) AS definition
                FROM pg_constraint
                WHERE conrelid = 'load_balancer_backends'::regclass AND contype = 'u'
                ORDER BY conname
                """
            ).all(decoding: UniqueConstraint.self)
            #expect(
                constraints == [
                    UniqueConstraint(
                        name: "uq_lb_backend_address",
                        definition: "UNIQUE (load_balancer_id, address)"
                    ),
                    UniqueConstraint(
                        name: "uq_lb_backend_interface",
                        definition: "UNIQUE (load_balancer_id, interface_id)"
                    ),
                ]
            )
        } catch {
            try? await app.shutdownForTesting()
            throw error
        }
        try await app.shutdownForTesting()
    }
}

private struct UniqueConstraint: Decodable, Equatable {
    let name: String
    let definition: String
}
