import ArgumentParser
import Foundation
import StratoAPIClient
import StratoCLICore

/// Prints a decoded API value as a table (built by `table`) or JSON,
/// depending on `-o`.
func printResult(_ value: some Encodable, format: OutputFormat, table: () -> TextTable) throws {
    switch format {
    case .table:
        print(table().render())
    case .json:
        print(try renderJSON(value))
    }
}

/// Successful 204 responses have no body. Keep their affected IDs available to scripts.
func printAcknowledgment(_ message: String, ids: [String: String], format: OutputFormat) throws {
    switch format {
    case .table: print(message)
    case .json: print(try renderJSON(ids))
    }
}

func formatDate(_ date: Date?) -> String {
    guard let date else { return "" }
    let formatter = DateFormatter()
    formatter.dateFormat = "yyyy-MM-dd HH:mm"
    formatter.timeZone = .current
    return formatter.string(from: date)
}

/// A byte count in binary units, e.g. "1.5 GiB", for table output.
func formatByteCount(_ bytes: Int64) -> String {
    let formatter = ByteCountFormatter()
    formatter.countStyle = .memory
    return formatter.string(fromByteCount: bytes)
}

/// Use the owning workload for a restore or interface change and the
/// snapshot itself for a capture, export or deletion.
struct MutationOptions: ParsableArguments {
    @OptionGroup var global: GlobalOptions
    @Flag(name: .long, help: "Return immediately instead of waiting.") var noWait = false

    func perform(
        _ request: (any APIProtocol) async throws -> (mutation: String, resource: String?, message: String)
    ) async throws {
        try await runHandlingCLIErrors {
            let client = try CLIEnvironment.resolve(global).makeClient()
            let result = try await request(client)
            try await handleMutation(
                .init(id: result.mutation), client: client, noWait: noWait, format: global.output,
                successMessage: result.message, resourceID: result.resource)
        }
    }
}

/// Handles a 202 mutation response: waits for the mutation to finish (default)
/// or prints its id and returns (`--no-wait`). A failed mutation throws
/// `CLIError.operationFailed`, which exits nonzero.
///
/// Every mutation answers one `202` shape (STR-147, one shape since STR-151):
/// the `mutationId` alongside the resource. Waiting goes through the
/// operations endpoint — which is also what makes `strato vm delete --wait`
/// keep working, since a deleted VM has nothing left to poll.
func handleMutation(
    _ accepted: AcceptedMutation,
    client: any APIProtocol,
    noWait: Bool,
    format: OutputFormat,
    successMessage: String,
    resourceID: String? = nil
) async throws {
    if noWait {
        switch format {
        case .table:
            print("Accepted: operation \(accepted.id).")
            if let resourceID { print("Resource: \(resourceID)") }
            print("Track it with 'strato operation wait \(accepted.id)'.")
        case .json:
            var receipt = ["operationId": accepted.id]
            receipt["resourceId"] = resourceID
            print(try renderJSON(receipt))
        }
        return
    }

    let final: ResourceOperation
    do {
        final = try await OperationWaiter().wait(for: accepted, client: client)
    } catch {
        let resource = resourceID.map { " for resource \($0)" } ?? ""
        let receipt = "Operation \(accepted.id) accepted\(resource). Check 'strato operation get \(accepted.id)'.\n"
        FileHandle.standardError.write(Data(receipt.utf8))
        throw error
    }
    switch format {
    case .table:
        print(successMessage)
    case .json:
        print(try renderJSON(final))
    }
}

/// One lifecycle action on a resource, as the generated operation that
/// performs it. Each verb is its own operation in the spec, so the action is a
/// function rather than a path fragment.
typealias ResourceAction = @Sendable (any APIProtocol, String) async throws -> AcceptedMutation

/// One lifecycle action (start/stop/reboot/...) as a reusable command. A
/// conformer supplies the generated operation to call plus the wording of the
/// success message; the shared `run()` does the rest.
protocol ResourceActionCommand: AsyncParsableCommand {
    /// The resource as it appears in the success message, e.g. "VM".
    static var resourceLabel: String { get }
    static var action: ResourceAction { get }
    static var pastTense: String { get }
    var global: GlobalOptions { get }
    var id: String { get }
    var noWait: Bool { get }
}

extension ResourceActionCommand {
    func run() async throws {
        try await runHandlingCLIErrors {
            let env = try CLIEnvironment.resolve(global)
            let client = env.makeClient()
            let accepted = try await Self.action(client, id)
            try await handleMutation(
                accepted, client: client, noWait: noWait, format: global.output,
                successMessage: "\(Self.resourceLabel) \(id) \(Self.pastTense).")
        }
    }
}

/// Resolves the project for project-scoped commands: explicit flag first,
/// then the context's default.
func resolveProject(_ flag: String?, environment: CLIEnvironment) throws -> String {
    if let flag { return flag }
    if let project = environment.context.project { return project }
    throw CLIError.config(
        "No project specified. Pass --project <id> or set one on the context with "
            + "'strato context set \(environment.contextName) --project <id>'.")
}
