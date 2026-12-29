import ArgumentParser
import Foundation
import StratoAPIClient
import StratoCLICore

struct GroupCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "group", abstract: "Manage organization groups.",
        subcommands: [
            List.self, Create.self, Get.self, Update.self, Delete.self, Members.self, MembersAdd.self,
            MembersRemove.self, MemberRemove.self, Machines.self, MachinesAdd.self, MachineRemove.self,
            LabelsCommand<GroupMetadataTarget>.self,
        ])

    struct List: APIResultCommand {
        static let configuration = CommandConfiguration(commandName: "list", abstract: "List groups.")
        @OptionGroup var global: GlobalOptions
        @OptionGroup var filters: MetadataFilterOptions
        @Argument(help: "Org id.") var org: String
        func request(_ client: any APIProtocol) async throws -> some Encodable {
            try await client.listGroups(path: .init(organizationID: org), query: .init(filter: filters.query)).ok.body
                .json
        }
    }

    struct Create: APIResultCommand {
        static let configuration = CommandConfiguration(commandName: "create", abstract: "Create a group.")
        @OptionGroup var global: GlobalOptions
        @Argument(help: "Org id.") var org: String
        @Option(name: .long, help: "CreateGroupRequest JSON file. Required fields include name, description.")
        var file: String
        func request(_ client: any APIProtocol) async throws -> some Encodable {
            try await client.createGroup(path: .init(organizationID: org), body: .json(requestDocument(file))).ok.body
                .json
        }
    }

    struct Get: APIResultCommand {
        static let configuration = CommandConfiguration(commandName: "get", abstract: "Get a group.")
        @OptionGroup var global: GlobalOptions
        @Argument(help: "Org id.") var org: String
        @Argument(help: "Group id.") var groupID: String
        func request(_ client: any APIProtocol) async throws -> some Encodable {
            try await client.getGroup(path: .init(organizationID: org, groupID: groupID)).ok.body.json
        }
    }

    struct Update: APIResultCommand {
        static let configuration = CommandConfiguration(commandName: "update", abstract: "Update a group.")
        @OptionGroup var global: GlobalOptions
        @Argument(help: "Org id.") var org: String
        @Argument(help: "Group id.") var groupID: String
        @Option(name: .long, help: "UpdateGroupRequest JSON file. Optional fields include name, description.")
        var file: String
        func request(_ client: any APIProtocol) async throws -> some Encodable {
            try await client.updateGroup(
                path: .init(organizationID: org, groupID: groupID), body: .json(requestDocument(file))
            ).ok.body.json
        }
    }

    struct Delete: APIResultCommand {
        static let configuration = CommandConfiguration(commandName: "delete", abstract: "Delete a group.")
        @OptionGroup var global: GlobalOptions
        @Argument(help: "Org id.") var org: String
        @Argument(help: "Group id.") var groupID: String
        func request(_ client: any APIProtocol) async throws -> some Encodable {
            _ = try await client.deleteGroup(path: .init(organizationID: org, groupID: groupID)).noContent
            return ["status": "completed", "organizationID": org, "groupID": groupID]
        }
    }

    struct Members: APIResultCommand {
        static let configuration = CommandConfiguration(commandName: "members", abstract: "List group members.")
        @OptionGroup var global: GlobalOptions
        @Argument(help: "Org id.") var org: String
        @Argument(help: "Group id.") var groupID: String
        func request(_ client: any APIProtocol) async throws -> some Encodable {
            try await client.listGroupMembers(path: .init(organizationID: org, groupID: groupID)).ok.body.json
        }
    }

    struct MembersAdd: APIResultCommand {
        static let configuration = CommandConfiguration(commandName: "members-add", abstract: "Add members to a group.")
        @OptionGroup var global: GlobalOptions
        @Argument(help: "Org id.") var org: String
        @Argument(help: "Group id.") var groupID: String
        @Option(name: .long, help: "GroupMembershipChangeRequest JSON file. Required fields include userIds.")
        var file: String
        func request(_ client: any APIProtocol) async throws -> some Encodable {
            _ = try await client.addGroupMembers(
                path: .init(organizationID: org, groupID: groupID), body: .json(requestDocument(file))
            ).ok
            return ["status": "completed", "organizationID": org, "groupID": groupID]
        }
    }

    struct MembersRemove: APIResultCommand {
        static let configuration = CommandConfiguration(
            commandName: "members-remove", abstract: "Remove members from a group.")
        @OptionGroup var global: GlobalOptions
        @Argument(help: "Org id.") var org: String
        @Argument(help: "Group id.") var groupID: String
        @Option(name: .long, help: "GroupMembershipChangeRequest JSON file. Required fields include userIds.")
        var file: String
        func request(_ client: any APIProtocol) async throws -> some Encodable {
            _ = try await client.removeGroupMembers(
                path: .init(organizationID: org, groupID: groupID), body: .json(requestDocument(file))
            ).ok
            return ["status": "completed", "organizationID": org, "groupID": groupID]
        }
    }

    struct MemberRemove: APIResultCommand {
        static let configuration = CommandConfiguration(
            commandName: "member-remove", abstract: "Remove one member from a group.")
        @OptionGroup var global: GlobalOptions
        @Argument(help: "Org id.") var org: String
        @Argument(help: "Group id.") var groupID: String
        @Argument(help: "User id.") var user: String
        func request(_ client: any APIProtocol) async throws -> some Encodable {
            _ = try await client.removeGroupMember(path: .init(organizationID: org, groupID: groupID, userID: user)).ok
            return ["status": "completed", "organizationID": org, "groupID": groupID, "userID": user]
        }
    }

    struct Machines: APIResultCommand {
        static let configuration = CommandConfiguration(
            commandName: "machines", abstract: "List the VMs, sandboxes and service accounts in a group.")
        @OptionGroup var global: GlobalOptions
        @Argument(help: "Org id.") var org: String
        @Argument(help: "Group id.") var groupID: String
        var tableColumns: [String]? { ["type", "name", "project", "id", "joinedAt"] }
        func request(_ client: any APIProtocol) async throws -> some Encodable {
            try await client.listGroupMachines(path: .init(organizationID: org, groupID: groupID)).ok.body.json
        }
    }

    struct MachinesAdd: APIResultCommand {
        static let configuration = CommandConfiguration(
            commandName: "machines-add", abstract: "Add VMs, sandboxes or service accounts to a group.")
        @OptionGroup var global: GlobalOptions
        @Argument(help: "Org id.") var org: String
        @Argument(help: "Group id.") var groupID: String
        @Argument(help: "What to add, such as vm/web-1, sandbox/ci-runner or service-account/deployer.")
        var machines: [String]
        func request(_ client: any APIProtocol) async throws -> some Encodable {
            let found = try await PolicyClient(client: client, organization: org).machines(machines)
            _ = try await client.addGroupMachines(
                path: .init(organizationID: org, groupID: groupID),
                body: .json(.init(machines: found.map { .init(_type: $0.type, id: $0.id) }))
            ).noContent
            return ["status": "completed", "organizationID": org, "groupID": groupID]
        }
    }

    struct MachineRemove: APIResultCommand {
        static let configuration = CommandConfiguration(
            commandName: "machine-remove", abstract: "Remove a VM, sandbox or service account from a group.")
        @OptionGroup var global: GlobalOptions
        @Argument(help: "Org id.") var org: String
        @Argument(help: "Group id.") var groupID: String
        @Argument(help: "What to remove, such as vm/web-1.") var machine: String
        func request(_ client: any APIProtocol) async throws -> some Encodable {
            for found in try await PolicyClient(client: client, organization: org).machines([machine]) {
                _ = try await client.removeGroupMachine(
                    path: .init(
                        organizationID: org, groupID: groupID, machineType: found.type, machineID: found.id)
                ).noContent
            }
            return ["status": "completed", "organizationID": org, "groupID": groupID, "machine": machine]
        }
    }
}
