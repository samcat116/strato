import ArgumentParser
import Foundation
import StratoAPIClient
import StratoCLICore

struct AgentCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "agent",
        abstract: "Manage hypervisor node agents.",
        subcommands: [
            List.self, Get.self, Enroll.self, RenewCredentials.self, Enrollments.self, RevokeEnrollment.self,
            Update.self, Deregister.self, ForceOffline.self, Resume.self, Cordon.self, Uncordon.self,
            Drain.self, DrainStatus.self, StopDrain.self, UpdateBinary.self, CancelUpdate.self, AdoptWorkloads.self,
            LabelsCommand<AgentMetadataTarget>.self,
        ],
        defaultSubcommand: List.self
    )

    struct List: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "List agents.")

        @OptionGroup var global: GlobalOptions
        @OptionGroup var filters: MetadataFilterOptions
        @OptionGroup var paging: ListOptions
        @Option(name: .long, help: "Filter by organization id.", transform: listFilterID) var org: String?

        func run() async throws {
            try await runHandlingCLIErrors {
                let environment = try CLIEnvironment.resolve(global)
                let client = environment.makeClient()
                let agents: [Components.Schemas.AgentDetail]
                if paging.offset == 0 && paging.limit == nil {
                    agents = try await collectCursorItems { cursor in
                        let page = try await client.listAgents(
                            query: .init(
                                filter: filters.query, organizationId: org, limit: listPageLimit, cursor: cursor)
                        ).ok.body.json
                        guard page.total == nil && page.offset == nil else {
                            throw CLIError.unexpectedResponse("Expected cursor-based agent pagination.")
                        }
                        return (page.items, page.nextCursor)
                    }
                } else {
                    agents = try await paging.collect(id: { $0.id }) { limit, offset in
                        let page = try await client.listAgents(
                            query: .init(filter: filters.query, organizationId: org, limit: limit, offset: offset)
                        ).ok.body.json
                        return (page.items, page.total, page.offset)
                    }
                }
                try printResult(agents, format: global.output) {
                    var table = TextTable(
                        headers: ["id", "name", "hostname", "version", "arch", "online", "last heartbeat"])
                    for agent in agents {
                        table.addRow([
                            agent.id, agent.name, agent.hostname,
                            agent.version, agent.architecture?.rawValue ?? "",
                            (agent.isOnline ? "yes" : "no") + (agent.cordoned == true ? ", cordoned" : ""),
                            formatDate(agent.lastHeartbeat),
                        ])
                    }
                    return table
                }
            }
        }
    }

    struct Get: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Show one agent.")

        @OptionGroup var global: GlobalOptions

        @Argument(help: "Agent id.")
        var id: String

        func run() async throws {
            try await runHandlingCLIErrors {
                let environment = try CLIEnvironment.resolve(global)
                let agent = try await environment.makeClient()
                    .getAgent(path: .init(agentId: id)).ok.body.json
                try printResult(agent, format: global.output) {
                    var table = TextTable(headers: ["field", "value"])
                    table.addRow(["id", agent.id])
                    table.addRow(["name", agent.name])
                    table.addRow(["hostname", agent.hostname])
                    table.addRow(["version", agent.version])
                    table.addRow(["architecture", agent.architecture?.rawValue ?? ""])
                    table.addRow(["os", agent.operatingSystem?.rawValue ?? ""])
                    table.addRow(["online", agent.isOnline ? "yes" : "no"])
                    table.addRow(["cordoned", agent.cordoned == true ? "yes" : "no"])
                    table.addRow(["labels", formatMetadata(agent.labels?.additionalProperties)])
                    table.addRow(["annotations", formatMetadata(agent.annotations?.additionalProperties)])
                    table.addRow(["last heartbeat", formatDate(agent.lastHeartbeat)])
                    table.addRow(["registered", formatDate(agent.createdAt)])
                    return table
                }
            }
        }
    }

    struct Enroll: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Enroll a new hypervisor node, printing its bootstrap command.")

        @OptionGroup var global: GlobalOptions

        @Argument(help: "Name for the new agent.")
        var name: String

        @Option(name: .long, help: "Owning organization id (defaults to the context's organization).")
        var org: String?

        @Option(name: .long, help: "Owning folder (organizational unit) id.")
        var folder: String?

        // Required by the API: every enrolled agent joins an availability zone.
        @Option(name: .long, help: "Site id to place the agent in.")
        var site: String

        @Option(name: .long, help: "Hours before the enrollment expires.")
        var expiresIn: Int?

        func run() async throws {
            try await runHandlingCLIErrors {
                let env = try CLIEnvironment.resolve(global)
                let organizationId = org ?? (folder == nil ? env.context.organization : nil)
                guard organizationId != nil || folder != nil else {
                    throw CLIError.config(
                        "An enrollment needs an owning scope: pass --org <id> or --folder <id>, "
                            + "or set an organization on the context.")
                }

                let enrollment = try await env.makeClient().createAgentEnrollment(
                    body: .json(
                        .init(
                            agentName: name, expirationHours: expiresIn, siteId: site,
                            organizationId: organizationId, organizationalUnitId: folder))
                ).ok.body.json

                switch global.output {
                case .table:
                    print("Enrollment for '\(enrollment.agentName)' created.")
                    print("Expires: \(formatDate(enrollment.expiresAt))")
                    print("\nRun this on the new node:\n")
                    print("    \(enrollment.bootstrapCommand)")
                case .json:
                    print(try renderJSON(enrollment))
                }
            }
        }
    }

    struct RenewCredentials: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "renew-credentials",
            abstract: "Let a registered node that can't reconnect join again, printing the command to run on it.",
            discussion: """
                A node that was offline for longer than its SPIRE certificate lasts can't rejoin by \
                itself. The printed command gives it a new identity. The agent and its workload \
                placements are kept.
                """)

        @OptionGroup var global: GlobalOptions

        @Argument(help: "Agent id.")
        var id: String

        func run() async throws {
            try await runHandlingCLIErrors {
                let environment = try CLIEnvironment.resolve(global)
                let renewal = try await environment.makeClient()
                    .renewAgentCredentials(path: .init(agentId: id)).ok.body.json

                switch global.output {
                case .table:
                    print("Run this on '\(renewal.agentName)' before \(formatDate(renewal.expiresAt)):\n")
                    print("    \(renewal.bootstrapCommand)")
                case .json:
                    print(try renderJSON(renewal))
                }
            }
        }
    }
}
