import ArgumentParser
import Foundation
import StratoAPIClient
import StratoCLICore

struct GuardrailCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "guardrail", abstract: "Manage IAM guardrails.", discussion: supersededByPolicies,
        subcommands: [List.self, Create.self, Get.self, Update.self, Delete.self])

    struct List: SupersededByPolicies {
        static let configuration = CommandConfiguration(commandName: "list", abstract: "List guardrails on a node.")
        @OptionGroup var global: GlobalOptions
        @Option(name: .long, help: IAMCommand.nodeTypeHelp, transform: listFilterValue)
        var nodeType: Components.Schemas.IAMNodeType
        @Option(name: .long, help: "Node UUID.", transform: listFilterID) var node: String
        @Flag(name: .long, inversion: .prefixedNo, help: "Include inherited guardrails from ancestor nodes.")
        var effective: Bool?
        func request(_ client: any APIProtocol) async throws -> some Encodable {
            try await client.listGuardrails(
                query: .init(nodeType: nodeType, nodeId: node, effective: effective)
            ).ok.body.json
        }
    }

    struct Create: SupersededByPolicies {
        static let configuration = CommandConfiguration(
            commandName: "create", abstract: "Create a guardrail. Policies have replaced them.", shouldDisplay: false)
        @OptionGroup var global: GlobalOptions
        @Option(
            name: .long,
            help:
                "IAMGuardrailCreateRequest JSON file. Required fields include name, nodeType, nodeId. Optional fields include description, effect, actions, principalMatch, resourceMatch, cedarText, enabled."
        )
        var file: String
        func request(_ client: any APIProtocol) async throws -> some Encodable {
            try await client.createGuardrail(body: .json(requestDocument(file))).created.body.json
        }
    }

    struct Get: SupersededByPolicies {
        static let configuration = CommandConfiguration(commandName: "get", abstract: "Get a guardrail.")
        @OptionGroup var global: GlobalOptions
        @Argument(help: "Guardrail id.") var guardrail: String
        func request(_ client: any APIProtocol) async throws -> some Encodable {
            try await client.getGuardrail(path: .init(guardrailID: guardrail)).ok.body.json
        }
    }

    struct Update: SupersededByPolicies {
        static let configuration = CommandConfiguration(commandName: "update", abstract: "Update a guardrail.")
        @OptionGroup var global: GlobalOptions
        @Argument(help: "Guardrail id.") var guardrail: String
        @Option(
            name: .long,
            help:
                "IAMGuardrailUpdateRequest JSON file. Optional fields include description, actions, principalMatch, resourceMatch, cedarText, enabled."
        )
        var file: String
        func request(_ client: any APIProtocol) async throws -> some Encodable {
            try await client.updateGuardrail(path: .init(guardrailID: guardrail), body: .json(requestDocument(file))).ok
                .body.json
        }
    }

    struct Delete: SupersededByPolicies {
        static let configuration = CommandConfiguration(commandName: "delete", abstract: "Delete a guardrail.")
        @OptionGroup var global: GlobalOptions
        @Argument(help: "Guardrail id.") var guardrail: String
        func request(_ client: any APIProtocol) async throws -> some Encodable {
            _ = try await client.deleteGuardrail(path: .init(guardrailID: guardrail)).noContent
            return ["status": "completed", "guardrailID": guardrail]
        }
    }
}
