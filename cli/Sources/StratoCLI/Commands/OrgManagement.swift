import ArgumentParser
import Foundation
import StratoAPIClient
import StratoCLICore

extension OrgCommand {
    struct Switch: APIResultCommand {
        static let configuration = CommandConfiguration(
            commandName: "switch",
            abstract: "Switch the current organization on the server. Local context defaults stay unchanged.")
        @OptionGroup var global: GlobalOptions
        @Argument(help: "Organization id.") var org: String

        func request(_ client: any APIProtocol) async throws -> some Encodable {
            _ = try await client.switchOrganization(path: .init(organizationID: org)).ok
            return ["organizationId": org]
        }
    }

    struct Create: APIResultCommand {
        static let configuration = CommandConfiguration(commandName: "create", abstract: "Create an organization.")
        @OptionGroup var global: GlobalOptions
        @Option(
            name: .long,
            help:
                "CreateOrganizationRequest JSON file. Required fields include name. Optional fields include description, labels, annotations."
        )
        var file: String
        func request(_ client: any APIProtocol) async throws -> some Encodable {
            try await client.createOrganization(body: .json(requestDocument(file))).ok.body.json
        }
    }

    struct ListAll: APIResultCommand {
        static let configuration = CommandConfiguration(
            commandName: "list-all", abstract: "List every organization (system admin).")
        @OptionGroup var global: GlobalOptions
        @OptionGroup var filters: MetadataFilterOptions

        func request(_ client: any APIProtocol) async throws -> some Encodable {
            try await client.listAllOrganizations(query: .init(filter: filters.query)).ok.body.json
        }
    }

    struct Update: APIResultCommand {
        static let configuration = CommandConfiguration(commandName: "update", abstract: "Update an organization.")
        @OptionGroup var global: GlobalOptions
        @Argument(help: "Org id.") var org: String
        @Option(
            name: .long,
            help: "UpdateOrganizationRequest JSON file. Optional fields include name, description, labels, annotations."
        )
        var file: String
        func request(_ client: any APIProtocol) async throws -> some Encodable {
            try await client.updateOrganization(path: .init(organizationID: org), body: .json(requestDocument(file))).ok
                .body.json
        }
    }

    struct Delete: APIResultCommand {
        static let configuration = CommandConfiguration(commandName: "delete", abstract: "Delete an organization.")
        @OptionGroup var global: GlobalOptions
        @Argument(help: "Org id.") var org: String
        func request(_ client: any APIProtocol) async throws -> some Encodable {
            _ = try await client.deleteOrganization(path: .init(organizationID: org)).noContent
            return ["status": "completed", "organizationID": org]
        }
    }

    struct Members: APIResultCommand {
        static let configuration = CommandConfiguration(commandName: "members", abstract: "List organization members.")
        @OptionGroup var global: GlobalOptions
        @Argument(help: "Org id.") var org: String
        func request(_ client: any APIProtocol) async throws -> some Encodable {
            try await client.listOrganizationMembers(path: .init(organizationID: org)).ok.body.json
        }
    }

    struct MemberAdd: APIResultCommand {
        static let configuration = CommandConfiguration(
            commandName: "member-add", abstract: "Add a member to an organization.")
        @OptionGroup var global: GlobalOptions
        @Argument(help: "Org id.") var org: String
        @Option(
            name: .long,
            help: """
                AddOrganizationMemberRequest JSON file. Supply userEmail, and access (viewer, operator, editor or \
                admin) for a policy on the organization.
                """
        )
        var file: String
        func request(_ client: any APIProtocol) async throws -> some Encodable {
            try await client.addOrganizationMember(
                path: .init(organizationID: org),
                body: .json(requestDocument(file, optionalNullableIDs: ["role"]))
            )
            .created.body.json
        }
    }

    struct MemberRemove: APIResultCommand {
        static let configuration = CommandConfiguration(
            commandName: "member-remove", abstract: "Remove a member from an organization.")
        @OptionGroup var global: GlobalOptions
        @Argument(help: "Org id.") var org: String
        @Argument(help: "User id.") var user: String
        func request(_ client: any APIProtocol) async throws -> some Encodable {
            _ = try await client.removeOrganizationMember(path: .init(organizationID: org, userID: user)).noContent
            return ["status": "completed", "organizationID": org, "userID": user]
        }
    }

    struct MemberUpdate: APIResultCommand {
        static let configuration = CommandConfiguration(
            commandName: "member-update", abstract: "Change a member's organization role (deprecated, use policy).")
        @OptionGroup var global: GlobalOptions
        @Argument(help: "Org id.") var org: String
        @Argument(help: "User id.") var user: String
        @Option(
            name: .long,
            help: "UpdateOrganizationMemberRoleRequest JSON file. Supply role (a UUID or null to remove the role).")
        var file: String
        var requiredNullableIDs: [String] { ["role"] }
        func request(_ client: any APIProtocol) async throws -> some Encodable {
            try await client.updateOrganizationMemberRole(
                path: .init(organizationID: org, userID: user),
                body: .json(requestDocument(file, requiredNullableIDs: requiredNullableIDs))
            ).ok.body.json
        }
    }

    struct Hierarchy: APIResultCommand {
        static let configuration = CommandConfiguration(
            commandName: "hierarchy", abstract: "Get the full organization hierarchy.")
        @OptionGroup var global: GlobalOptions
        @Argument(help: "Org id.") var org: String
        func request(_ client: any APIProtocol) async throws -> some Encodable {
            try await client.getOrganizationHierarchy(path: .init(organizationID: org)).ok.body.json
        }
    }

    struct Resources: APIResultCommand {
        static let configuration = CommandConfiguration(
            commandName: "resources", abstract: "List every resource in an organization.")
        @OptionGroup var global: GlobalOptions
        @Argument(help: "Org id.") var org: String
        func request(_ client: any APIProtocol) async throws -> some Encodable {
            try await client.listOrganizationResources(path: .init(organizationID: org)).ok.body.json
        }
    }

    struct Summary: APIResultCommand {
        static let configuration = CommandConfiguration(
            commandName: "summary", abstract: "Get an organization's resource usage and quota compliance.")
        @OptionGroup var global: GlobalOptions
        @Argument(help: "Org id.") var org: String
        func request(_ client: any APIProtocol) async throws -> some Encodable {
            try await client.getOrganizationResourceSummary(path: .init(organizationID: org)).ok.body.json
        }
    }

    struct Projects: APIResultCommand {
        static let configuration = CommandConfiguration(
            commandName: "projects", abstract: "List an organization's projects.")
        @OptionGroup var global: GlobalOptions
        @OptionGroup var filters: MetadataFilterOptions
        @Argument(help: "Org id.") var org: String
        func request(_ client: any APIProtocol) async throws -> some Encodable {
            try await client.listOrganizationProjects(
                path: .init(organizationID: org), query: .init(filter: filters.query)
            ).ok.body.json
        }
    }
}
