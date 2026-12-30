import ArgumentParser
import Foundation
import StratoAPIClient
import StratoCLICore

struct SiteCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "site", abstract: "Manage sites, agents and uplinks.",
        subcommands: [
            List.self, Create.self, Get.self, Update.self, Delete.self, Uplink.self, UplinkUpdate.self, Addresses.self,
            AddressesUpdate.self, MoveToUplink.self, AssignAgent.self, LabelsCommand<SiteMetadataTarget>.self,
        ])

    struct List: APIResultCommand {
        static let configuration = CommandConfiguration(commandName: "list", abstract: "List sites.")
        @OptionGroup var global: GlobalOptions
        @OptionGroup var filters: MetadataFilterOptions
        @OptionGroup var paging: ListOptions
        @Option(name: .long, help: "Org UUID.", transform: listFilterID) var org: String?
        func request(_ client: any APIProtocol) async throws -> some Encodable {
            try await paging.collect(id: { $0.id }) { limit, offset in
                let page = try await client.listSites(
                    query: .init(filter: filters.query, organizationId: org, limit: limit, offset: offset)
                )
                .ok.body.json
                return (page.items, page.total, page.offset)
            }
        }
    }

    struct Create: APIResultCommand {
        static let configuration = CommandConfiguration(commandName: "create", abstract: "Create a site.")
        @OptionGroup var global: GlobalOptions
        @Option(
            name: .long,
            help:
                "CreateSiteRequest JSON file. Required fields include name. Optional fields include description, organizationId, organizationalUnitId, status, latitude, longitude, locationLabel, regionCode, labels, annotations. Specify exactly one of organizationId or organizationalUnitId."
        )
        var file: String
        func request(_ client: any APIProtocol) async throws -> some Encodable {
            try await client.createSite(body: .json(requestDocument(file))).ok.body.json
        }
    }

    struct Get: APIResultCommand {
        static let configuration = CommandConfiguration(commandName: "get", abstract: "Get a site.")
        @OptionGroup var global: GlobalOptions
        @Argument(help: "Site id.") var site: String
        func request(_ client: any APIProtocol) async throws -> some Encodable {
            try await client.getSite(path: .init(siteId: site)).ok.body.json
        }
    }

    struct Update: APIResultCommand {
        static let configuration = CommandConfiguration(
            commandName: "update",
            abstract:
                "Replace site settings. Omitted descriptive fields and network controller are cleared, but omitted labels and annotations are kept."
        )
        @OptionGroup var global: GlobalOptions
        @Argument(help: "Site id.") var site: String
        @Option(
            name: .long,
            help:
                "UpdateSiteRequest JSON file. Optional fields include burstableResourcePolicy, description, networkControllerAgentId, status, latitude, longitude, locationLabel, regionCode, labels, annotations."
        )
        var file: String
        @Flag(name: .long, help: "Confirm replacement of the site settings, including removal of omitted fields.")
        var replace = false
        func request(_ client: any APIProtocol) async throws -> some Encodable {
            guard replace else {
                throw ValidationError(
                    "Pass --replace to confirm. Omitted site metadata and network controller are cleared.")
            }
            return try await client.updateSite(path: .init(siteId: site), body: .json(requestDocument(file))).ok.body
                .json
        }
    }

    struct Delete: APIResultCommand {
        static let configuration = CommandConfiguration(commandName: "delete", abstract: "Delete a site.")
        @OptionGroup var global: GlobalOptions
        @Argument(help: "Site id.") var site: String
        func request(_ client: any APIProtocol) async throws -> some Encodable {
            _ = try await client.deleteSite(path: .init(siteId: site)).noContent
            return ["status": "completed", "siteId": site]
        }
    }

    struct Uplink: APIResultCommand {
        static let configuration = CommandConfiguration(
            commandName: "uplink", abstract: "Get a site's uplink settings.")
        @OptionGroup var global: GlobalOptions
        @Argument(help: "Site id.") var site: String
        func request(_ client: any APIProtocol) async throws -> some Encodable {
            try await client.getSiteUplink(path: .init(siteId: site)).ok.body.json
        }
    }

    struct UplinkInput: ParsableArguments {
        @Option(name: .long, help: "JSON file with the complete replacement settings.")
        var file: String?
        @Flag(name: .long, help: "Remove all settings instead of providing a file.")
        var clear = false
        @Flag(name: .customLong("clear-ipv6"), help: "Apply an IPv4-only file, removing any IPv6 settings.")
        var clearIPv6 = false

        func validate() throws {
            guard clear != (file != nil), !clear || !clearIPv6 else {
                throw ValidationError("Supply --file with optional --clear-ipv6, or --clear alone.")
            }
        }

        func checkIPv6(_ address: String?, key: String) throws {
            if clearIPv6 && address != nil {
                throw ValidationError("Cannot combine \(key) with --clear-ipv6.")
            }
            if !clearIPv6 && address == nil {
                throw ValidationError("Supply \(key) or pass --clear-ipv6 to replace with IPv4 only.")
            }
        }
    }

    struct UplinkUpdate: APIResultCommand {
        static let configuration = CommandConfiguration(
            commandName: "uplink-update",
            abstract: "Replace all site uplink settings. Omitted fields are cleared.",
            discussion: """
                Set nat64 to off (default), gateway, or network. Only network accepts nat64Prefix (default 64:ff9b::/96).
                Supply an UpdateSiteUplinkRequest with type, gateway and gateway6. For IPv4 only, omit gateway6 \
                and pass --clear-ipv6. Include asNumber for BGP or sharedAddress and sharedAddress6 for peering \
                as appropriate. Omitting gatewayHostIds allows all hosts. Use --clear to revert to agent settings.
                """)
        @OptionGroup var global: GlobalOptions
        @Argument(help: "Site id.") var site: String
        @OptionGroup var input: UplinkInput
        func request(_ client: any APIProtocol) async throws -> some Encodable {
            var replacement = Components.Schemas.UpdateSiteUplinkRequest()
            if let file = input.file {
                replacement = try requestDocument(file)
                guard replacement._type != nil, replacement.gateway != nil else {
                    throw ValidationError("Supply type and gateway or pass --clear to remove the uplink settings.")
                }
                try input.checkIPv6(replacement.gateway6, key: "gateway6")
            }
            return try await client.updateSiteUplink(path: .init(siteId: site), body: .json(replacement)).ok.body.json
        }
    }

    struct Addresses: APIResultCommand {
        static let configuration = CommandConfiguration(
            commandName: "addresses", abstract: "Get the uplink addresses of a site's project routers.")
        @OptionGroup var global: GlobalOptions
        @Argument(help: "Site id.") var site: String
        func request(_ client: any APIProtocol) async throws -> some Encodable {
            try await client.getSiteUplinkAddresses(path: .init(siteId: site)).ok.body.json
        }
    }

    struct AddressesUpdate: APIResultCommand {
        static let configuration = CommandConfiguration(
            commandName: "addresses-update",
            abstract: "Replace both router address ranges. Address changes can drop open connections.",
            discussion: """
                Supply an UpdateSiteUplinkAddressesRequest with cidr and cidr6. For IPv4 only, omit cidr6 and \
                pass --clear-ipv6. Use --clear to remove both ranges.
                """)
        @OptionGroup var global: GlobalOptions
        @Argument(help: "Site id.") var site: String
        @OptionGroup var input: UplinkInput
        func request(_ client: any APIProtocol) async throws -> some Encodable {
            var replacement = Components.Schemas.UpdateSiteUplinkAddressesRequest()
            if let file = input.file {
                replacement = try requestDocument(file)
                guard replacement.cidr != nil else {
                    throw ValidationError("Supply cidr or pass --clear to remove both ranges.")
                }
                try input.checkIPv6(replacement.cidr6, key: "cidr6")
            }
            return try await client.updateSiteUplinkAddresses(path: .init(siteId: site), body: .json(replacement)).ok
                .body.json
        }
    }

    struct MoveToUplink: APIResultCommand {
        static let configuration = CommandConfiguration(
            commandName: "move-to-uplink", abstract: "Move a site's project routers to its shared uplink switch.")
        @OptionGroup var global: GlobalOptions
        @Argument(help: "Site id.") var site: String
        func request(_ client: any APIProtocol) async throws -> some Encodable {
            try await client.moveSiteToUplinkSwitch(path: .init(siteId: site)).ok.body.json
        }
    }

    struct AssignAgent: APIResultCommand {
        static let configuration = CommandConfiguration(
            commandName: "assign-agent", abstract: "Add an agent to a site.")
        @OptionGroup var global: GlobalOptions
        @Argument(help: "Site id.") var site: String
        @Argument(help: "Agent id.") var agent: String
        func request(_ client: any APIProtocol) async throws -> some Encodable {
            try await client.assignAgentToSite(path: .init(siteId: site, agentId: agent)).ok.body.json
        }
    }
}
