import ArgumentParser
import Foundation
import StratoAPIClient
import StratoCLICore

/// Both 202 and 204 mean the change was saved. Only 204 confirms disconnection.
private struct DisconnectReceipt: Encodable {
    let agentId: String
    let disconnectConfirmed: Bool
    let message: String?
}

extension AgentCommand {

    struct Enrollments: APIResultCommand {
        static let configuration = CommandConfiguration(commandName: "enrollments", abstract: "List agent enrollments.")
        @OptionGroup var global: GlobalOptions
        @OptionGroup var paging: ListOptions
        @Option(name: .long, help: "Org UUID.", transform: listFilterID) var org: String?
        func request(_ client: any APIProtocol) async throws -> some Encodable {
            try await paging.collect(id: { $0.id }) { limit, offset in
                let page = try await client.listAgentEnrollments(
                    query: .init(organizationId: org, limit: limit, offset: offset)
                ).ok.body.json
                return (page.items, page.total, page.offset)
            }
        }
    }

    struct RevokeEnrollment: APIResultCommand {
        static let configuration = CommandConfiguration(
            commandName: "revoke-enrollment", abstract: "Revoke an agent enrollment.")
        @OptionGroup var global: GlobalOptions
        @Argument(help: "Enrollment id.") var enrollment: String
        @Flag(
            name: .long, inversion: .prefixedNo,
            help: "Only for deployments managing SPIRE entries separately. Leave those entries in place.")
        var skipSpireDeprovision: Bool?
        func request(_ client: any APIProtocol) async throws -> some Encodable {
            _ = try await client.revokeAgentEnrollment(
                path: .init(enrollmentId: enrollment), query: .init(skipSpireDeprovision: skipSpireDeprovision)
            ).noContent
            return ["status": "completed", "enrollmentId": enrollment]
        }
    }

    struct Update: APIResultCommand {
        static let configuration = CommandConfiguration(commandName: "update", abstract: "Update agent properties.")
        @OptionGroup var global: GlobalOptions
        @Argument(help: "Agent id.") var agent: String
        @Option(
            name: .long, help: "UpdateAgentRequest JSON file. Optional fields include autoUpdate, labels, annotations.")
        var file: String
        func request(_ client: any APIProtocol) async throws -> some Encodable {
            try await client.updateAgentProperties(path: .init(agentId: agent), body: .json(requestDocument(file))).ok
                .body.json
        }
    }

    struct Deregister: APIResultCommand {
        static let configuration = CommandConfiguration(commandName: "deregister", abstract: "Deregister an agent.")
        @OptionGroup var global: GlobalOptions
        @Argument(help: "Agent id.") var agent: String
        @Flag(
            name: .long, inversion: .prefixedNo,
            help: "Only for deployments managing SPIRE entries separately. Leave those entries in place.")
        var skipSpireDeprovision: Bool?
        func request(_ client: any APIProtocol) async throws -> some Encodable {
            let result = try await client.deregisterAgent(
                path: .init(agentId: agent), query: .init(skipSpireDeprovision: skipSpireDeprovision))
            if case .accepted(let accepted) = result {
                let report = try accepted.body.json
                return DisconnectReceipt(
                    agentId: agent, disconnectConfirmed: report.disconnectConfirmed, message: report.message)
            }
            _ = try result.noContent
            return DisconnectReceipt(agentId: agent, disconnectConfirmed: true, message: nil)
        }
    }

    struct ForceOffline: APIResultCommand {
        static let configuration = CommandConfiguration(
            commandName: "force-offline", abstract: "Force an agent offline.")
        @OptionGroup var global: GlobalOptions
        @Argument(help: "Agent id.") var agent: String
        func request(_ client: any APIProtocol) async throws -> some Encodable {
            let result = try await client.forceAgentOffline(path: .init(agentId: agent))
            if case .accepted(let accepted) = result {
                let report = try accepted.body.json
                return DisconnectReceipt(
                    agentId: agent, disconnectConfirmed: report.disconnectConfirmed, message: report.message)
            }
            _ = try result.noContent
            return DisconnectReceipt(agentId: agent, disconnectConfirmed: true, message: nil)
        }
    }

    struct Resume: APIResultCommand {
        static let configuration = CommandConfiguration(
            commandName: "resume", abstract: "Release an agent's administrative offline hold.")
        @OptionGroup var global: GlobalOptions
        @Argument(help: "Agent id.") var agent: String
        func request(_ client: any APIProtocol) async throws -> some Encodable {
            _ = try await client.resumeAgent(path: .init(agentId: agent)).noContent
            return ["status": "completed", "agentId": agent]
        }
    }

    struct UpdateBinary: APIResultCommand {
        static let configuration = CommandConfiguration(
            commandName: "update-binary", abstract: "Update an agent's binary.")
        @OptionGroup var global: GlobalOptions
        @Argument(help: "Agent id.") var agent: String
        @Option(
            name: .long,
            help:
                "AgentUpdateRequest JSON file. Optional fields include force, artifactUrl, sha256, artifactKind, tarballMember, targetVersion."
        )
        var file: String?
        func request(_ client: any APIProtocol) async throws -> some Encodable {
            try await client.updateAgentBinary(
                path: .init(agentId: agent), body: file.map { .json(try requestDocument($0)) }
            ).accepted.body.json
        }
    }

    struct CancelUpdate: APIResultCommand {
        static let configuration = CommandConfiguration(
            commandName: "cancel-update", abstract: "Cancel an agent's update assignment.")
        @OptionGroup var global: GlobalOptions
        @Argument(help: "Agent id.") var agent: String
        func request(_ client: any APIProtocol) async throws -> some Encodable {
            try await client.cancelAgentUpdate(path: .init(agentId: agent)).ok.body.json
        }
    }

    struct AdoptWorkloads: APIResultCommand {
        static let configuration = CommandConfiguration(
            commandName: "adopt-workloads", abstract: "Adopt workloads from a superseded agent record.")
        @OptionGroup var global: GlobalOptions
        @Argument(help: "Agent id.") var agent: String
        @Option(name: .long, help: "AdoptWorkloadsRequest JSON file. Required fields include fromAgentId.")
        var file: String
        func request(_ client: any APIProtocol) async throws -> some Encodable {
            try await client.adoptAgentWorkloads(path: .init(agentId: agent), body: .json(requestDocument(file))).ok
                .body.json
        }
    }
}
