import ArgumentParser
import Foundation
import StratoAPIClient
import StratoCLICore

struct FloatingIPCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "floating-ip", abstract: "Manage floating addresses and their pools.",
        subcommands: [
            Pools.self, PoolCreate.self, PoolGet.self, PoolUpdate.self, PoolDelete.self, List.self, Allocate.self,
            Get.self, Release.self, Attach.self, Detach.self, LabelsCommand<FloatingIPMetadataTarget>.self,
        ])

    struct Pools: APIResultCommand {
        static let configuration = CommandConfiguration(commandName: "pools", abstract: "List floating IP pools.")
        @OptionGroup var global: GlobalOptions
        @OptionGroup var paging: ListOptions
        func request(_ client: any APIProtocol) async throws -> some Encodable {
            try await paging.collect(id: { $0.id }) { limit, offset in
                let page = try await client.listFloatingIPPools(query: .init(limit: limit, offset: offset)).ok.body.json
                return (page.items, page.total, page.offset)
            }
        }
    }

    struct PoolCreate: APIResultCommand {
        static let configuration = CommandConfiguration(
            commandName: "pool-create", abstract: "Create a floating IP pool.")
        @OptionGroup var global: GlobalOptions
        @Option(
            name: .long,
            help:
                "CreateFloatingIPPoolRequest JSON file. Required fields include name, cidr, siteId. Optional fields include gateway, organizationId, organizationalUnitId."
        )
        var file: String
        func request(_ client: any APIProtocol) async throws -> some Encodable {
            try await client.createFloatingIPPool(body: .json(requestDocument(file))).ok.body.json
        }
    }

    struct PoolGet: APIResultCommand {
        static let configuration = CommandConfiguration(commandName: "pool-get", abstract: "Get a floating IP pool.")
        @OptionGroup var global: GlobalOptions
        @Argument(help: "Pool id.") var pool: String
        func request(_ client: any APIProtocol) async throws -> some Encodable {
            try await client.getFloatingIPPool(path: .init(poolId: pool)).ok.body.json
        }
    }

    struct PoolUpdate: APIResultCommand {
        static let configuration = CommandConfiguration(
            commandName: "pool-update", abstract: "Replace the site and gateway of a floating IP pool.")
        @OptionGroup var global: GlobalOptions
        @Argument(help: "Pool id.") var pool: String
        @Option(
            name: .long,
            help:
                "UpdateFloatingIPPoolRequest JSON file with siteId and gateway. To remove the gateway, omit gateway and pass --clear-gateway."
        )
        var file: String
        @Flag(name: .long, help: "Remove the pool gateway when the file omits it.")
        var clearGateway = false
        func request(_ client: any APIProtocol) async throws -> some Encodable {
            let replacement: Components.Schemas.UpdateFloatingIPPoolRequest = try requestDocument(file)
            guard clearGateway == (replacement.gateway == nil) else {
                throw ValidationError("Supply gateway in the file or pass --clear-gateway, but not both.")
            }
            return try await client.updateFloatingIPPool(path: .init(poolId: pool), body: .json(replacement)).ok.body
                .json
        }
    }

    struct PoolDelete: APIResultCommand {
        static let configuration = CommandConfiguration(
            commandName: "pool-delete", abstract: "Delete a floating IP pool.")
        @OptionGroup var global: GlobalOptions
        @Argument(help: "Pool id.") var pool: String
        func request(_ client: any APIProtocol) async throws -> some Encodable {
            _ = try await client.deleteFloatingIPPool(path: .init(poolId: pool)).noContent
            return ["status": "completed", "poolId": pool]
        }
    }

    struct List: APIResultCommand {
        static let configuration = CommandConfiguration(commandName: "list", abstract: "List floating IPs.")
        @OptionGroup var global: GlobalOptions
        @OptionGroup var filters: MetadataFilterOptions
        @OptionGroup var paging: ListOptions
        @Option(name: .long, help: "Project UUID.", transform: listFilterID) var project: String?
        func request(_ client: any APIProtocol) async throws -> some Encodable {
            try await paging.collect(id: { $0.id }) { limit, offset in
                let page = try await client.listFloatingIPs(
                    query: .init(filter: filters.query, projectId: project, limit: limit, offset: offset)
                ).ok.body.json
                return (page.items, page.total, page.offset)
            }
        }
    }

    struct Allocate: APIResultCommand {
        static let configuration = CommandConfiguration(commandName: "allocate", abstract: "Allocate a floating IP.")
        @OptionGroup var global: GlobalOptions
        @Option(
            name: .long,
            help:
                "CreateFloatingIPRequest JSON file. Required fields include poolId, projectId. Optional fields include labels, annotations."
        )
        var file: String
        func request(_ client: any APIProtocol) async throws -> some Encodable {
            try await client.allocateFloatingIP(body: .json(requestDocument(file))).ok.body.json
        }
    }

    struct Get: APIResultCommand {
        static let configuration = CommandConfiguration(commandName: "get", abstract: "Get a floating IP.")
        @OptionGroup var global: GlobalOptions
        @Argument(help: "Floating IP id.") var floatingIp: String
        func request(_ client: any APIProtocol) async throws -> some Encodable {
            try await client.getFloatingIP(path: .init(floatingIpId: floatingIp)).ok.body.json
        }
    }

    struct Release: APIResultCommand {
        static let configuration = CommandConfiguration(commandName: "release", abstract: "Release a floating IP.")
        @OptionGroup var global: GlobalOptions
        @Argument(help: "Floating IP id.") var floatingIp: String
        func request(_ client: any APIProtocol) async throws -> some Encodable {
            _ = try await client.releaseFloatingIP(path: .init(floatingIpId: floatingIp)).noContent
            return ["status": "completed", "floatingIpId": floatingIp]
        }
    }

    struct Attach: APIResultCommand {
        static let configuration = CommandConfiguration(
            commandName: "attach", abstract: "Attach a floating IP to a VM NIC or a load balancer.")
        @OptionGroup var global: GlobalOptions
        @Argument(help: "Floating IP id.") var floatingIp: String
        @Option(
            name: .long,
            help: "AttachFloatingIPRequest JSON file. Optional fields include vmId, interfaceId, loadBalancerId.")
        var file: String
        func request(_ client: any APIProtocol) async throws -> some Encodable {
            try await client.attachFloatingIP(path: .init(floatingIpId: floatingIp), body: .json(requestDocument(file)))
                .ok.body.json
        }
    }

    struct Detach: APIResultCommand {
        static let configuration = CommandConfiguration(
            commandName: "detach", abstract: "Detach a floating IP from its VM NIC or load balancer.")
        @OptionGroup var global: GlobalOptions
        @Argument(help: "Floating IP id.") var floatingIp: String
        func request(_ client: any APIProtocol) async throws -> some Encodable {
            try await client.detachFloatingIP(path: .init(floatingIpId: floatingIp)).ok.body.json
        }
    }
}
