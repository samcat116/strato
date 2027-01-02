import ArgumentParser
import Foundation
import StratoAPIClient
import StratoCLICore

struct LoadBalancerCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "load-balancer", abstract: "Manage load balancers, listeners and backends.",
        subcommands: [
            List.self, Create.self, Get.self, Update.self, Delete.self, Listeners.self, ListenerCreate.self,
            ListenerUpdate.self, ListenerDelete.self, Backends.self, BackendCreate.self, BackendDelete.self,
            BackendRetire.self,
            LabelsCommand<LoadBalancerMetadataTarget>.self,
        ])

    struct List: APIResultCommand {
        static let configuration = CommandConfiguration(commandName: "list", abstract: "List load balancers.")
        @OptionGroup var global: GlobalOptions
        @OptionGroup var filters: MetadataFilterOptions
        @OptionGroup var paging: ListOptions
        @Option(name: .long, help: "Project UUID.", transform: listFilterID) var project: String?
        func request(_ client: any APIProtocol) async throws -> some Encodable {
            try await paging.collect(id: { $0.id }) { limit, offset in
                let page = try await client.listLoadBalancers(
                    query: .init(filter: filters.query, projectId: project, limit: limit, offset: offset)
                ).ok.body.json
                return (page.items, page.total, page.offset)
            }
        }
    }

    struct Create: APIResultCommand {
        static let configuration = CommandConfiguration(commandName: "create", abstract: "Create a load balancer.")
        @OptionGroup var global: GlobalOptions
        @Option(
            name: .long,
            help:
                "CreateLoadBalancerRequest JSON file. Required fields include name, logicalNetworkId, protocol. Optional fields include projectId, healthCheck, labels, annotations."
        )
        var file: String
        func request(_ client: any APIProtocol) async throws -> some Encodable {
            try await client.createLoadBalancer(body: .json(requestDocument(file))).ok.body.json
        }
    }

    struct Get: APIResultCommand {
        static let configuration = CommandConfiguration(commandName: "get", abstract: "Get a load balancer.")
        @OptionGroup var global: GlobalOptions
        @Argument(help: "Load balancer id.") var loadBalancer: String
        func request(_ client: any APIProtocol) async throws -> some Encodable {
            try await client.getLoadBalancer(path: .init(loadBalancerId: loadBalancer)).ok.body.json
        }
    }

    struct Update: APIResultCommand {
        static let configuration = CommandConfiguration(commandName: "update", abstract: "Update a load balancer.")
        @OptionGroup var global: GlobalOptions
        @Argument(help: "Load balancer id.") var loadBalancer: String
        @Option(
            name: .long,
            help:
                "UpdateLoadBalancerRequest JSON file. Optional fields include name, protocol, healthCheck, labels, annotations."
        )
        var file: String
        func request(_ client: any APIProtocol) async throws -> some Encodable {
            try await client.updateLoadBalancer(
                path: .init(loadBalancerId: loadBalancer), body: .json(requestDocument(file))
            ).ok.body.json
        }
    }

    struct Delete: APIResultCommand {
        static let configuration = CommandConfiguration(commandName: "delete", abstract: "Delete a load balancer.")
        @OptionGroup var global: GlobalOptions
        @Argument(help: "Load balancer id.") var loadBalancer: String
        func request(_ client: any APIProtocol) async throws -> some Encodable {
            _ = try await client.deleteLoadBalancer(path: .init(loadBalancerId: loadBalancer)).noContent
            return ["status": "completed", "loadBalancerId": loadBalancer]
        }
    }

    struct Listeners: APIResultCommand {
        static let configuration = CommandConfiguration(
            commandName: "listeners", abstract: "List load balancer listeners.")
        @OptionGroup var global: GlobalOptions
        @Argument(help: "Load balancer id.") var loadBalancer: String
        func request(_ client: any APIProtocol) async throws -> some Encodable {
            try await client.listLoadBalancerListeners(path: .init(loadBalancerId: loadBalancer)).ok.body.json
        }
    }

    struct ListenerCreate: APIResultCommand {
        static let configuration = CommandConfiguration(
            commandName: "listener-create", abstract: "Add a load balancer listener.")
        @OptionGroup var global: GlobalOptions
        @Argument(help: "Load balancer id.") var loadBalancer: String
        @Option(name: .long, help: "LoadBalancerListenerRequest JSON file. Required fields include port, backendPort.")
        var file: String
        func request(_ client: any APIProtocol) async throws -> some Encodable {
            try await client.createLoadBalancerListener(
                path: .init(loadBalancerId: loadBalancer), body: .json(requestDocument(file))
            ).ok.body.json
        }
    }

    struct ListenerUpdate: APIResultCommand {
        static let configuration = CommandConfiguration(
            commandName: "listener-update", abstract: "Update a load balancer listener.")
        @OptionGroup var global: GlobalOptions
        @Argument(help: "Load balancer id.") var loadBalancer: String
        @Argument(help: "Listener id.") var listener: String
        @Option(name: .long, help: "LoadBalancerListenerRequest JSON file. Required fields include port, backendPort.")
        var file: String
        func request(_ client: any APIProtocol) async throws -> some Encodable {
            try await client.updateLoadBalancerListener(
                path: .init(loadBalancerId: loadBalancer, listenerId: listener), body: .json(requestDocument(file))
            ).ok.body.json
        }
    }

    struct ListenerDelete: APIResultCommand {
        static let configuration = CommandConfiguration(
            commandName: "listener-delete", abstract: "Delete a load balancer listener.")
        @OptionGroup var global: GlobalOptions
        @Argument(help: "Load balancer id.") var loadBalancer: String
        @Argument(help: "Listener id.") var listener: String
        func request(_ client: any APIProtocol) async throws -> some Encodable {
            _ = try await client.deleteLoadBalancerListener(
                path: .init(loadBalancerId: loadBalancer, listenerId: listener)
            ).noContent
            return ["status": "completed", "loadBalancerId": loadBalancer, "listenerId": listener]
        }
    }

    struct Backends: APIResultCommand {
        static let configuration = CommandConfiguration(
            commandName: "backends", abstract: "List load balancer backends.")
        @OptionGroup var global: GlobalOptions
        @Argument(help: "Load balancer id.") var loadBalancer: String
        func request(_ client: any APIProtocol) async throws -> some Encodable {
            try await client.listLoadBalancerBackends(path: .init(loadBalancerId: loadBalancer)).ok.body.json
        }
    }

    struct BackendCreate: APIResultCommand {
        static let configuration = CommandConfiguration(
            commandName: "backend-create", abstract: "Add a load balancer backend.")
        @OptionGroup var global: GlobalOptions
        @Argument(help: "Load balancer id.") var loadBalancer: String
        @Option(
            name: .long,
            help: "CreateLoadBalancerBackendRequest JSON file. Optional fields include vmId, nicIndex, ipAddress.")
        var file: String
        func request(_ client: any APIProtocol) async throws -> some Encodable {
            try await client.createLoadBalancerBackend(
                path: .init(loadBalancerId: loadBalancer), body: .json(requestDocument(file))
            ).ok.body.json
        }
    }

    struct BackendRetire: APIResultCommand {
        static let configuration = CommandConfiguration(
            commandName: "backend-retire",
            abstract: "Remove a checked TCP backend after an observed offline interval.",
            discussion: """
                First stop accepting connections in the application and keep serving established ones.
                Requires VM backends, one shared backend port and a healthy peer. No TCP reset is sent.
                The grace period includes time already observed offline. Timeout stops polling.
                """)
        @OptionGroup var global: GlobalOptions
        @Argument(help: "Load balancer id.") var loadBalancer: String
        @Argument(help: "Backend id.") var backend: String
        @Option(name: .long, help: "Minimum observed offline interval in seconds (1 to 3600).")
        var graceSeconds: Int
        @Option(name: .long, help: "Maximum time to poll in seconds.") var timeout: Double = 120

        func request(_ client: any APIProtocol) async throws -> some Encodable {
            try await retireBackend(
                loadBalancer: loadBalancer, backend: backend, graceSeconds: graceSeconds, timeout: timeout, client: client)
            return ["status": "completed", "loadBalancerId": loadBalancer, "backendId": backend]
        }
    }

    struct BackendDelete: APIResultCommand {
        static let configuration = CommandConfiguration(
            commandName: "backend-delete",
            abstract: "Remove a backend without draining. Existing connections may time out.",
            discussion: "Completion confirms the membership change only. It does not guarantee a TCP reset.")
        @OptionGroup var global: GlobalOptions
        @Argument(help: "Load balancer id.") var loadBalancer: String
        @Argument(help: "Backend id.") var backend: String
        func request(_ client: any APIProtocol) async throws -> some Encodable {
            _ = try await client.deleteLoadBalancerBackend(
                path: .init(loadBalancerId: loadBalancer, backendId: backend)
            ).noContent
            return ["status": "completed", "loadBalancerId": loadBalancer, "backendId": backend]
        }
    }
}
