import ArgumentParser
import Foundation
import StratoAPIClient
import StratoCLICore

/// Platform defaults are available from role bindable, not the owner-scoped APIs.
enum PolicyOwnerType: String, ExpressibleByArgument {
    case organization, project
}

/// Policies written in Cedar. `strato policy` was their command until policies took
/// the name (#2006).
struct CustomPolicyCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "custom-policy", abstract: "Manage custom policies written in Cedar.",
        discussion: supersededByPolicies,
        subcommands: [List.self, Create.self, Validate.self, Get.self, Update.self, Delete.self])

    struct List: SupersededByPolicies {
        static let configuration = CommandConfiguration(
            commandName: "list", abstract: "List the authored policies an owner defines.")
        @OptionGroup var global: GlobalOptions
        @Option(name: .long, help: "Owner type (organization or project).") var ownerType: PolicyOwnerType
        @Option(name: .long, help: "Owner UUID.", transform: listFilterID) var owner: String
        func request(_ client: any APIProtocol) async throws -> some Encodable {
            try await client.listPolicies(
                query: .init(ownerType: try listFilterValue(ownerType.rawValue), ownerId: owner)
            ).ok
                .body.json
        }
    }

    struct Create: SupersededByPolicies {
        static let configuration = CommandConfiguration(
            commandName: "create", abstract: "Create a custom policy. Policies have replaced them.",
            shouldDisplay: false)
        @OptionGroup var global: GlobalOptions
        @Option(
            name: .long,
            help:
                "IAMPolicyCreateRequest JSON file. Required fields include name, ownerType, ownerId, cedarText. Optional fields include description, enabled, id."
        )
        var file: String
        func request(_ client: any APIProtocol) async throws -> some Encodable {
            try await client.createPolicy(body: .json(requestDocument(file))).created.body.json
        }
    }

    struct Validate: SupersededByPolicies {
        static let configuration = CommandConfiguration(
            commandName: "validate", abstract: "Compile an authored policy without saving it.")
        @OptionGroup var global: GlobalOptions
        @Option(
            name: .long,
            help:
                "IAMPolicyValidateRequest JSON file. Required fields include ownerType, ownerId, cedarText. Optional fields include id."
        )
        var file: String
        func request(_ client: any APIProtocol) async throws -> some Encodable {
            try await client.validatePolicy(body: .json(requestDocument(file))).ok.body.json
        }
    }

    struct Get: SupersededByPolicies {
        static let configuration = CommandConfiguration(commandName: "get", abstract: "Get an authored policy.")
        @OptionGroup var global: GlobalOptions
        @Argument(help: "Policy id.") var policy: String
        func request(_ client: any APIProtocol) async throws -> some Encodable {
            try await client.getPolicy(path: .init(policyID: policy)).ok.body.json
        }
    }

    struct Update: SupersededByPolicies {
        static let configuration = CommandConfiguration(commandName: "update", abstract: "Update an authored policy.")
        @OptionGroup var global: GlobalOptions
        @Argument(help: "Policy id.") var policy: String
        @Option(
            name: .long,
            help: "IAMPolicyUpdateRequest JSON file. Optional fields include name, description, cedarText, enabled.")
        var file: String
        func request(_ client: any APIProtocol) async throws -> some Encodable {
            try await client.updatePolicy(path: .init(policyID: policy), body: .json(requestDocument(file))).ok.body
                .json
        }
    }

    struct Delete: SupersededByPolicies {
        static let configuration = CommandConfiguration(commandName: "delete", abstract: "Delete an authored policy.")
        @OptionGroup var global: GlobalOptions
        @Argument(help: "Policy id.") var policy: String
        func request(_ client: any APIProtocol) async throws -> some Encodable {
            _ = try await client.deletePolicy(path: .init(policyID: policy)).noContent
            return ["status": "completed", "policyID": policy]
        }
    }
}
