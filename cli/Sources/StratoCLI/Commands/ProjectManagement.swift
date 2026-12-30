import ArgumentParser
import Foundation
import StratoAPIClient
import StratoCLICore

extension ProjectCommand {

    struct Update: APIResultCommand {
        static let configuration = CommandConfiguration(commandName: "update", abstract: "Update a project.")
        @OptionGroup var global: GlobalOptions
        @Argument(help: "Project id.") var project: String
        @Option(
            name: .long,
            help:
                "UpdateProjectRequest JSON file. Optional fields include name, description, defaultEnvironment, environments, organizationId, organizationalUnitId, labels, annotations."
        )
        var file: String
        func request(_ client: any APIProtocol) async throws -> some Encodable {
            try await client.updateProject(path: .init(projectID: project), body: .json(requestDocument(file))).ok.body
                .json
        }
    }

    struct Stats: APIResultCommand {
        static let configuration = CommandConfiguration(commandName: "stats", abstract: "Get project VM statistics.")
        @OptionGroup var global: GlobalOptions
        @Argument(help: "Project id.") var project: String
        func request(_ client: any APIProtocol) async throws -> some Encodable {
            try await client.getProjectStats(path: .init(projectID: project)).ok.body.json
        }
    }

    struct Path: APIResultCommand {
        static let configuration = CommandConfiguration(
            commandName: "path", abstract: "Get a project's hierarchy path.")
        @OptionGroup var global: GlobalOptions
        @Argument(help: "Project id.") var project: String
        func request(_ client: any APIProtocol) async throws -> some Encodable {
            try await client.getProjectPath(path: .init(projectID: project)).ok.body.json
        }
    }

    struct Transfer: APIResultCommand {
        static let configuration = CommandConfiguration(
            commandName: "transfer", abstract: "Move a project to another organization or folder.")
        @OptionGroup var global: GlobalOptions
        @Argument(help: "Project id.") var project: String
        @Option(
            name: .long,
            help: "TransferProjectRequest JSON file. Optional fields include organizationId, organizationalUnitId.")
        var file: String
        func request(_ client: any APIProtocol) async throws -> some Encodable {
            try await client.transferProject(path: .init(projectID: project), body: .json(requestDocument(file))).ok
                .body.json
        }
    }

    struct EnvironmentAdd: APIResultCommand {
        static let configuration = CommandConfiguration(
            commandName: "environment-add", abstract: "Add a deployment environment to a project.")
        @OptionGroup var global: GlobalOptions
        @Argument(help: "Project id.") var project: String
        @Option(name: .long, help: "ProjectEnvironmentRequest JSON file. Required fields include environment.")
        var file: String
        func request(_ client: any APIProtocol) async throws -> some Encodable {
            try await client.addProjectEnvironment(path: .init(projectID: project), body: .json(requestDocument(file)))
                .ok.body.json
        }
    }

    struct EnvironmentRemove: APIResultCommand {
        static let configuration = CommandConfiguration(
            commandName: "environment-remove", abstract: "Remove a deployment environment from a project.")
        @OptionGroup var global: GlobalOptions
        @Argument(help: "Project id.") var project: String
        @Argument(help: "Environment name.") var environment: String
        func request(_ client: any APIProtocol) async throws -> some Encodable {
            try await client.removeProjectEnvironment(path: .init(projectID: project, environment: environment)).ok.body
                .json
        }
    }

    struct VmPrincipals: APIResultCommand {
        static let configuration = CommandConfiguration(
            commandName: "vm-principals", abstract: "List a project's VM instance-identity principals.")
        @OptionGroup var global: GlobalOptions
        @Argument(help: "Project id.") var project: String
        func request(_ client: any APIProtocol) async throws -> some Encodable {
            try await client.listProjectVMPrincipals(path: .init(projectID: project)).ok.body.json
        }
    }
}
