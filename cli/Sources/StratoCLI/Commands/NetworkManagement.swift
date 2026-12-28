import ArgumentParser
import Foundation
import StratoAPIClient
import StratoCLICore

extension NetworkCommand {

    struct Acl: APIResultCommand {
        static let configuration = CommandConfiguration(commandName: "acl", abstract: "Get a network's stateless ACL.")
        @OptionGroup var global: GlobalOptions
        @Argument(help: "Network id.") var network: String
        func request(_ client: any APIProtocol) async throws -> some Encodable {
            try await client.getNetworkACL(path: .init(networkId: network)).ok.body.json
        }
    }

    struct AclCreate: APIResultCommand {
        static let configuration = CommandConfiguration(
            commandName: "acl-create", abstract: "Attach an empty stateless ACL to a network.")
        @OptionGroup var global: GlobalOptions
        @Argument(help: "Network id.") var network: String
        func request(_ client: any APIProtocol) async throws -> some Encodable {
            try await client.createNetworkACL(path: .init(networkId: network)).ok.body.json
        }
    }

    struct AclDelete: APIResultCommand {
        static let configuration = CommandConfiguration(
            commandName: "acl-delete", abstract: "Remove a network's stateless ACL.")
        @OptionGroup var global: GlobalOptions
        @Argument(help: "Network id.") var network: String
        func request(_ client: any APIProtocol) async throws -> some Encodable {
            _ = try await client.deleteNetworkACL(path: .init(networkId: network)).noContent
            return ["status": "completed", "networkId": network]
        }
    }

    struct AclRuleCreate: APIResultCommand {
        static let configuration = CommandConfiguration(
            commandName: "acl-rule-create", abstract: "Add an ordered rule to a network ACL.")
        @OptionGroup var global: GlobalOptions
        @Argument(help: "Network id.") var network: String
        @Option(
            name: .long,
            help:
                "CreateNetworkACLRuleRequest JSON file. Required fields include ruleNumber, direction, ethertype, action, remoteCIDR. Optional fields include protocolName, portRangeMin, portRangeMax, description."
        )
        var file: String
        func request(_ client: any APIProtocol) async throws -> some Encodable {
            try await client.createNetworkACLRule(path: .init(networkId: network), body: .json(requestDocument(file)))
                .ok.body.json
        }
    }

    struct AclRuleDelete: APIResultCommand {
        static let configuration = CommandConfiguration(
            commandName: "acl-rule-delete", abstract: "Delete a rule from a network ACL.")
        @OptionGroup var global: GlobalOptions
        @Argument(help: "Network id.") var network: String
        @Argument(help: "Rule id.") var rule: String
        func request(_ client: any APIProtocol) async throws -> some Encodable {
            _ = try await client.deleteNetworkACLRule(path: .init(networkId: network, ruleId: rule)).noContent
            return ["status": "completed", "networkId": network, "ruleId": rule]
        }
    }
}
