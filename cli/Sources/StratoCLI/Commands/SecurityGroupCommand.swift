import ArgumentParser
import Foundation
import StratoAPIClient
import StratoCLICore

struct SecurityGroupCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "security-group", abstract: "Manage security groups, rules and attachments.",
        subcommands: [
            List.self, Create.self, Get.self, Update.self, Delete.self, RuleCreate.self, RuleDelete.self, Attach.self,
            Detach.self, LabelsCommand<SecurityGroupMetadataTarget>.self,
        ])

    struct List: APIResultCommand {
        static let configuration = CommandConfiguration(commandName: "list", abstract: "List security groups.")
        @OptionGroup var global: GlobalOptions
        @OptionGroup var filters: MetadataFilterOptions
        @OptionGroup var paging: ListOptions
        @Option(name: .long, help: "Project UUID.", transform: listFilterID) var project: String?
        func request(_ client: any APIProtocol) async throws -> some Encodable {
            try await paging.collect(id: { $0.id }) { limit, offset in
                let page = try await client.listSecurityGroups(
                    query: .init(filter: filters.query, projectId: project, limit: limit, offset: offset)
                ).ok.body.json
                return (page.items, page.total, page.offset)
            }
        }
    }

    struct Create: APIResultCommand {
        static let configuration = CommandConfiguration(commandName: "create", abstract: "Create a security group.")
        @OptionGroup var global: GlobalOptions
        @Option(
            name: .long,
            help:
                "CreateSecurityGroupRequest JSON file. Required fields include name, projectId. Optional fields include description, labels, annotations."
        )
        var file: String
        func request(_ client: any APIProtocol) async throws -> some Encodable {
            try await client.createSecurityGroup(body: .json(requestDocument(file))).ok.body.json
        }
    }

    struct Get: APIResultCommand {
        static let configuration = CommandConfiguration(commandName: "get", abstract: "Get a security group.")
        @OptionGroup var global: GlobalOptions
        @Argument(help: "Security group id.") var securityGroup: String
        func request(_ client: any APIProtocol) async throws -> some Encodable {
            try await client.getSecurityGroup(path: .init(securityGroupId: securityGroup)).ok.body.json
        }
    }

    struct Update: APIResultCommand {
        static let configuration = CommandConfiguration(
            commandName: "update", abstract: "Update a security group's name or description.")
        @OptionGroup var global: GlobalOptions
        @Argument(help: "Security group id.") var securityGroup: String
        @Option(
            name: .long,
            help:
                "UpdateSecurityGroupRequest JSON file. Optional fields include name, description, labels, annotations.")
        var file: String
        func request(_ client: any APIProtocol) async throws -> some Encodable {
            try await client.updateSecurityGroup(
                path: .init(securityGroupId: securityGroup), body: .json(requestDocument(file))
            ).ok.body.json
        }
    }

    struct Delete: APIResultCommand {
        static let configuration = CommandConfiguration(commandName: "delete", abstract: "Delete a security group.")
        @OptionGroup var global: GlobalOptions
        @Argument(help: "Security group id.") var securityGroup: String
        func request(_ client: any APIProtocol) async throws -> some Encodable {
            _ = try await client.deleteSecurityGroup(path: .init(securityGroupId: securityGroup)).noContent
            return ["status": "completed", "securityGroupId": securityGroup]
        }
    }

    struct RuleCreate: APIResultCommand {
        static let configuration = CommandConfiguration(
            commandName: "rule-create", abstract: "Add a rule to a security group.")
        @OptionGroup var global: GlobalOptions
        @Argument(help: "Security group id.") var securityGroup: String
        @Option(
            name: .long,
            help:
                "CreateSecurityGroupRuleRequest JSON file. Required fields include direction, ethertype. Optional fields include protocolName, portRangeMin, portRangeMax, remoteCIDR, remoteGroupId, log, description."
        )
        var file: String
        func request(_ client: any APIProtocol) async throws -> some Encodable {
            try await client.createSecurityGroupRule(
                path: .init(securityGroupId: securityGroup), body: .json(requestDocument(file))
            ).ok.body.json
        }
    }

    struct RuleDelete: APIResultCommand {
        static let configuration = CommandConfiguration(
            commandName: "rule-delete", abstract: "Delete a rule from a security group.")
        @OptionGroup var global: GlobalOptions
        @Argument(help: "Security group id.") var securityGroup: String
        @Argument(help: "Rule id.") var rule: String
        func request(_ client: any APIProtocol) async throws -> some Encodable {
            _ = try await client.deleteSecurityGroupRule(path: .init(securityGroupId: securityGroup, ruleId: rule))
                .noContent
            return ["status": "completed", "securityGroupId": securityGroup, "ruleId": rule]
        }
    }

    private static func attachment(_ file: String) throws -> Components.Schemas.AttachSecurityGroupRequest {
        let request: Components.Schemas.AttachSecurityGroupRequest = try requestDocument(file)
        guard (request.vmId == nil) != (request.sandboxId == nil) else {
            throw ValidationError("Supply exactly one of vmId or sandboxId.")
        }
        return request
    }

    struct Attach: APIResultCommand {
        static let configuration = CommandConfiguration(
            commandName: "attach", abstract: "Attach a security group to a VM or sandbox NIC.")
        @OptionGroup var global: GlobalOptions
        @Argument(help: "Security group id.") var securityGroup: String
        @Option(
            name: .long,
            help:
                "AttachSecurityGroupRequest JSON file. Supply either vmId or sandboxId, and optionally interfaceId (defaults to the first interface)."
        )
        var file: String
        func request(_ client: any APIProtocol) async throws -> some Encodable {
            _ = try await client.attachSecurityGroup(
                path: .init(securityGroupId: securityGroup), body: .json(SecurityGroupCommand.attachment(file))
            ).noContent
            return ["status": "completed", "securityGroupId": securityGroup]
        }
    }

    struct Detach: APIResultCommand {
        static let configuration = CommandConfiguration(
            commandName: "detach", abstract: "Detach a security group from a VM or sandbox NIC.")
        @OptionGroup var global: GlobalOptions
        @Argument(help: "Security group id.") var securityGroup: String
        @Option(
            name: .long,
            help:
                "AttachSecurityGroupRequest JSON file. Supply either vmId or sandboxId, and optionally interfaceId (defaults to the first interface)."
        )
        var file: String
        func request(_ client: any APIProtocol) async throws -> some Encodable {
            _ = try await client.detachSecurityGroup(
                path: .init(securityGroupId: securityGroup), body: .json(SecurityGroupCommand.attachment(file))
            ).noContent
            return ["status": "completed", "securityGroupId": securityGroup]
        }
    }
}
