import ArgumentParser
import Foundation
import StratoCLICore

extension SandboxCommand {
    struct Copy: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "cp",
            abstract: "Copy a file or a directory into or out of a running sandbox.",
            discussion: """
                One of the two is a local path, and the other is <sandbox-id>:/absolute/path.

                  strato sandbox cp ./project <sandbox-id>:/work        the contents go into /work
                  strato sandbox cp ./project <sandbox-id>:/work/       makes /work/project
                  strato sandbox cp <sandbox-id>:/work/fix.patch .

                A file is copied to exactly the destination, or into it if that ends in a slash or \
                is a local directory. Existing files are replaced, and other files in a directory stay. \
                Files in the sandbox belong to the user its image runs as. A suspended sandbox is woken.
                """)

        @OptionGroup var global: GlobalOptions

        @Argument(help: "What to copy: a local path or <sandbox-id>:/path.")
        var source: String

        @Argument(help: "Where to copy it: a local path or <sandbox-id>:/path.")
        var destination: String

        func run() async throws {
            try await runHandlingCLIErrors {
                let result: SandboxCopyResult
                switch (try SandboxCopyEndpoint(source), try SandboxCopyEndpoint(destination)) {
                case (.local(let from), .sandbox(let id, let to)):
                    result = try await copy(id).upload(from, to: to)
                case (.sandbox(let id, let from), .local(let to)):
                    let temporary = try usePrivateTemporaryDirectory()
                    defer { try? FileManager.default.removeItem(at: temporary) }
                    result = try await copy(id).download(from, to: to)
                case (.local, .local):
                    throw CLIError.config("One side must be in a sandbox, written as <sandbox-id>:/path.")
                case (.sandbox, .sandbox):
                    throw CLIError.config("Copying from one sandbox to another needs a local copy in between.")
                }
                try printResult(result, format: global.output) {
                    var table = TextTable(headers: ["field", "value"])
                    table.addRow(["copied", result.source])
                    table.addRow(["to", result.destination])
                    table.addRow(["type", result.type.rawValue])
                    table.addRow(["size", formatByteCount(Int64(result.sizeBytes))])
                    return table
                }
            }
        }

        /// On Linux, Foundation makes the file of a running download readable for
        /// everyone, in a directory that everyone shares, and leaves it there
        /// if the download breaks.
        private func usePrivateTemporaryDirectory() throws -> URL {
            let directory = FileManager.default.temporaryDirectory
                .appendingPathComponent("strato-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(
                at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            setenv("TMPDIR", directory.path, 1)
            return directory
        }

        private func copy(_ sandboxID: String) throws -> SandboxCopy {
            let environment = try CLIEnvironment.resolve(global)
            return SandboxCopy(
                client: SandboxFileClient(
                    serverURL: environment.serverURL,
                    credentials: environment.makeAuthenticatedSession().credentials, sandboxID: sandboxID
                ) { reason in
                    FileHandle.standardError.write(Data("\(reason) Waiting...\n".utf8))
                })
        }
    }
}
