import Foundation
import Testing

@testable import App

/// IAM phase 3 (issue #480): the generated Cedar schema, and the built-in roles
/// over its actions.
@Suite("Cedar Schema Tests")
struct CedarSchemaTests {

    /// All groups `name` is transitively a member of, per the declarations.
    private func closure(of name: String, in decls: [CedarSchemaBuilder.ActionDecl]) -> Set<String> {
        let byName = Dictionary(uniqueKeysWithValues: decls.map { ($0.name, $0) })
        var result: Set<String> = []
        var frontier = byName[name]?.memberOf ?? []
        while let group = frontier.popLast() {
            if result.insert(group).inserted {
                frontier += byName[group]?.memberOf ?? []
            }
        }
        return result
    }

    // MARK: - Seeded role action sets

    @Test("Seeded role expansion keeps the subset chain (viewer ⊂ operator ⊂ editor ⊂ admin)")
    func seededRoleChainNested() {
        let viewer = IAMRoleRegistry.actions(for: .viewer)
        let op = IAMRoleRegistry.actions(for: .operator)
        let editor = IAMRoleRegistry.actions(for: .editor)
        let admin = IAMRoleRegistry.actions(for: .admin)

        #expect(viewer.isSubset(of: op))
        #expect(op.isSubset(of: editor))
        #expect(editor.isSubset(of: admin))
        // Strict subsets: each role must add something, or the chain is
        // degenerate and a registry entry got lost.
        #expect(viewer != op)
        #expect(op != editor)
        #expect(editor != admin)
        // One action per step that must not slip a level down.
        #expect(viewer.contains("image:download"))
        #expect(op.contains("vm:start") && !viewer.contains("vm:start"))
        #expect(editor.contains("vm:viewConsole") && !op.contains("vm:viewConsole"))
        #expect(admin.contains("iam:setPolicy") && !editor.contains("iam:setPolicy"))
        // `admin` carries the whole vocabulary except the actions no role
        // carries by design: the identity-plane `user:*` set, the
        // system-admin-only actions, the platform's own, and the in-guest
        // execution pair. The first three reach principals through the tier-1
        // policies, never through a binding;
        // in-guest execution reaches them only through a policy that somebody
        // wrote on purpose.
        let roleless = IAMRoleRegistry.identityActions
            .union(IAMRoleRegistry.systemAdminOnlyActions)
            .union(IAMRoleRegistry.guestExecutionActions)
            .union(IAMRoleRegistry.guestConfigurationActions)
            .union(IAMRoleRegistry.platformActions)
        #expect(admin == IAMRoleRegistry.allActions.subtracting(roleless))
    }

    @Test("In-guest execution is carried by no seeded role, but is a real, ceilable action")
    func guestExecutionIsRolelessButReal() {
        // The security decision behind issue #804, pinned where a future
        // registry edit has to look at it. `vm:exec` and `vm:runCommand` are
        // root-on-VM; a seeded role would carry them down every subtree it is
        // given on, so they are reachable only through a policy that names them
        // (or the tier-1 system-admin policy).
        for action in IAMRoleRegistry.guestExecutionActions.union(IAMRoleRegistry.guestConfigurationActions) {
            #expect(
                IAMRoleRegistry.roles(granting: action).isEmpty,
                "\(action) must not be carried by a seeded role")
            // Roleless is not the same as absent: the action has to be in the
            // vocabulary for a policy to name it, and for the decision log to
            // record it.
            #expect(IAMRoleRegistry.allActions.contains(action))
            let types = CedarSchemaBuilder.resourceTypes(for: action)
            #expect(types.contains(.vm), "\(action) must be requestable against a VM")
            // It rides the `vm` service group, so a `vm:*` block covers it
            // without anyone having to remember it exists.
            #expect(IAMRoleRegistry.actionServices.contains("vm"))
        }
    }

    /// A machine can't be a member, so only a role can let it create projects.
    @Test("What membership grants, a role grants too")
    func membershipActionsAreInRoles() {
        #expect(IAMRoleRegistry.roles(granting: "org:read").contains(.viewer))
        #expect(IAMRoleRegistry.roles(granting: "project:create") == [.admin])
    }

    // MARK: - Service groups

    @Test("Every action is a member of its service group")
    func serviceGroupMembership() {
        let decls = CedarSchemaBuilder.actionDecls()
        for action in IAMRoleRegistry.declaredActions.sorted() {
            let service = String(action.split(separator: ":", maxSplits: 1).first!)
            let groups = closure(of: action, in: decls)
            #expect(
                groups.contains(CedarSchemaBuilder.serviceGroupName(service)),
                "\(action) is not in \(CedarSchemaBuilder.serviceGroupName(service)) — a '\(service):*' block would not cover it"
            )
        }
    }

    // MARK: - Inventory completeness

    @Test("Every registry action is declared exactly once, with appliesTo")
    func inventoryComplete() {
        let decls = CedarSchemaBuilder.actionDecls()
        let concrete = decls.filter { $0.resourceTypes != nil }
        #expect(Set(concrete.map(\.name)) == IAMRoleRegistry.declaredActions)
        #expect(concrete.count == IAMRoleRegistry.declaredActions.count)
        for decl in concrete {
            let types = decl.resourceTypes ?? []
            #expect(!types.isEmpty, "\(decl.name) applies to no resource type")
        }
    }

    @Test("Service groups carry no appliesTo — they cannot be requested")
    func groupsAreNotRequestable() {
        let decls = CedarSchemaBuilder.actionDecls()
        for decl in decls where decl.name.hasPrefix("svc:") {
            #expect(decl.resourceTypes == nil, "\(decl.name) should be a pure group")
        }
    }

    @Test("project:create excludes Project — projects do not nest")
    func projectCreateExcludesProject() {
        let types = CedarSchemaBuilder.resourceTypes(for: "project:create")
        #expect(!types.contains(.project))
        #expect(types.contains(.organization))
        #expect(types.contains(.folder))
    }

    // MARK: - Schema text

    @Test("Schema text declares the tree and the context")
    func schemaTextStructure() {
        let text = CedarSchemaBuilder.schemaText()

        // Entity tree, with the OU → Folder rename in the Cedar vocabulary.
        #expect(text.contains("entity Folder in [Organization, Folder]"))
        #expect(text.contains("entity Project in [Organization, Folder]"))
        #expect(text.contains("entity VM in [Project]"))
        #expect(text.contains("entity User in [Group]"))
        #expect(!text.contains("OrganizationalUnit"))

        #expect(text.contains("\"mfa\"?: Bool"))
        #expect(text.contains("\"sourceIP\"?: ipaddr"))

        #expect(text.contains("action \"vm:start\" in [\"svc:vm\"]"))

        for entity in CedarEntityType.nodeTypes {
            #expect(text.contains("entity \(entity.rawValue) "), "missing entity declaration for \(entity.rawValue)")
        }
        // No entity is world-readable: `openToAllUsers` went away with global
        // networks themselves (issue #765).
        #expect(!text.contains("openToAllUsers"))
    }

    @Test("Every IAM node type maps to a distinct Cedar entity type")
    func nodeTypeMappingInjective() {
        let mapped = IAMNodeType.allCases.map(\.cedarEntityType)
        #expect(Set(mapped).count == IAMNodeType.allCases.count)
        #expect(IAMNodeType.organizationalUnit.cedarEntityType == .folder)
    }
}
