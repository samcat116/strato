import ArgumentParser
import Foundation
import StratoAPIClient
import StratoCLICore

/// Policies as files in Git (#2040).
extension PolicyCommand {
    /// A folder of policy files and the name it goes by.
    struct Files: ParsableArguments {
        @Argument(help: "The folder with one YAML file for each policy.", completion: .directory) var folder: String
        @Option(
            name: .long,
            help: """
                The name of this set of files, which each of its policies remembers. Defaults to the folder's name. \
                Two repositories need different names.
                """)
        var set: String?

        func request(_ policies: PolicyClient) async throws -> Components.Schemas.AccessPolicyPlanRequest {
            let folder = URL(fileURLWithPath: folder, isDirectory: true)
            // Read before anything is asked of the server.
            let files = try PolicyFolder.read(folder)
            return .init(
                organizationId: try await policies.organizationID(), set: try set ?? PolicyFolder.setName(of: folder),
                policies: files)
        }
    }

    struct Plan: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "plan", abstract: "Show what applying a folder of policy files would change.",
            discussion: """
                Changes nothing. Exits with 0 when everything is as the files say, with 2 when applying them would \
                change something, and with 1 when they can't be applied.
                """)
        @OptionGroup var scope: Scope
        @OptionGroup var files: Files

        func run() async throws {
            try await runHandlingCLIErrors {
                let policies = try scope.client()
                let plan = try await policies.plan(files.request(policies))
                try PolicyCommand.show(plan, format: scope.global.output)
                if scope.global.output == .table, !plan.changes.isEmpty {
                    let set = files.set.map { " --set '\($0)'" } ?? ""
                    print(
                        "\nTo apply exactly this: strato policy apply '\(files.folder)'\(set) --expect \(plan.fingerprint)"
                    )
                }
                if !plan.changes.isEmpty { throw ExitCode(2) }
            }
        }
    }

    struct Apply: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "apply", abstract: "Make the policies what a folder of files says.",
            discussion: """
                Makes all of the changes or none. A policy whose file is gone is removed. Policies from other sets of \
                files, or made without files, are left alone.
                """)
        @OptionGroup var scope: Scope
        @OptionGroup var files: Files
        @Flag(name: .long, help: "Apply without asking.") var yes = false
        @Option(name: .long, help: "Apply only if the plan still has this fingerprint, without asking.")
        var expect: String?

        func run() async throws {
            try await runHandlingCLIErrors {
                let policies = try scope.client()
                let request = try await files.request(policies)
                let plan = try await policies.plan(request)
                if let expect, expect != plan.fingerprint {
                    try PolicyCommand.show(plan, format: scope.global.output)
                    throw PolicyClient.outdated
                }
                guard !plan.changes.isEmpty else {
                    try PolicyCommand.show(plan, format: scope.global.output)
                    return
                }
                if !yes, expect == nil {
                    try PolicyCommand.show(plan, format: scope.global.output)
                    guard standardInputIsTerminal() else {
                        throw CLIError.config("Pass --yes to apply this without being asked. Nothing was changed.")
                    }
                    FileHandle.standardError.write(Data("\nApply these changes? Type yes: ".utf8))
                    guard readLine() == "yes" else { throw CLIError.config("Nothing was changed.") }
                }
                switch try await policies.apply(plan, of: request) {
                case .applied(let done):
                    switch scope.global.output {
                    case .table:
                        if yes || expect != nil { try PolicyCommand.show(done, format: .table) }
                        print("\nApplied.")
                    case .json: if yes || expect != nil { print(try renderJSON(done)) }
                    }
                case .outdated(let new):
                    try PolicyCommand.show(new, format: scope.global.output)
                    throw PolicyClient.outdated
                }
            }
        }
    }

    struct Export: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "export", abstract: "Write the policies that weren't made from files as files.",
            discussion: """
                Applying the folder afterwards changes nobody's access. From then on these policies are managed from \
                the files.
                """)
        @OptionGroup var scope: Scope
        @Argument(help: "The folder to write to.", completion: .directory) var folder: String
        @Option(name: .long, help: "Write the policies that this set of files made instead.") var set: String?
        @Flag(name: .long, help: "Replace files that say something else.") var force = false

        func run() async throws {
            try await runHandlingCLIErrors {
                let policies = try scope.client()
                let found = try await policies.client.exportAccessPolicies(
                    query: .init(organization: policies.organizationID(), set: set)
                ).ok.body.json
                let written = try PolicyFolder.write(
                    found.policies, to: URL(fileURLWithPath: folder, isDirectory: true), replacing: force)
                for skipped in found.skipped {
                    FileHandle.standardError.write(Data("Left out '\(skipped.name)': \(skipped.reason).\n".utf8))
                }
                switch scope.global.output {
                case .table:
                    let same = found.policies.count - written.count
                    print(
                        "Wrote \(written.count) files to \(folder)." + (same > 0 ? " \(same) were already there." : ""))
                case .json: print(try renderJSON(found))
                }
            }
        }
    }

    struct Detach: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "detach", abstract: "Stop managing a policy from files.",
            discussion: """
                The policy stays as it is, and people can change it directly. Remove its file too: while the file is \
                there, applying the folder takes the policy over again.
                """)
        @OptionGroup var scope: Scope
        @Argument(help: "Policy name or id.") var policy: String

        func run() async throws {
            try await runHandlingCLIErrors {
                let policies = try scope.client()
                let found = try await policies.policy(policy)
                let saved = try await policies.client.detachAccessPolicy(path: .init(policyID: found.id)).ok.body.json
                switch scope.global.output {
                case .table: print("Policy '\(saved.name)' is no longer managed from files.")
                case .json: print(try renderJSON(saved))
                }
            }
        }
    }

    fileprivate static func show(_ plan: Components.Schemas.AccessPolicyPlan, format: OutputFormat) throws {
        switch format {
        case .table: print(PolicyPlanText.lines(plan))
        case .json: print(try renderJSON(plan))
        }
    }
}
