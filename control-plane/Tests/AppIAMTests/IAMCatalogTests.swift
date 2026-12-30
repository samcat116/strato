import AppTestSupport
import Foundation
import Testing
import Vapor
import VaporTesting

@testable import App

@Suite("IAM Catalog Tests", .serialized, .postgresFixture)
struct IAMCatalogTests {
    @Test("Anyone signed in reads what a policy can name, by service and with the roles that include it")
    func actions() async throws {
        try await withProjectApp(prefix: "catalog", role: "member") { app, _, fixture in
            let response = try await app.send(.GET, "/api/iam/actions", token: fixture.token)
            #expect(response.status == .ok)
            let services = try response.content.decode(IAMCatalogController.ActionCatalogResponse.self).services
            #expect(services.map(\.service) == services.map(\.service).sorted())
            let entries = services.flatMap(\.actions)
            #expect(
                Set(entries.map(\.action)) == IAMRoleRegistry.allActions.subtracting(IAMRoleRegistry.platformActions))
            #expect(services.allSatisfy { group in group.actions.allSatisfy { $0.service == group.service } })

            func entry(_ action: String) throws -> IAMCatalogController.ActionCatalogEntry {
                try #require(entries.first { $0.action == action })
            }
            #expect(try entry("vm:restart").roles == ["admin", "editor", "operator"])
            #expect(try entry("vm:restart").resourceTypes.contains("virtual_machine"))
            #expect(try entry("vm:exec").roles.isEmpty)
            #expect(try entry("org:read").membershipDerived && !entry("vm:read").membershipDerived)
        }
    }

    @Test("The version of the compiled policies is for system admins, and a policy with a condition raises it")
    func version() async throws {
        try await withProjectApp(prefix: "catalog", systemAdmin: true) { app, _, fixture in
            func version() async throws -> Int {
                let response = try await app.send(.GET, "/api/iam/policy-set/version", token: fixture.token)
                #expect(response.status == .ok)
                return try response.content.decode(IAMCatalogController.PolicySetVersionResponse.self).version
            }
            let before = try await version()
            let created = try await app.send(
                .POST, "/api/policies",
                json: [
                    "name": "nights", "effect": "block", "permissions": ["vm:stop"], "everyone": true,
                    "where": [["type": "project", "id": fixture.project.requireID().uuidString]], "when": "true",
                ], token: fixture.token)
            #expect(created.status == .created, "\(created.body.string)")
            #expect(try await version() == before + 1)
        }
    }

    @Test("Patterns name actions, whole services or everything, and a typo is refused")
    func patterns() throws {
        #expect(ActionPatterns.cover(["vm:read"], action: "vm:read"))
        #expect(!ActionPatterns.cover(["vm:read"], action: "vm:readBootVolume"))
        #expect(ActionPatterns.cover(["vm:*"], action: "vm:anythingNew") && ActionPatterns.cover(["*"], action: "a:b"))
        #expect(!ActionPatterns.cover(["vm:*"], action: "vmx:read") && !ActionPatterns.cover([], action: "vm:read"))
        #expect(try ActionPatterns.canonicalize(["vm:stop", "vm:read", "vm:stop"]) == ["vm:read", "vm:stop"])
        #expect(try ActionPatterns.canonicalize(["vm:read", "*"]) == ["*"])
        for typo in ["vm:reed", "wm:*", "vm", ""] {
            #expect(throws: Abort.self, "\(typo)") { try ActionPatterns.canonicalize([typo]) }
        }
    }
}
