import ArgumentParser
import Foundation
import StratoAPIClient
import StratoCLICore

struct RoleCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "role", abstract: "Manage IAM roles.", discussion: supersededByPolicies,
        subcommands: [List.self, Create.self, Validate.self, Bindable.self, Get.self, Update.self, Delete.self])

    struct List: SupersededByPolicies {
        static let configuration = CommandConfiguration(
            commandName: "list", abstract: "List the roles an owner defines.")
        @OptionGroup var global: GlobalOptions
        @Option(name: .long, help: "Owner type (organization or project).") var ownerType: PolicyOwnerType
        @Option(name: .long, help: "Owner UUID.", transform: listFilterID) var owner: String
        func request(_ client: any APIProtocol) async throws -> some Encodable {
            try await client.listRoles(query: .init(ownerType: try listFilterValue(ownerType.rawValue), ownerId: owner))
                .ok.body
                .json
        }
    }

    struct Create: SupersededByPolicies {
        static let configuration = CommandConfiguration(
            commandName: "create", abstract: "Create a role. Policies have replaced them.", shouldDisplay: false)
        @OptionGroup var global: GlobalOptions
        @Option(
            name: .long,
            help:
                "IAMRoleCreateRequest JSON file. Required fields include name, ownerType, ownerId. Optional fields include description, actions, cedarText, id."
        )
        var file: String
        func request(_ client: any APIProtocol) async throws -> some Encodable {
            try await client.createRole(body: .json(requestDocument(file))).created.body.json
        }
    }

    struct Validate: SupersededByPolicies {
        static let configuration = CommandConfiguration(
            commandName: "validate", abstract: "Compile a role without saving it.")
        @OptionGroup var global: GlobalOptions
        @Option(name: .long, help: "IAMRoleValidateRequest JSON file. Optional fields include actions, cedarText, id.")
        var file: String
        func request(_ client: any APIProtocol) async throws -> some Encodable {
            try await client.validateRole(body: .json(requestDocument(file))).ok.body.json
        }
    }

    struct Bindable: SupersededByPolicies {
        static let configuration = CommandConfiguration(
            commandName: "bindable", abstract: "List the roles bindable on a node.")
        @OptionGroup var global: GlobalOptions
        @Option(name: .long, help: IAMCommand.nodeTypeHelp, transform: listFilterValue)
        var nodeType: Components.Schemas.IAMNodeType
        @Option(name: .long, help: "Node UUID.", transform: listFilterID) var node: String
        func request(_ client: any APIProtocol) async throws -> some Encodable {
            try await client.listBindableRoles(query: .init(nodeType: nodeType, nodeId: node)).ok
                .body.json
        }
    }

    struct Get: SupersededByPolicies {
        static let configuration = CommandConfiguration(commandName: "get", abstract: "Get a role.")
        @OptionGroup var global: GlobalOptions
        @Argument(help: "Role id.") var role: String
        func request(_ client: any APIProtocol) async throws -> some Encodable {
            try await client.getRole(path: .init(roleID: role)).ok.body.json
        }
    }

    struct Update: SupersededByPolicies {
        static let configuration = CommandConfiguration(commandName: "update", abstract: "Update a role.")
        @OptionGroup var global: GlobalOptions
        @Argument(help: "Role id.") var role: String
        @Option(
            name: .long,
            help: "IAMRoleUpdateRequest JSON file. Optional fields include name, description, actions, cedarText.")
        var file: String
        func request(_ client: any APIProtocol) async throws -> some Encodable {
            try await client.updateRole(path: .init(roleID: role), body: .json(requestDocument(file))).ok.body.json
        }
    }

    struct Delete: SupersededByPolicies {
        static let configuration = CommandConfiguration(commandName: "delete", abstract: "Delete a role.")
        @OptionGroup var global: GlobalOptions
        @Argument(help: "Role id.") var role: String
        func request(_ client: any APIProtocol) async throws -> some Encodable {
            _ = try await client.deleteRole(path: .init(roleID: role)).noContent
            return ["status": "completed", "roleID": role]
        }
    }
}
