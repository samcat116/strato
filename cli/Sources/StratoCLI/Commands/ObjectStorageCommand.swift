import ArgumentParser
import Foundation
import StratoAPIClient
import StratoCLICore

/// `strato object-storage`: where buckets have their space.
struct ObjectStorageCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "object-storage",
        abstract: "Reserve space for a project's S3 buckets, and register sites' S3 gateways.",
        subcommands: [List.self, Get.self, Reserve.self, Release.self, Gateway.self], defaultSubcommand: List.self)

    /// One project on one site.
    struct Place: ParsableArguments {
        @Option(name: .long, help: "Site id.") var site: String
        @Option(name: .long, help: "Project id (defaults to the context's project).") var project: String?

        func project(_ global: GlobalOptions) throws -> String {
            try resolveProject(project, environment: CLIEnvironment.resolve(global))
        }
    }

    struct List: APIResultCommand {
        static let configuration = CommandConfiguration(abstract: "List a project's space at its sites.")
        @OptionGroup var global: GlobalOptions
        @Option(name: .long, help: "Project id (defaults to the context's project).") var project: String?
        var tableColumns: [String]? { ["siteId", "reservedGB", "usage.bytes", "status", "endpoint", "lastError"] }
        func request(_ client: any APIProtocol) async throws -> some Encodable {
            let id = try resolveProject(project, environment: CLIEnvironment.resolve(global))
            return try await client.listProjectObjectStorage(path: .init(projectID: id)).ok.body.json
        }
    }

    struct Get: APIResultCommand {
        static let configuration = CommandConfiguration(abstract: "Show a project's space at a site.")
        @OptionGroup var global: GlobalOptions
        @OptionGroup var place: Place
        func request(_ client: any APIProtocol) async throws -> some Encodable {
            try await client.getProjectObjectStorage(
                path: .init(projectID: place.project(global), siteId: place.site)
            ).ok.body.json
        }
    }

    struct Reserve: APIResultCommand {
        static let configuration = CommandConfiguration(
            abstract: "Reserve space at a site for a project, or change how much it has.",
            discussion: "All of it counts against the project's quotas, used or not.")
        @OptionGroup var global: GlobalOptions
        @OptionGroup var place: Place
        @Option(name: .long, help: "How much the project may store, in GiB.") var size: Int
        func validate() throws {
            guard size > 0 else { throw ValidationError("--size must be positive.") }
        }
        func request(_ client: any APIProtocol) async throws -> some Encodable {
            try await client.reserveProjectObjectStorage(
                path: .init(projectID: place.project(global), siteId: place.site), body: .json(.init(reservedGB: size))
            ).ok.body.json
        }
    }

    struct Release: APIResultCommand {
        static let configuration = CommandConfiguration(
            abstract: "Give up a project's space at a site. Its buckets have to go first, and its access keys end.")
        @OptionGroup var global: GlobalOptions
        @OptionGroup var place: Place
        func request(_ client: any APIProtocol) async throws -> some Encodable {
            try await client.deleteProjectObjectStorage(
                path: .init(projectID: place.project(global), siteId: place.site)
            ).accepted.body.json
        }
    }

    struct Gateway: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Manage the S3 gateway of a site.",
            subcommands: [GatewayGet.self, GatewaySet.self, GatewayRemove.self])
    }

    struct GatewayGet: APIResultCommand {
        static let configuration = CommandConfiguration(
            commandName: "get", abstract: "Show a site's S3 gateway and whether an agent can manage it.")
        @OptionGroup var global: GlobalOptions
        @Argument(help: "Site id.") var site: String
        func request(_ client: any APIProtocol) async throws -> some Encodable {
            try await client.getSiteObjectStorage(path: .init(siteId: site)).ok.body.json
        }
    }

    struct GatewaySet: APIResultCommand {
        static let configuration = CommandConfiguration(
            commandName: "set", abstract: "Register a Ceph Object Gateway as a site's S3 gateway, or change it.")
        @OptionGroup var global: GlobalOptions
        @Argument(help: "Site id.") var site: String
        @Option(
            name: .long,
            help:
                "UpsertObjectStorageGatewayRequest JSON file. Required fields include endpoint, accessKey. Optional fields include adminEndpoint, caCertificates, and secretKey once one is stored. Keep the file private, as the key can manage the whole gateway."
        )
        var file: String
        func request(_ client: any APIProtocol) async throws -> some Encodable {
            try await client.updateSiteObjectStorage(path: .init(siteId: site), body: .json(requestDocument(file))).ok
                .body.json
        }
    }

    struct GatewayRemove: APIResultCommand {
        static let configuration = CommandConfiguration(
            commandName: "remove",
            abstract: "Make Strato forget a site's S3 gateway. Nothing is deleted on the gateway.")
        @OptionGroup var global: GlobalOptions
        @Argument(help: "Site id.") var site: String
        @Flag(
            name: .long,
            help:
                "Also forget projects' space, buckets and access keys there. Only for a gateway that won't come back: keys keep working on it, and Strato can't revoke them any more."
        )
        var abandonAccounts = false
        func request(_ client: any APIProtocol) async throws -> some Encodable {
            _ = try await client.deleteSiteObjectStorage(
                path: .init(siteId: site), query: .init(abandonAccounts: abandonAccounts ? true : nil)
            ).noContent
            return ["status": "completed", "siteId": site]
        }
    }
}
