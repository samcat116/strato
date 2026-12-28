import ArgumentParser
import Foundation
import StratoAPIClient
import StratoCLICore

struct IAMCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "iam", abstract: "Check actions and inspect authorization decisions.",
        subcommands: [Check.self, WhoCan.self, Actions.self, Version.self, Decisions.self, Summary.self])

    static var nodeTypeHelp: ArgumentHelp {
        let names = Components.Schemas.IAMNodeType.allCases.map(\.rawValue).joined(separator: ", ")
        return ArgumentHelp("Node type: \(names).")
    }

    struct Check: APIResultCommand {
        static let configuration = CommandConfiguration(
            commandName: "check", abstract: "Check a batch of canonical actions.")
        @OptionGroup var global: GlobalOptions
        @Option(
            name: .long,
            help: "IAMActionCheckRequest JSON file. Required fields include checks. Optional fields include principal.")
        var file: String
        func request(_ client: any APIProtocol) async throws -> some Encodable {
            try await client.checkActions(body: .json(requestDocument(file))).ok.body.json
        }
    }

    struct WhoCan: APIResultCommand {
        static let configuration = CommandConfiguration(
            commandName: "who-can", abstract: "List every principal that can perform an action on a resource.")
        @OptionGroup var global: GlobalOptions
        @Option(name: .long, help: "IAMWhoCanRequest JSON file. Required fields include action, node.")
        var file: String
        func request(_ client: any APIProtocol) async throws -> some Encodable {
            try await client.whoCanPerformAction(body: .json(requestDocument(file))).ok.body.json
        }
    }

    struct Actions: APIResultCommand {
        static let configuration = CommandConfiguration(commandName: "actions", abstract: "The action catalog.")
        @OptionGroup var global: GlobalOptions

        func request(_ client: any APIProtocol) async throws -> some Encodable {
            try await client.listIAMActions().ok.body.json
        }
    }

    struct Version: APIResultCommand {
        static let configuration = CommandConfiguration(commandName: "version", abstract: "Get the policy-set version.")
        @OptionGroup var global: GlobalOptions

        func request(_ client: any APIProtocol) async throws -> some Encodable {
            try await client.getPolicySetVersion().ok.body.json
        }
    }

    struct Decisions: APIResultCommand {
        static let configuration = CommandConfiguration(
            commandName: "decisions", abstract: "List authorization decision-log entries.")
        @OptionGroup var global: GlobalOptions
        @Option(name: .long, help: "Maximum entries (1–500, default 100).") var limit: Int?
        @Option(name: .long, help: "Only decisions strictly before this ISO 8601 timestamp.")
        var before: String?
        @Option(
            name: .long,
            help: "Continue after the oldest decision UUID on the previous page, including same-second decisions.",
            transform: listFilterID)
        var beforeId: String?

        var tableColumns: [String]? { ["id", "createdAt", "subject", "action", "decision", "nodeType", "nodeID"] }

        func validate() throws {
            if let before {
                guard beforeId == nil else { throw ValidationError("Use either --before or --before-id.") }
                _ = try checkedInternetDate(before)
            }
        }

        func request(_ client: any APIProtocol) async throws -> some Encodable {
            try await client.listIAMDecisionLogs(query: .init(limit: limit, before: before, beforeId: beforeId))
                .ok.body.json
        }
    }

    struct Summary: APIResultCommand {
        static let configuration = CommandConfiguration(
            commandName: "summary", abstract: "Summarize decision-log entries by canonical decision.")
        @OptionGroup var global: GlobalOptions
        @Option(name: .long, help: "Since hours.") var sinceHours: Int?
        @Option(name: .long, help: "Limit.") var limit: Int?
        func request(_ client: any APIProtocol) async throws -> some Encodable {
            try await client.getIAMDecisionLogSummary(query: .init(sinceHours: sinceHours, limit: limit)).ok.body.json
        }
    }
}
