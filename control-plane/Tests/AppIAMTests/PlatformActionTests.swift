import Fluent
import Foundation
import Testing
import Vapor
import VaporTesting

import AppTestSupport
@testable import App

/// The deployment's own surfaces are ordinary decisions on the platform node
/// (STR-410). Only the tier-1 `platform-system-admin` policy reaches it, and
/// nothing can be attached to it, so no role, guardrail, or authored policy may
/// look as if it did.
@Suite("Platform Action Tests", .serialized, .postgresFixture)
struct PlatformActionTests {

    @Test("Platform actions apply to the platform node alone, and to nothing a role can hold")
    func vocabulary() {
        for action in IAMRoleRegistry.platformActions {
            #expect(IAMRoleRegistry.allActions.contains(action))
            #expect(CedarSchemaBuilder.resourceTypes(for: action) == [.platform])
            #expect(IAMRoleRegistry.roles(granting: action).isEmpty)
            #expect(
                CredentialRestriction.readOnly.permits(action: action)
                    == IAMRoleRegistry.platformReadActions.contains(action))
        }
        #expect(!CedarSchemaBuilder.resourceTypes(for: "iam:setPolicy").contains(.platform))
        #expect(!CedarSchemaBuilder.descendantTypes(of: .organization).contains(.platform))
    }

    @Test("A request cannot name the platform as a node")
    func platformIsNotAddressable() {
        let id = IAMNode.platform.id
        #expect(throws: Abort.self) {
            try IAMNode(resourceType: "platform", resourceId: id.uuidString)
        }
        #expect(throws: Abort.self) {
            try CredentialRestriction.validated(actions: ["*"], nodeType: "platform", nodeID: id)
        }
    }

    @Test("Roles, guardrails and authored policies cannot name what they cannot reach")
    func unreachablePolicyIsRefused() async throws {
        #expect(throws: CedarRoleTextError.platformAction) {
            try RoleStore.prepare(
                id: UUID(), actions: ["vm:read", "platform:readAuditEvents"], cedarText: nil,
                existingRoles: RoleDescriptor.seededDefaults(), engine: SwiftCedarEngine())
        }

        try await withTestApp { app in
            let organization = try await TestDataBuilder(db: app.db).createOrganization(name: "Platform Org")
            let organizationID = try organization.requireID()
            let node = IAMNode(type: .organization, id: organizationID)

            for pattern in ["platform:*", "platform:readAuditEvents"] {
                await #expect(throws: GuardrailError.platformAction) {
                    try await GuardrailStore.create(
                        name: "ceiling", description: nil, effect: nil, node: node,
                        actions: [pattern], principalMatch: .any, resourceMatch: .any,
                        createdBy: nil, on: app.db)
                }
            }

            func author(_ actions: String, on resource: String) async throws {
                _ = try await GuardrailStore.createAuthored(
                    name: "authored", description: nil, node: node,
                    cedarText: "forbid (principal, action in [\(actions)], resource \(resource));",
                    createdBy: nil, engine: SwiftCedarEngine(), on: app.db)
            }
            let inside = "in \(node.cedarUID.cedarLiteral)"

            // Beside an action that does apply there, Cedar itself accepts the
            // text, so the store has to refuse the part that never fires.
            let mixed = #"Action::"vm:read", Action::"platform:readAuditEvents""#
            await #expect(throws: GuardrailError.platformAction) { try await author(mixed, on: inside) }
            await #expect(throws: GuardrailError.unknownAction("vm:list")) {
                try await author(#"Action::"vm:read", Action::"vm:list""#, on: inside)
            }
            await #expect(throws: PolicyError.platformAction) {
                try await PolicyStore.prepare(
                    id: UUID(), cedarText: "permit (principal, action in [\(mixed)], resource \(inside));",
                    ownerType: .organization, ownerID: organizationID,
                    engine: SwiftCedarEngine(), on: app.db)
            }

            // Text that pins the platform itself is outside every owner's
            // subtree.
            let platform = IAMNode.platform
            await #expect(
                throws: GuardrailError.authoredOutOfScope(
                    attach: "organization/\(organizationID)",
                    resource: "\(platform.cedarUID.type)/\(platform.id)")
            ) {
                try await author(#"Action::"agent:read""#, on: "== \(platform.cedarUID.cedarLiteral)")
            }
        }
    }

    @Test("Each admin surface asks its own action and logs the answer, allowed or refused")
    func adminSurfacesLogDecisions() async throws {
        try await withTestApp { app in
            app.iamDecisionLogConfig.recordDecisions = true
            let builder = TestDataBuilder(db: app.db)
            let admin = try await builder.createUser(
                username: "platform-admin", email: "platform-admin@example.com", isSystemAdmin: true)
            let user = try await builder.createUser(
                username: "platform-user", email: "platform-user@example.com")

            let surfaces: [(path: String, action: String)] = [
                ("/api/audit-events", "platform:readAuditEvents"),
                ("/api/label-changes", "platform:readAuditEvents"),
                ("/api/iam/decision-logs", "platform:readDecisions"),
                ("/api/iam/policy-set/version", "platform:readDecisions"),
                ("/api/hierarchy/validate", "platform:readHierarchy"),
                ("/api/organizations/all", "platform:readOrganizations"),
                ("/api/workload-registrations", "platform:readWorkloadIdentities"),
                ("/api/workload-identity", "platform:readWorkloadIdentities"),
                ("/api/release", "platform:readRelease"),
                ("/api/release/hosts", "platform:readRelease"),
            ]
            for (caller, status, verdict) in [
                (admin, HTTPStatus.ok, "allow"), (user, HTTPStatus.forbidden, "deny"),
            ] {
                let token = try await caller.generateAPIKey(on: app.db)
                let subject = try caller.requireID().uuidString
                for surface in surfaces {
                    try await app.test(.GET, surface.path) { req in
                        req.headers.bearerAuthorization = BearerAuthorization(token: token)
                    } afterResponse: { res in
                        #expect(res.status == status, "\(surface.path)")
                    }
                    await app.iamDecisionRecorder.flush()
                    let row = try await IAMDecisionLog.query(on: app.db)
                        .filter(\.$subject == subject)
                        .filter(\.$action == surface.action)
                        .filter(\.$path == surface.path)
                        .first()
                    #expect(row?.decision == verdict, "\(surface.path)")
                    #expect(row?.nodeType == IAMNodeType.platform.rawValue)
                }
            }
        }
    }

    @Test("A credential with an action list reaches only the admin reads it names")
    func restrictedCredentialOnAdminSurface() async throws {
        try await withTestApp { app in
            let admin = try await TestDataBuilder(db: app.db).createUser(
                username: "platform-key", email: "platform-key@example.com", isSystemAdmin: true)

            func status(_ path: String, _ actions: [String]) async throws -> HTTPStatus {
                let token = try await admin.generateAPIKey(
                    on: app.db,
                    restriction: CredentialRestriction.validated(actions: actions, nodeType: nil, nodeID: nil))
                var status = HTTPStatus.ok
                try await app.test(.GET, path) { req in
                    req.headers.bearerAuthorization = BearerAuthorization(token: token)
                } afterResponse: { res in
                    status = res.status
                }
                return status
            }

            #expect(try await status("/api/audit-events", ["vm:read"]) == .forbidden)
            #expect(try await status("/api/audit-events", ["platform:readAuditEvents"]) == .ok)
            #expect(try await status("/api/iam/decision-logs", ["platform:readAuditEvents"]) == .forbidden)
            #expect(try await status("/api/audit-events", ["read"]) == .ok)
        }
    }
}
