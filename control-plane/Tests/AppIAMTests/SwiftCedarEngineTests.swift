import Foundation
import Testing

import AppTestSupport
@testable import App

/// IAM phase 4 (issue #481): the real Cedar engine behind the `CedarEngine`
/// seam. Phase 3 verified the generated schema, policies, and entity encoding
/// against the `cedar-policy` crate out-of-band; with swift-cedar as a
/// dependency that verification now lives here — including the full
/// (role × action) enumeration.
@Suite("Swift Cedar Engine Tests")
struct SwiftCedarEngineTests {

    /// The compiled static set, shared across tests — schema parse + strict
    /// validation runs once.
    private static let compiled: any CedarCompiledPolicySet = {
        do {
            return try SwiftCedarEngine().compile(
                schemaText: CedarSchemaBuilder.schemaText(),
                policies: CedarPolicyAssembler.staticPolicies)
        } catch {
            fatalError("static Cedar set failed to compile: \(error)")
        }
    }()

    private let userID = UUID()

    /// A minimal slice for one check: the principal, the resource (with the
    /// attributes the schema requires), and a context with the policies that
    /// apply: a built-in role for the user, or the ones given.
    private func evaluate(
        action: String,
        resourceType: CedarEntityType,
        resourceID: UUID = UUID(),
        role: IAMRole? = nil,
        policies: CedarValue? = nil,
        systemAdmin: Bool = false,
        memberOfOrgs: [UUID] = [],
        resourceAttrs: [String: CedarValue] = [:],
        resourceParents: [CedarEntityUID] = [],
        extraEntities: [CedarEntity] = []
    ) throws -> CedarCheckDecision {
        let principal = CedarEntityUID(type: .user, id: userID)
        let resource = CedarEntityUID(type: resourceType, id: resourceID)

        var attrs = resourceAttrs
        if resourceType == .user {
            // `User` is a resource type as well as a principal type, and its
            // schema attributes are required in both roles — the same rule the
            // entity-slice loader follows for a user standing as the resource.
            if attrs["memberOfOrgs"] == nil { attrs["memberOfOrgs"] = .set([]) }
            if attrs["systemAdmin"] == nil { attrs["systemAdmin"] = .bool(false) }
        }

        var entities: [CedarEntity] = [
            CedarEntity(
                uid: principal,
                attrs: [
                    "memberOfOrgs": .set(
                        memberOfOrgs.map { .entity(CedarEntityUID(type: .organization, id: $0)) }),
                    "systemAdmin": .bool(systemAdmin),
                ],
                parents: []),
            CedarEntity(uid: resource, attrs: attrs, parents: resourceParents),
        ]
        entities.append(contentsOf: extraEntities)

        var context: [String: CedarValue] = [:]
        if let role, PolicyPermission(role.rawValue).covers(action) {
            context["policies"] = policiesContext(allow: [principal])
        }
        if let policies { context["policies"] = policies }

        return try Self.compiled.authorize(
            principal: principal,
            action: action,
            resource: resource,
            context: .record(context),
            entitiesJSON: CedarText.json(entities))
    }

    @Test("The generated schema and static policies compile and validate strictly")
    func compiles() throws {
        #expect(Self.compiled is SwiftCedarEngine.Compiled)
    }

    @Test("Every (role, action) pair evaluates exactly as the registry says")
    func roleActionEnumeration() throws {
        for role in IAMRole.allCases {
            let granted = IAMRoleRegistry.actions(for: role)
            for action in IAMRoleRegistry.allActions.sorted() {
                // The first appliesTo type is the action's own resource type
                // (containers follow), so every request here is schema-valid.
                let resourceType = CedarSchemaBuilder.resourceTypes(for: action).first!
                let decision = try evaluate(action: action, resourceType: resourceType, role: role)
                let expected = granted.contains(action)
                #expect(
                    decision.allowed == expected,
                    "\(role.rawValue) on \(action): got \(decision.allowed), expected \(expected) \(decision.evaluationErrors)"
                )
                if expected {
                    #expect(decision.determiningPolicyIDs == ["policies-allow"])
                } else {
                    #expect(decision.tier == "default-deny")
                }
            }
        }
    }

    @Test("With no grants at all, every action denies by default")
    func defaultDeny() throws {
        for action in IAMRoleRegistry.allActions.sorted() {
            let resourceType = CedarSchemaBuilder.resourceTypes(for: action).first!
            let decision = try evaluate(action: action, resourceType: resourceType)
            #expect(!decision.allowed, "\(action) allowed with no grants")
            #expect(decision.determiningPolicyIDs.isEmpty)
        }
    }

    @Test("The system-admin bypass flows through the evaluator and names its policy")
    func systemAdmin() throws {
        let decision = try evaluate(action: "vm:delete", resourceType: .vm, systemAdmin: true)
        #expect(decision.allowed)
        #expect(decision.determiningPolicyIDs == ["platform-system-admin"])
        #expect(decision.tier == "platform")
    }

    @Test("Org membership grants exactly org:read and project:create, via the membership policy")
    func orgMembership() throws {
        let orgID = UUID()
        let read = try evaluate(
            action: "org:read", resourceType: .organization, resourceID: orgID,
            memberOfOrgs: [orgID])
        #expect(read.allowed)
        #expect(read.determiningPolicyIDs == ["org-membership"])
        #expect(read.tier == "platform")

        // project:create anywhere in the org: the folder's parent edge climbs
        // to an org the principal is a member of.
        let folderID = UUID()
        let orgEntity = CedarEntity(
            uid: CedarEntityUID(type: .organization, id: orgID), attrs: [:], parents: [])
        let create = try evaluate(
            action: "project:create", resourceType: .folder, resourceID: folderID,
            memberOfOrgs: [orgID],
            resourceParents: [CedarEntityUID(type: .organization, id: orgID)],
            extraEntities: [orgEntity])
        #expect(create.allowed)
        #expect(create.determiningPolicyIDs == ["org-membership"])

        // Nothing else comes with membership.
        let update = try evaluate(
            action: "org:update", resourceType: .organization, resourceID: orgID,
            memberOfOrgs: [orgID])
        #expect(!update.allowed)
    }

    @Test("A network read takes a grant like any other project resource")
    func networkReadNeedsAGrant() throws {
        // No principal-unscoped permit survives: global networks, and the
        // policy that made them world-readable, are gone (issue #765).
        let ungranted = try evaluate(action: "network:read", resourceType: .network)
        #expect(!ungranted.allowed)

        let granted = try evaluate(action: "network:read", resourceType: .network, role: .viewer)
        #expect(granted.allowed)
    }

    @Test("A block beats an allow, for everyone or by name")
    func blockWins() throws {
        let principal = CedarEntityUID(type: .user, id: userID)
        for blocked in [
            policiesContext(allow: [principal], blockEveryone: true),
            policiesContext(allow: [principal], block: [principal]),
        ] {
            let decision = try evaluate(action: "vm:start", resourceType: .vm, policies: blocked)
            #expect(!decision.allowed)
            #expect(decision.determiningPolicyIDs == ["policies-block"])
        }
        let stranger = CedarEntityUID(type: .user, id: UUID())
        #expect(
            try evaluate(
                action: "vm:start", resourceType: .vm, policies: policiesContext(allow: [principal], block: [stranger])
            ).allowed)
    }

    @Test("A group grant reaches the group's members through the parent edge")
    func groupGrant() throws {
        let groupID = UUID()
        let principal = CedarEntityUID(type: .user, id: userID)
        let vm = CedarEntityUID(type: .vm, id: UUID())
        let entities: [CedarEntity] = [
            CedarEntity(
                uid: principal,
                attrs: ["memberOfOrgs": .set([]), "systemAdmin": .bool(false)],
                parents: [CedarEntityUID(type: .group, id: groupID)]),
            CedarEntity(uid: CedarEntityUID(type: .group, id: groupID), attrs: [:], parents: []),
            CedarEntity(uid: vm, attrs: [:], parents: []),
        ]
        let group = CedarEntityUID(type: .group, id: groupID)
        let decision = try Self.compiled.authorize(
            principal: principal,
            action: "vm:read",
            resource: vm,
            context: .record(["policies": policiesContext(allow: [group])]),
            entitiesJSON: CedarText.json(entities))
        #expect(decision.allowed)
        #expect(decision.determiningPolicyIDs == ["policies-allow"])
    }

    @Test("A request whose action does not apply to the resource type errors instead of deciding")
    func schemaInvalidRequest() throws {
        #expect(throws: (any Error).self) {
            _ = try evaluate(action: "vm:viewConsole", resourceType: .volume)
        }
    }

    @Test("An unvalidatable policy set refuses to compile")
    func validationFailure() throws {
        let bogus = CedarPolicySource(
            id: "bogus",
            text: #"permit (principal, action == Action::"no:such-action", resource);"#)
        #expect(throws: (any Error).self) {
            _ = try SwiftCedarEngine().compile(
                schemaText: CedarSchemaBuilder.schemaText(),
                policies: [bogus])
        }
    }

    @Test("policyIssue screens a single bad policy without failing the good ones")
    func policyIssueScreening() throws {
        let schema = CedarSchemaBuilder.schemaText()
        let engine = SwiftCedarEngine()

        let good = CedarPolicyAssembler.staticPolicies[0]
        #expect(engine.policyIssue(schemaText: schema, policy: good) == nil)

        let unknownAction = CedarPolicySource(
            id: "role-bogus",
            text: #"permit (principal, action == Action::"no:such-action", resource);"#)
        #expect(engine.policyIssue(schemaText: schema, policy: unknownAction) != nil)

        let unparsable = CedarPolicySource(id: "role-broken", text: "permit (")
        #expect(engine.policyIssue(schemaText: schema, policy: unparsable) != nil)
    }
}
