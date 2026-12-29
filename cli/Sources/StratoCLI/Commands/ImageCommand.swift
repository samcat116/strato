import ArgumentParser
import Foundation
import StratoAPIClient
import StratoCLICore

struct ImageCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "image",
        abstract: "Manage VM images (project-scoped).",
        subcommands: [
            List.self, Get.self, Create.self, Update.self, Delete.self, Status.self, Download.self, Artifact.self,
            LabelsCommand<ImageMetadataTarget>.self,
        ],
        defaultSubcommand: List.self
    )

    struct List: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "List images in a project.")

        @OptionGroup var global: GlobalOptions
        @OptionGroup var filters: MetadataFilterOptions
        @OptionGroup var paging: ListOptions

        @Option(name: .long, help: "Project id (defaults to the context's project).")
        var project: String?

        func run() async throws {
            try await runHandlingCLIErrors {
                let environment = try CLIEnvironment.resolve(global)
                let projectID = try resolveProject(project, environment: environment)
                let client = environment.makeClient()
                let images = try await paging.collect(id: { $0.id }) { limit, offset in
                    let page = try await client.listImages(
                        path: .init(projectID: projectID),
                        query: .init(filter: filters.query, limit: limit, offset: offset)
                    ).ok.body.json
                    return (page.items, page.total, page.offset)
                }
                try printResult(images, format: global.output) {
                    var table = TextTable(
                        headers: ["id", "name", "format", "arch", "size", "status", "created"])
                    for image in images {
                        table.addRow([
                            image.id ?? "", image.name, image.format?.rawValue ?? "—",
                            image.architecture.rawValue, image.sizeFormatted ?? "—",
                            image.status.rawValue, formatDate(image.createdAt),
                        ])
                    }
                    return table
                }
            }
        }
    }

    struct Get: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Show one image.")

        @OptionGroup var global: GlobalOptions

        @Argument(help: "Image id.")
        var id: String

        @Option(name: .long, help: "Project id (defaults to the context's project).")
        var project: String?

        func run() async throws {
            try await runHandlingCLIErrors {
                let environment = try CLIEnvironment.resolve(global)
                let projectID = try resolveProject(project, environment: environment)
                let image = try await environment.makeClient()
                    .getImage(path: .init(projectID: projectID, imageID: id)).ok.body.json
                try printResult(image, format: global.output) {
                    var table = TextTable(headers: ["field", "value"])
                    table.addRow(["id", image.id ?? ""])
                    table.addRow(["name", image.name])
                    table.addRow(["description", image.description])
                    table.addRow(["format", image.format?.rawValue ?? "—"])
                    table.addRow(["architecture", image.architecture.rawValue])
                    table.addRow(["size", image.sizeFormatted ?? "—"])
                    table.addRow(["status", image.status.rawValue])
                    table.addRow(["error", image.errorMessage ?? ""])
                    for artifact in image.artifacts {
                        table.addRow([
                            artifact.kind.rawValue,
                            [artifact.filename, artifact.status.rawValue, artifact.errorMessage]
                                .compactMap { $0 }.joined(separator: " "),
                        ])
                    }
                    table.addRow(["labels", formatMetadata(image.labels?.additionalProperties)])
                    table.addRow(["annotations", formatMetadata(image.annotations?.additionalProperties)])
                    table.addRow(["created", formatDate(image.createdAt)])
                    return table
                }
            }
        }
    }

    struct Delete: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Delete an image.")

        @OptionGroup var global: GlobalOptions

        @Argument(help: "Image id.")
        var id: String

        @Option(name: .long, help: "Project id (defaults to the context's project).")
        var project: String?

        func run() async throws {
            try await runHandlingCLIErrors {
                let environment = try CLIEnvironment.resolve(global)
                let projectID = try resolveProject(project, environment: environment)
                _ = try await environment.makeClient()
                    .deleteImage(path: .init(projectID: projectID, imageID: id)).noContent
                try printAcknowledgment(
                    "Image \(id) deleted.", ids: ["id": id, "projectId": projectID], format: global.output)
            }
        }
    }
}
