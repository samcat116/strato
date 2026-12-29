import ArgumentParser
import Foundation
import StratoAPIClient
import StratoCLICore

extension ImageCommand {
    struct Target: ParsableArguments {
        @OptionGroup var global: GlobalOptions
        @Option(name: .long, help: "Project id (defaults to the context's project).") var project: String?
        @Argument(help: "Image id.") var id: String

        func resolve() throws -> (CLIEnvironment, String) {
            let env = try CLIEnvironment.resolve(global)
            return (env, try resolveProject(project, environment: env))
        }
    }

    struct Metadata: ParsableArguments {
        @Option(name: .long, help: "Image description.") var description: String?
        @Option(name: .long, help: "Architecture: x86_64 or arm64.", transform: listFilterValue)
        var architecture: Components.Schemas.CPUArchitecture?
        @Option(name: .long, help: "Default vCPU count.") var defaultCpu: Int?
        @Option(name: .long, help: "Default memory in bytes.") var defaultMemory: Int64?
        @Option(name: .long, help: "Default disk size in bytes.") var defaultDisk: Int64?
        @Option(name: .long, help: "Default kernel command line.") var defaultCmdline: String?
    }

    struct Create: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Create an image from a file or URL. Omit both to create an empty image for typed artifacts.")
        @OptionGroup var global: GlobalOptions
        @OptionGroup var metadataOptions: NewMetadataOptions
        @OptionGroup var metadata: Metadata
        @Option(name: .long, help: "Project id (defaults to the context's project).") var project: String?
        @Argument(help: "Image name.") var name: String
        @Option(name: .long, help: "Disk image file to upload (up to 4 GiB).") var file: String?
        @Option(name: .long, help: "Disk format for --file. Defaults to auto-detection.", transform: listFilterValue)
        var format: Components.Schemas.ImageFormat?
        @Option(name: .long, help: "URL to import in the background.") var url: String?
        @Option(name: .long, help: "Expected SHA-256 checksum for --url.") var checksum: String?

        func validate() throws {
            if file != nil && url != nil { throw ValidationError("Choose --file or --url.") }
            if file == nil && format != nil { throw ValidationError("--format requires --file.") }
            if url == nil && checksum != nil { throw ValidationError("--checksum requires --url.") }
        }

        func run() async throws {
            try await runArtifactTransfer {
                let env = try CLIEnvironment.resolve(global)
                let projectID = try resolveProject(project, environment: env)
                let request = Components.Schemas.CreateImageRequest(
                    name: name, description: metadata.description, labels: try metadataOptions.labels,
                    annotations: try metadataOptions.annotations, sourceURL: url, architecture: metadata.architecture,
                    checksum: checksum, defaultCpu: metadata.defaultCpu, defaultMemory: metadata.defaultMemory,
                    defaultDisk: metadata.defaultDisk, defaultCmdline: metadata.defaultCmdline)
                let image: Components.Schemas.Image
                if let file {
                    image = try await uploadNewImage(
                        serverURL: env.serverURL, credentials: env.makeAuthenticatedSession().credentials,
                        projectID: projectID, request: request, format: format, file: URL(fileURLWithPath: file))
                } else {
                    image = try await env.makeClient().createImage(
                        path: .init(projectID: projectID), body: .json(request)
                    ).ok.body.json
                }
                try printImageSummary(image, format: global.output)
            }
        }
    }

    struct Update: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Update an image's metadata and VM defaults.")
        @OptionGroup var target: Target
        @OptionGroup var metadata: Metadata
        @Option(name: .long, help: "New image name.") var name: String?

        func run() async throws {
            try await runHandlingCLIErrors {
                let (env, projectID) = try target.resolve()
                let request = Components.Schemas.UpdateImageRequest(
                    name: name, description: metadata.description, architecture: metadata.architecture,
                    defaultCpu: metadata.defaultCpu, defaultMemory: metadata.defaultMemory,
                    defaultDisk: metadata.defaultDisk, defaultCmdline: metadata.defaultCmdline)
                guard request != .init() else { throw ValidationError("Supply at least one image property.") }
                let image = try await env.makeClient().updateImage(
                    path: .init(projectID: projectID, imageID: target.id), body: .json(request)
                ).ok.body.json
                try printImageSummary(image, format: target.global.output)
            }
        }
    }

    struct Status: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Show image import progress and errors.")
        @OptionGroup var target: Target

        func run() async throws {
            try await runHandlingCLIErrors {
                let (env, projectID) = try target.resolve()
                let status = try await env.makeClient().getImageStatus(
                    path: .init(projectID: projectID, imageID: target.id)
                ).ok.body.json
                try printResult(status, format: target.global.output) {
                    var table = TextTable(headers: ["id", "status", "progress", "size", "checksum", "error"])
                    table.addRow([
                        status.id, status.status.rawValue, status.downloadProgress.map { "\($0)%" } ?? "",
                        status.size.map(formatByteCount) ?? "", status.checksum ?? "", status.errorMessage ?? "",
                    ])
                    return table
                }
            }
        }
    }

    struct Download: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Download an image artifact into a new file.")
        @OptionGroup var target: Target
        @Option(
            name: .long, help: "Artifact kind: disk-image, kernel, initramfs, or rootfs.", transform: listFilterValue)
        var kind: Components.Schemas.ArtifactKind = .diskImage
        @Option(name: .long, help: "Local destination path.") var file: String

        func run() async throws {
            try await runArtifactTransfer {
                let (env, projectID) = try target.resolve()
                try await downloadImageArtifact(
                    serverURL: env.serverURL, credentials: env.makeAuthenticatedSession().credentials,
                    projectID: projectID, imageID: target.id, kind: kind, to: URL(fileURLWithPath: file))
                try printAcknowledgment(
                    "Saved \(kind.rawValue) to \(file).", ids: ["file": file, "kind": kind.rawValue],
                    format: target.global.output)
            }
        }
    }

    struct Artifact: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Manage typed artifacts. Upload and fetch replace any existing artifact of the same kind.",
            subcommands: [Upload.self, Fetch.self, Delete.self])

        struct Upload: AsyncParsableCommand {
            static let configuration = CommandConfiguration(abstract: "Upload or replace an image artifact.")
            @OptionGroup var target: Target
            @Argument(help: "Artifact kind: disk-image, kernel, initramfs, or rootfs.", transform: listFilterValue)
            var kind: Components.Schemas.ArtifactKind
            @Option(name: .long, help: "Local artifact file (up to 4 GiB).") var file: String

            func run() async throws {
                try await runArtifactTransfer {
                    let (env, projectID) = try target.resolve()
                    let image = try await uploadImageArtifact(
                        serverURL: env.serverURL, credentials: env.makeAuthenticatedSession().credentials,
                        projectID: projectID, imageID: target.id, kind: kind, file: URL(fileURLWithPath: file))
                    try printImageSummary(image, format: target.global.output)
                }
            }
        }

        struct Fetch: AsyncParsableCommand {
            static let configuration = CommandConfiguration(abstract: "Import or replace an artifact by URL.")
            @OptionGroup var target: Target
            @Argument(help: "Artifact kind: disk-image, kernel, initramfs, or rootfs.", transform: listFilterValue)
            var kind: Components.Schemas.ArtifactKind
            @Option(name: .long, help: "URL to import in the background.") var url: String
            @Option(name: .long, help: "Expected SHA-256 checksum.") var checksum: String?

            func run() async throws {
                try await runHandlingCLIErrors {
                    let (env, projectID) = try target.resolve()
                    let image = try await env.makeClient().fetchImageArtifact(
                        path: .init(projectID: projectID, imageID: target.id),
                        body: .json(.init(kind: kind.rawValue, sourceURL: url, checksum: checksum))
                    ).ok.body.json
                    try printImageSummary(image, format: target.global.output)
                }
            }
        }

        struct Delete: AsyncParsableCommand {
            static let configuration = CommandConfiguration(abstract: "Delete an image artifact.")
            @OptionGroup var target: Target
            @Argument(help: "Artifact kind: disk-image, kernel, initramfs, or rootfs.", transform: listFilterValue)
            var kind: Components.Schemas.ArtifactKind

            func run() async throws {
                try await runHandlingCLIErrors {
                    let (env, projectID) = try target.resolve()
                    let image = try await env.makeClient().deleteImageArtifact(
                        path: .init(projectID: projectID, imageID: target.id, kind: kind)
                    ).ok.body.json
                    try printImageSummary(image, format: target.global.output)
                }
            }
        }
    }
}

private func printImageSummary(_ image: Components.Schemas.Image, format: OutputFormat) throws {
    try printResult(image, format: format) {
        var table = TextTable(headers: ["id", "name", "status", "artifacts", "error"])
        table.addRow([
            image.id ?? "", image.name, image.status.rawValue,
            image.artifacts.map { $0.kind.rawValue }.joined(separator: ", "), image.errorMessage ?? "",
        ])
        return table
    }
}

/// Convert termination into cancellation until the transfer has closed its
/// handles and removed its private staging directory. Then preserve the signal
/// exit status for the shell.
func runArtifactTransfer(_ body: @escaping @Sendable () async throws -> Void) async throws {
    try await runHandlingCLIErrors {
        let monitor = TerminalTerminationMonitor()
        defer { withExtendedLifetime(monitor) {} }
        let signal = try await withThrowingTaskGroup(of: Int32?.self) { group in
            group.addTask {
                try await body()
                return nil
            }
            group.addTask {
                for await signal in monitor.signals { return signal }
                return nil
            }
            defer { group.cancelAll() }
            return try await group.next() ?? nil
        }
        if let signal { reraiseTerminationSignal(signal) }
    }
}
