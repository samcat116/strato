import ArgumentParser
import Foundation
import StratoAPIClient
import StratoCLICore

extension QuotaCommand {

    struct Update: APIResultCommand {
        static let configuration = CommandConfiguration(commandName: "update", abstract: "Update a resource quota.")
        @OptionGroup var global: GlobalOptions
        @Argument(help: "Quota id.") var quota: String
        @Option(
            name: .long,
            help:
                "UpdateResourceQuotaRequest JSON file. Optional fields include name, maxVCPUs, maxMemoryGB, maxStorageGB, maxVMs, maxSandboxes, maxVolumes, maxNetworks, maxLoadBalancers, maxObjectStorageGB, isEnabled."
        )
        var file: String
        func request(_ client: any APIProtocol) async throws -> some Encodable {
            try await client.updateResourceQuota(path: .init(quotaID: quota), body: .json(requestDocument(file))).ok
                .body.json
        }
    }

    struct Delete: APIResultCommand {
        static let configuration = CommandConfiguration(commandName: "delete", abstract: "Delete a resource quota.")
        @OptionGroup var global: GlobalOptions
        @Argument(help: "Quota id.") var quota: String
        func request(_ client: any APIProtocol) async throws -> some Encodable {
            _ = try await client.deleteResourceQuota(path: .init(quotaID: quota)).noContent
            return ["status": "completed", "quotaID": quota]
        }
    }

    struct Usage: APIResultCommand {
        static let configuration = CommandConfiguration(
            commandName: "usage", abstract: "Get a quota's reserved and actual usage.")
        @OptionGroup var global: GlobalOptions
        @Argument(help: "Quota id.") var quota: String
        func request(_ client: any APIProtocol) async throws -> some Encodable {
            try await client.getResourceQuotaUsage(path: .init(quotaID: quota)).ok.body.json
        }
    }

    struct OrgList: APIResultCommand {
        static let configuration = CommandConfiguration(
            commandName: "org-list", abstract: "List an organization's resource quotas.")
        @OptionGroup var global: GlobalOptions
        @Argument(help: "Org id.") var org: String
        func request(_ client: any APIProtocol) async throws -> some Encodable {
            try await client.listOrganizationQuotas(path: .init(organizationID: org)).ok.body.json
        }
    }

    struct OrgCreate: APIResultCommand {
        static let configuration = CommandConfiguration(
            commandName: "org-create", abstract: "Create a resource quota on an organization.")
        @OptionGroup var global: GlobalOptions
        @Argument(help: "Org id.") var org: String
        @Option(
            name: .long,
            help:
                "CreateResourceQuotaRequest JSON file. Required fields include name, maxVCPUs, maxMemoryGB, maxStorageGB, maxVMs. Optional fields include maxSandboxes, maxVolumes, maxNetworks, maxLoadBalancers, maxObjectStorageGB, environment, isEnabled."
        )
        var file: String
        func request(_ client: any APIProtocol) async throws -> some Encodable {
            try await client.createOrganizationQuota(
                path: .init(organizationID: org), body: .json(requestDocument(file))
            ).ok.body.json
        }
    }

    struct FolderList: APIResultCommand {
        static let configuration = CommandConfiguration(
            commandName: "folder-list", abstract: "List a folder's resource quotas.")
        @OptionGroup var global: GlobalOptions
        @Argument(help: "Org id.") var org: String
        @Argument(help: "Folder id.") var folder: String
        func request(_ client: any APIProtocol) async throws -> some Encodable {
            try await client.listFolderQuotas(path: .init(organizationID: org, ouID: folder)).ok.body.json
        }
    }

    struct FolderCreate: APIResultCommand {
        static let configuration = CommandConfiguration(
            commandName: "folder-create", abstract: "Create a resource quota on a folder.")
        @OptionGroup var global: GlobalOptions
        @Argument(help: "Org id.") var org: String
        @Argument(help: "Folder id.") var folder: String
        @Option(
            name: .long,
            help:
                "CreateResourceQuotaRequest JSON file. Required fields include name, maxVCPUs, maxMemoryGB, maxStorageGB, maxVMs. Optional fields include maxSandboxes, maxVolumes, maxNetworks, maxLoadBalancers, maxObjectStorageGB, environment, isEnabled."
        )
        var file: String
        func request(_ client: any APIProtocol) async throws -> some Encodable {
            try await client.createFolderQuota(
                path: .init(organizationID: org, ouID: folder), body: .json(requestDocument(file))
            ).ok.body.json
        }
    }

    struct ProjectList: APIResultCommand {
        static let configuration = CommandConfiguration(
            commandName: "project-list", abstract: "List a project's resource quotas.")
        @OptionGroup var global: GlobalOptions
        @Argument(help: "Project id.") var project: String
        func request(_ client: any APIProtocol) async throws -> some Encodable {
            try await client.listProjectQuotas(path: .init(projectID: project)).ok.body.json
        }
    }

    struct ProjectCreate: APIResultCommand {
        static let configuration = CommandConfiguration(
            commandName: "project-create", abstract: "Create a resource quota on a project.")
        @OptionGroup var global: GlobalOptions
        @Argument(help: "Project id.") var project: String
        @Option(
            name: .long,
            help:
                "CreateResourceQuotaRequest JSON file. Required fields include name, maxVCPUs, maxMemoryGB, maxStorageGB, maxVMs. Optional fields include maxSandboxes, maxVolumes, maxNetworks, maxLoadBalancers, maxObjectStorageGB, environment, isEnabled."
        )
        var file: String
        func request(_ client: any APIProtocol) async throws -> some Encodable {
            try await client.createProjectQuota(path: .init(projectID: project), body: .json(requestDocument(file))).ok
                .body.json
        }
    }
}
