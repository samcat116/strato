import AppTestSupport
import Fluent
import Foundation
import Testing
import Vapor

@testable import App

/// `creator-grants` (STR-582): who still reaches a resource only because they
/// created it, and ending that when asked.
@Suite("Creator Grants Command", .serialized, .postgresFixture)
struct CreatorGrantsCommandTests {
    private func run(_ app: Application, _ arguments: [String] = []) async throws -> [String] {
        var input = CommandInput(arguments: ["creator-grants"] + arguments)
        let signature = try CreatorGrantsCommand.Signature(from: &input)
        let console = CaptureConsole()
        var context = CommandContext(console: console, input: input)
        context.application = app
        try await CreatorGrantsCommand().run(using: context, signature: signature)
        return console.lines
    }

    /// A member of the organization with the grant older releases wrote.
    private func creator(
        _ name: String, of node: IAMNode, in home: ProjectFixture, builder: TestDataBuilder, on db: any Database
    ) async throws -> User {
        let user = try await builder.createUser(username: name, email: "\(name)@example.com")
        try await builder.addUserToOrganization(user: user, organization: home.organization, role: "member")
        try await grantCreator(user, node, on: db)
        return user
    }

    private func grantCreator(_ user: User, _ node: IAMNode, on db: any Database) async throws {
        let userID = try user.requireID()
        try await RoleBindingService.grant(
            principalType: .user, principalID: userID, role: .admin,
            nodeType: node.type, nodeID: node.id, createdBy: userID, on: db)
    }

    @Test("Lists who loses all access, who loses part of it, and nobody else")
    func listsWhoReliesOnTheGrant() async throws {
        try await withProjectApp(prefix: "grants") { app, builder, home in
            let projectID = try home.project.requireID()
            let vm = try await builder.createVM(name: "web-1", project: home.project)
            let node = IAMNode(type: .virtualMachine, id: try vm.requireID())

            // Left the project: nothing but the grant.
            _ = try await creator("departed", of: node, in: home, builder: builder, on: app.db)
            // Now only a viewer, through a group.
            let viewer = try await creator("demoted", of: node, in: home, builder: builder, on: app.db)
            let group = try await builder.createGroup(
                name: "Viewers", description: "d", organization: home.organization)
            try await UserGroup(userID: viewer.requireID(), groupID: group.requireID()).save(on: app.db)
            try await RoleBindingService.grant(
                principalType: .group, principalID: try group.requireID(), role: .viewer,
                nodeType: .project, nodeID: projectID, createdBy: nil, on: app.db)
            // Still an editor of the project: the grant adds nothing they use.
            let editor = try await creator("current", of: node, in: home, builder: builder, on: app.db)
            try await RoleBindingService.grant(
                principalType: .user, principalID: try editor.requireID(), role: .editor,
                nodeType: .project, nodeID: projectID, createdBy: nil, on: app.db)
            // An organization admin and a system administrator reach it anyway.
            try await grantCreator(home.user, node, on: app.db)
            let root = try await builder.createUser(
                username: "root", email: "root@example.com", isSystemAdmin: true)
            try await grantCreator(root, node, on: app.db)

            let lines = try await run(app)
            let listed = lines.filter { $0.contains("\t") }.map { $0.components(separatedBy: "\t") }
            try #require(listed.count == 2, "\(lines)")
            #expect(
                listed[0].dropLast() == [
                    "demoted", "virtual_machine", "web-1", node.id.uuidString, "project=\(home.project.name)",
                ])
            let lost = listed[0][5]
            #expect(lost.contains("vm:delete") && lost.contains("vm:start"))
            #expect(!lost.contains("vm:read"))
            #expect(
                listed[1] == [
                    "departed", "virtual_machine", "web-1", node.id.uuidString, "project=\(home.project.name)",
                    "loses all access",
                ])
            #expect(lines.contains { $0.contains("5 grant(s)") && $0.contains("5 user(s)") })
            #expect(lines.last?.contains("Nothing was changed") == true)
            #expect(try await grantsOnSingleResources(on: app.db).count == 5)
        }
    }

    @Test("--remove ends the grants and leaves every other role in place")
    func removesOnlyCreatorGrants() async throws {
        try await withProjectApp(prefix: "removal") { app, builder, home in
            let projectNode = IAMNode(type: .project, id: try home.project.requireID())
            let vm = try await builder.createVM(name: "web-1", project: home.project)
            let node = IAMNode(type: .virtualMachine, id: try vm.requireID())
            let departed = try await creator("departed", of: node, in: home, builder: builder, on: app.db)
            // Neither a project creator's role nor another role on the VM came
            // from creating the VM.
            try await grantCreator(departed, projectNode, on: app.db)
            try await RoleBindingService.grant(
                principalType: .user, principalID: try departed.requireID(), role: .viewer,
                nodeType: node.type, nodeID: node.id, createdBy: nil, on: app.db)
            try await RoleBindingService.grant(
                principalType: .workload, principalID: UUID(), role: .admin,
                nodeType: node.type, nodeID: node.id, createdBy: nil, on: app.db)

            let lines = try await run(app, ["--remove"])

            #expect(lines.last == "Removed 1 grant(s).")
            let left = try await RoleBinding.query(on: app.db)
                .filter(\.$nodeID ~~ [node.id, projectNode.id]).all()
            #expect(
                Set(left.map { "\($0.principalType) \($0.nodeType) \($0.roleID)" }) == [
                    "user project \(IAMRole.admin.seededID)",
                    "user virtual_machine \(IAMRole.viewer.seededID)",
                    "workload virtual_machine \(IAMRole.admin.seededID)",
                ])
            #expect(try await run(app) == ["Nobody holds a grant from creating a resource."])
        }
    }

    @Test("Every kind of resource is covered, and names are read from its own table")
    func namesEveryKind() async throws {
        try await withProjectApp(prefix: "kinds") { app, builder, home in
            let projectID = try home.project.requireID()
            let userID = try home.user.requireID()
            let site = try await builder.placementSite(for: home.project)
            let network = try await builder.createNetwork(name: "made-network", project: home.project, site: site)
            let pool = FloatingIPPool(
                name: "edge", cidr: "203.0.113.0/29", gateway: nil, siteID: try site.requireID())
            try await pool.save(on: app.db)
            let address = FloatingIP(
                poolID: try pool.requireID(), address: "203.0.113.2", projectID: projectID, createdByID: userID)
            try await address.save(on: app.db)
            let account = ServiceAccount(name: "made-account", description: "", projectID: projectID)
            try await account.save(on: app.db)
            let nodes = [
                IAMNode(type: .network, id: try network.requireID()),
                IAMNode(type: .floatingIP, id: try address.requireID()),
                IAMNode(type: .serviceAccount, id: try account.requireID()),
            ]
            let departed = try await creator("departed", of: nodes[0], in: home, builder: builder, on: app.db)
            for node in nodes.dropFirst() { try await grantCreator(departed, node, on: app.db) }
            // A grant whose resource is gone gives no access, so it is counted
            // and not listed.
            for type in CreatorGrantAudit.nodeTypes {
                try await grantCreator(departed, IAMNode(type: type, id: UUID()), on: app.db)
            }

            let lines = try await run(app)

            #expect(
                lines.compactMap { line in
                    line.contains("\t") ? line.components(separatedBy: "\t")[1...2].joined(separator: " ") : nil
                } == ["floating_ip 203.0.113.2", "network made-network", "service_account made-account"])
            #expect(lines.contains { $0.contains("\(nodes.count + CreatorGrantAudit.nodeTypes.count) grant(s)") })
        }
    }
}
