import ArgumentParser
import Foundation
import StratoCLICore
import Synchronization

struct APICommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "api",
        abstract: "Send a request to any API path with your login.",
        discussion: """
            Prints the response body as the server sent it. Any status outside 200-299 exits nonzero, \
            unless you ask for the status itself with --status.

              strato api /api/projects
              strato api /api/vms -d @vm.json
              strato api -X PUT "/api/vms/$VM" -d '{"cpu":2}'
              strato api "/api/projects/$PROJECT/images/$IMAGE/artifacts" -F kind=disk-image -F file=@disk.qcow2
            """)

    // No --server here: the login belongs to the context's server.
    @Option(name: .long, help: "Named context from the config file (defaults to current-context).")
    var context: String?

    @Argument(help: "Path and query, starting with a slash.")
    var path: String

    @Option(name: [.customShort("X"), .long], help: "HTTP method. Defaults to GET, or POST with a body.")
    var method: String?

    @Option(
        name: [.customShort("H"), .customLong("header")], parsing: .unconditionalSingleValue,
        help: "Request header as 'Name: value'. Repeatable.")
    var headers: [String] = []

    @Option(
        name: [.customShort("d"), .long], parsing: .unconditional,
        help: "Request body, @file to read a file, or @- for standard input. Sent as JSON unless -H says otherwise.")
    var data: String?

    @Option(
        name: [.customShort("F"), .customLong("form")], parsing: .unconditionalSingleValue,
        help: "Form field as name=value, or name=@file to upload a file. Repeatable.")
    var form: [String] = []

    @Option(name: .long, help: "Write the response body to this file, replacing its contents.")
    var file: String?

    @Flag(name: [.customShort("i"), .long], help: "Print the status and response headers first.")
    var include = false

    @Flag(name: .long, help: "Print only the status code and exit 0 for any response. Needs --file.")
    var status = false

    func validate() throws {
        if data != nil && !form.isEmpty { throw ValidationError("Choose --data or --form.") }
        if status && file == nil { throw ValidationError("--status needs --file for the response body.") }
        if status && include { throw ValidationError("Choose --status or --include.") }
    }

    func run() async throws {
        // Removes a staged upload when a signal ends the command.
        try await runArtifactTransfer {
            let environment = try CLIEnvironment.resolve(context: context)
            let request = try RawAPIRequest(method: method, path: path, headers: headers, body: try body())
            let output = AnswerWriter(file: file)
            let client = RawAPIClient(
                serverURL: environment.serverURL, credentials: environment.makeAuthenticatedSession().credentials)
            let response = try await client.send(request) { response in
                if include { try FileHandle.standardOutput.write(contentsOf: Data(response.head.utf8)) }
                try output.open()
            } onBody: { data in
                try output.write(data)
            }
            if status {
                print(response.status)
            } else if !response.isSuccess {
                throw response.refusal(body: output.start)
            }
        }
    }

    private func body() throws -> RawAPIRequest.Body {
        if !form.isEmpty { return .form(try form.map(RawAPIRequest.FormField.init)) }
        guard let data else { return .none }
        guard data.hasPrefix("@") else { return .data(Data(data.utf8)) }
        let source = String(data.dropFirst())
        if source == "-" { return .data(try FileHandle.standardInput.readToEnd() ?? Data()) }
        do {
            return .data(try Data(contentsOf: URL(fileURLWithPath: source)))
        } catch {
            throw CLIError.config("Cannot read '\(source)': \(error.localizedDescription)")
        }
    }
}

/// Writes a response body to a file or standard output, and keeps its start to
/// explain a refused request. URLSession calls it from one serial queue.
private final class AnswerWriter: Sendable {
    private struct State {
        var output: FileHandle?
        var start = Data()
    }

    private let file: String?
    private let state = Mutex(State())

    init(file: String?) { self.file = file }

    var start: Data { state.withLock { $0.start } }

    /// Opens the file only once the server has answered, so a request that
    /// never got there leaves the old contents alone.
    func open() throws {
        guard let file else {
            state.withLock { $0.output = .standardOutput }
            return
        }
        // Not FileManager.createFile, which would replace a device such as /dev/null.
        let descriptor = Foundation.open(file, O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0o666)
        guard descriptor >= 0 else {
            throw CLIError.config("Cannot write '\(file)': \(String(cString: strerror(errno)))")
        }
        state.withLock { $0.output = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true) }
    }

    func write(_ data: Data) throws {
        try state.withLock { state in
            try state.output?.write(contentsOf: data)
            state.start.append(data.prefix(max(0, 65536 - state.start.count)))
        }
    }
}
