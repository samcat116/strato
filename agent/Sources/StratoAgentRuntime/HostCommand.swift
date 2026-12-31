import ArgumentParser
import Foundation
import StratoAgentCore
import StratoShared

#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

extension StratoAgent {
    /// What an operator does with the host itself.
    struct Host: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "host", abstract: "Set up the host that this agent runs on", subcommands: [Setup.self])
    }
}

extension StratoAgent.Host {
    struct Setup: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "setup",
            abstract: "Bring this host up to date with what this version of the agent expects",
            discussion: """
                Shows what would change and what that interrupts, asks, and then does it. Only what differs \
                changes, so it does nothing on a host that is up to date and can run again after a failure. It \
                needs no enrollment token, keeps the choices of the installer's first run, and doesn't change \
                the agent itself.

                It also installs newer packages of Open vSwitch, OVN and FRR, which Ubuntu's automatic updates \
                leave out on this host because VMs notice them. To keep one of them as it is, run \
                "apt-mark hold" for its package. libvirt stays in its version.

                The steps are those of the program that runs this. To see what a new version would change, run \
                this command of a downloaded agent.
                """)

        @Flag(name: .long, help: "Show what would change, and stop there")
        var dryRun = false

        @Flag(name: .shortAndLong, help: "Don't ask before changing something")
        var yes = false

        @Flag(name: .long, help: "Do only what nobody notices, and leave the rest for an operator. Doesn't ask")
        var automatic = false

        @Flag(name: .long, help: "Print JSON for programs. Progress goes to standard error")
        var json = false

        func run() async throws {
            var result = HostSetupResult()
            do {
                // An agent that doesn't run as root asks a new version this way
                // before an update (#2136). Looking changes nothing.
                guard HostSetupInstaller.canChangeThisHost || (dryRun && json) else {
                    throw ValidationError("Run this as root, for example with sudo.")
                }
                try await setUp(&result)
            } catch {
                result.error = (error as? ValidationError)?.message ?? "\(error)"
                Self.report("error: \(result.error ?? "")")
            }
            if json { try printJSON(result) }
            if result.error != nil { throw ExitCode.failure }
        }

        private func setUp(_ result: inout HostSetupResult) async throws {
            let installer = HostSetupInstaller(version: BuildInfo.version) { Self.report($0) }
            guard var plan = automatic ? try await installer.automaticPlan() : try await installer.plan()
            else { return }
            result.host = plan
            // apt can only say what it would do for packages that it knows.
            if !dryRun, !automatic,
                plan.hasPackagesCheckedAt || plan.changes.contains(where: { $0.id == "packages" })
            {
                await installer.refreshPackageLists()
                plan = try await installer.plan()
                result.host = plan
            }
            if !json { Self.show(HostSetupPlanText(plan, saysAgentRestart: dryRun).description + "\n") }
            if dryRun, !json, plan.hasPackagesCheckedAt {
                let date = plan.packagesCheckedAt.date.formatted(.iso8601)
                Self.show(
                    "\nThis host last looked for newer packages at \(date). A dry run doesn't look for them.\n")
            }
            guard !dryRun, plan.mode == "managed", !plan.changes.isEmpty || plan.appliedVersion != BuildInfo.version
            else { return }
            if !plan.changes.isEmpty, !yes, !automatic {
                guard !json, isatty(STDIN_FILENO) == 1 else {
                    throw ValidationError("Nothing was changed. Add --yes to do this without being asked.")
                }
                Self.show("\nMake these changes? [y/N] ")
                guard ["y", "yes"].contains(readLine()?.lowercased()) else {
                    print("Nothing was changed.")
                    return
                }
            }
            do {
                result.done = try await installer.run(automatic ? .automatic : .everything)
            } catch let error as HostSetupInstaller.Interrupted {
                result.done = error.done
                result.host = try? await installer.plan()
                throw error
            }
            result.host = try await installer.plan()
            guard !json, !result.done.isEmpty else { return }
            let left = result.host?.changes.count ?? 0
            print(
                left == 0
                    ? "\nThis host is up to date."
                    : "\nLeft for an operator: \(left == 1 ? "1 change" : "\(left) changes"). See: strato-agent host "
                        + "setup --dry-run")
            if result.done.contains(where: HostSetupPlanText.waitsForAgentRestart) {
                print(HostSetupPlanText.agentRestart)
            }
        }

        /// Not `print`, which keeps it back while errors already show.
        private static func show(_ text: String) { FileHandle.standardOutput.write(Data(text.utf8)) }

        private static func report(_ line: String) { FileHandle.standardError.write(Data("\(line)\n".utf8)) }

        private func printJSON(_ result: HostSetupResult) throws {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            print(String(decoding: try encoder.encode(result), as: UTF8.self))
        }
    }
}
