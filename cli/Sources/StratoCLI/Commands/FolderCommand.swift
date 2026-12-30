import ArgumentParser
import Foundation
import StratoAPIClient
import StratoCLICore

struct FolderCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "folder", abstract: "Manage folders in an organization.",
        subcommands: [
            List.self, Create.self, Get.self, Update.self, Delete.self, Tree.self, Move.self, Children.self,
            ChildCreate.self, Projects.self, ProjectCreate.self, LabelsCommand<FolderMetadataTarget>.self,
        ])

    struct List: APIResultCommand {
        static let configuration = CommandConfiguration(commandName: "list", abstract: "List top-level folders.")
        @OptionGroup var global: GlobalOptions
        @OptionGroup var filters: MetadataFilterOptions
        @Argument(help: "Org id.") var org: String
        func request(_ client: any APIProtocol) async throws -> some Encodable {
            try await client.listFolders(path: .init(organizationID: org), query: .init(filter: filters.query)).ok.body
                .json
        }
    }

    struct Create: APIResultCommand {
        static let configuration = CommandConfiguration(commandName: "create", abstract: "Create a folder.")
        @OptionGroup var global: GlobalOptions
        @Argument(help: "Org id.") var org: String
        @Option(
            name: .long,
            help:
                "CreateFolderRequest JSON file. Required fields include name, description. Optional fields include parentOuId, labels, annotations."
        )
        var file: String
        func request(_ client: any APIProtocol) async throws -> some Encodable {
            try await client.createFolder(
                path: .init(organizationID: org),
                body: .json(requestDocument(file, optionalNullableIDs: ["parentOuId"]))
            ).ok.body.json
        }
    }

    struct Get: APIResultCommand {
        static let configuration = CommandConfiguration(commandName: "get", abstract: "Get a folder.")
        @OptionGroup var global: GlobalOptions
        @Argument(help: "Org id.") var org: String
        @Argument(help: "Folder id.") var folder: String
        func request(_ client: any APIProtocol) async throws -> some Encodable {
            try await client.getFolder(path: .init(organizationID: org, ouID: folder)).ok.body.json
        }
    }

    struct Update: APIResultCommand {
        static let configuration = CommandConfiguration(commandName: "update", abstract: "Update a folder.")
        @OptionGroup var global: GlobalOptions
        @Argument(help: "Org id.") var org: String
        @Argument(help: "Folder id.") var folder: String
        @Option(
            name: .long,
            help: "UpdateFolderRequest JSON file. Optional fields include name, description, labels, annotations.")
        var file: String
        func request(_ client: any APIProtocol) async throws -> some Encodable {
            try await client.updateFolder(
                path: .init(organizationID: org, ouID: folder), body: .json(requestDocument(file))
            ).ok.body.json
        }
    }

    struct Delete: APIResultCommand {
        static let configuration = CommandConfiguration(commandName: "delete", abstract: "Delete a folder.")
        @OptionGroup var global: GlobalOptions
        @Argument(help: "Org id.") var org: String
        @Argument(help: "Folder id.") var folder: String
        func request(_ client: any APIProtocol) async throws -> some Encodable {
            _ = try await client.deleteFolder(path: .init(organizationID: org, ouID: folder)).noContent
            return ["status": "completed", "organizationID": org, "ouID": folder]
        }
    }

    struct Tree: APIResultCommand {
        static let configuration = CommandConfiguration(commandName: "tree", abstract: "Get a folder subtree.")
        @OptionGroup var global: GlobalOptions
        @Argument(help: "Org id.") var org: String
        @Argument(help: "Folder id.") var folder: String
        func request(_ client: any APIProtocol) async throws -> some Encodable {
            try await client.getFolderTree(path: .init(organizationID: org, ouID: folder)).ok.body.json
        }
    }

    struct Move: APIResultCommand {
        static let configuration = CommandConfiguration(commandName: "move", abstract: "Move a folder.")
        @OptionGroup var global: GlobalOptions
        @Argument(help: "Org id.") var org: String
        @Argument(help: "Folder id.") var folder: String
        @Option(
            name: .long, help: "MoveFolderRequest JSON file. Supply newParentOuId (a UUID or null for the top level).")
        var file: String
        var requiredNullableIDs: [String] { ["newParentOuId"] }
        func request(_ client: any APIProtocol) async throws -> some Encodable {
            try await client.moveFolder(
                path: .init(organizationID: org, ouID: folder),
                body: .json(requestDocument(file, requiredNullableIDs: requiredNullableIDs))
            ).ok.body.json
        }
    }

    struct Children: APIResultCommand {
        static let configuration = CommandConfiguration(
            commandName: "children", abstract: "List a folder's immediate children.")
        @OptionGroup var global: GlobalOptions
        @OptionGroup var filters: MetadataFilterOptions
        @Argument(help: "Org id.") var org: String
        @Argument(help: "Folder id.") var folder: String
        func request(_ client: any APIProtocol) async throws -> some Encodable {
            try await client.listChildFolders(
                path: .init(organizationID: org, ouID: folder), query: .init(filter: filters.query)
            ).ok.body.json
        }
    }

    struct ChildCreate: APIResultCommand {
        static let configuration = CommandConfiguration(commandName: "child-create", abstract: "Create a child folder.")
        @OptionGroup var global: GlobalOptions
        @Argument(help: "Org id.") var org: String
        @Argument(help: "Folder id.") var folder: String
        @Option(
            name: .long,
            help:
                "CreateFolderRequest JSON file. Required fields include name, description. The folder argument sets parentOuId. Optional fields include labels, annotations."
        )
        var file: String
        func request(_ client: any APIProtocol) async throws -> some Encodable {
            let document: Components.Schemas.CreateFolderRequest = try requestDocument(
                file, optionalNullableIDs: ["parentOuId"])
            if let parent = document.parentOuId {
                guard let id = UUID(uuidString: parent), id == UUID(uuidString: folder) else {
                    throw ValidationError("parentOuId must match the parent folder argument.")
                }
            }
            return try await client.createChildFolder(
                path: .init(organizationID: org, ouID: folder), body: .json(document)
            ).ok.body.json
        }
    }

    struct Projects: APIResultCommand {
        static let configuration = CommandConfiguration(commandName: "projects", abstract: "List a folder's projects.")
        @OptionGroup var global: GlobalOptions
        @OptionGroup var filters: MetadataFilterOptions
        @Argument(help: "Org id.") var org: String
        @Argument(help: "Folder id.") var folder: String
        func request(_ client: any APIProtocol) async throws -> some Encodable {
            try await client.listFolderProjects(
                path: .init(organizationID: org, ouID: folder), query: .init(filter: filters.query)
            ).ok.body.json
        }
    }

    struct ProjectCreate: APIResultCommand {
        static let configuration = CommandConfiguration(
            commandName: "project-create", abstract: "Create a project inside a folder.")
        @OptionGroup var global: GlobalOptions
        @Argument(help: "Org id.") var org: String
        @Argument(help: "Folder id.") var folder: String
        @Option(
            name: .long,
            help:
                "CreateProjectRequest JSON file. Required fields include name, description. The folder argument sets organizationalUnitId. Optional fields include defaultEnvironment, environments, labels, annotations."
        )
        var file: String
        func request(_ client: any APIProtocol) async throws -> some Encodable {
            let document: Components.Schemas.CreateProjectRequest = try requestDocument(file)
            if let parent = document.organizationalUnitId {
                guard let id = UUID(uuidString: parent), id == UUID(uuidString: folder) else {
                    throw ValidationError("organizationalUnitId must match the parent folder argument.")
                }
            }
            return try await client.createFolderProject(
                path: .init(organizationID: org, ouID: folder), body: .json(document)
            ).ok.body.json
        }
    }
}
