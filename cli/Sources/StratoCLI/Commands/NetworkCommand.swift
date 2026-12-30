import ArgumentParser
import Foundation
import StratoAPIClient
import StratoCLICore

private let privateObjectStorageHelp: ArgumentHelp = """
    Let guests reach the site's S3 gateway through their host, also without external access. Needs the \
    built-in resolver. Off by default.
    """

struct NetworkCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "network",
        abstract: "Manage logical networks.",
        subcommands: [
            List.self, Get.self, Create.self, Update.self, Announcement.self, Delete.self, Acl.self, AclCreate.self,
            AclDelete.self, AclRuleCreate.self, AclRuleDelete.self, LabelsCommand<NetworkMetadataTarget>.self,
        ],
        defaultSubcommand: List.self
    )

    struct List: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "List networks.")

        @OptionGroup var global: GlobalOptions
        @OptionGroup var filters: MetadataFilterOptions
        @OptionGroup var paging: ListOptions
        @Option(name: .long, help: "Filter by project id.", transform: listFilterID) var project: String?

        func run() async throws {
            try await runHandlingCLIErrors {
                let environment = try CLIEnvironment.resolve(global)
                let client = environment.makeClient()
                let networks = try await paging.collect(id: { $0.id }) { limit, offset in
                    let page = try await client.listNetworks(
                        query: .init(filter: filters.query, projectId: project, limit: limit, offset: offset)
                    ).ok.body.json
                    return (page.items, page.total, page.offset)
                }
                try printResult(networks, format: global.output) {
                    var table = TextTable(
                        headers: ["id", "name", "ipv6 subnet", "ipv4 subnet", "ipv4 gateway", "dhcp", "attached"])
                    for network in networks {
                        table.addRow([
                            network.id ?? "", network.name, network.subnet6 ?? "",
                            network.subnet ?? "", network.gateway ?? "",
                            network.dhcpEnabled ? "yes" : "no",
                            String(network.attachedInterfaceCount),
                        ])
                    }
                    return table
                }
            }
        }
    }

    struct Get: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Show one network.")

        @OptionGroup var global: GlobalOptions

        @Argument(help: "Network id.")
        var id: String

        func run() async throws {
            try await runHandlingCLIErrors {
                let environment = try CLIEnvironment.resolve(global)
                let network = try await environment.makeClient()
                    .getNetwork(path: .init(networkId: id)).ok.body.json
                try printResult(network, format: global.output) {
                    var table = TextTable(headers: ["field", "value"])
                    table.addRow(["id", network.id ?? ""])
                    table.addRow(["name", network.name])
                    table.addRow(["ipv6 subnet", network.subnet6 ?? ""])
                    table.addRow(["ipv6 gateway", network.gateway6 ?? ""])
                    table.addRow(["ipv4 subnet", network.subnet ?? ""])
                    table.addRow(["ipv4 gateway", network.gateway ?? ""])
                    table.addRow(["dhcp", network.dhcpEnabled ? "enabled" : "disabled"])
                    table.addRow(["lease time (s)", network.leaseTime.map(String.init) ?? "default"])
                    table.addRow(["external access", network.externalAccess ? "enabled" : "disabled"])
                    table.addRow(["metadata service", network.metadataEnabled ? "enabled" : "disabled"])
                    table.addRow(["dns resolver", network.resolverEnabled ? "enabled" : "disabled"])
                    table.addRow(
                        [
                            network.resolverEnabled ? "upstream forwarders" : "dns servers",
                            network.dnsServers.joined(separator: ", "),
                        ])
                    table.addRow([
                        "private object storage", network.privateObjectStorage ? "enabled" : "disabled",
                    ])
                    if let warning = network.privateObjectStorageWarning {
                        table.addRow(["object storage", warning])
                    }
                    table.addRow(["domain name", network.domainName ?? ""])
                    table.addRow(["primary dns zone", network.primaryDnsZoneId ?? ""])
                    // Only rendered when there is one: an empty row here would
                    // read as "checked, and fine", which is not what an absent
                    // warning means for a network with no zones at all.
                    if let warning = network.zoneResolutionWarning {
                        table.addRow(["zone resolution", warning])
                    }
                    let uplinkAddresses = [network.uplinkAddress, network.uplinkAddress6].compactMap { $0 }
                    if !uplinkAddresses.isEmpty {
                        table.addRow(["uplink address", uplinkAddresses.joined(separator: ", ")])
                    }
                    if let mode = network.nat64 {
                        table.addRow(["NAT64", mode.rawValue])
                        if mode == .off {
                            table.addRow(["IPv4 access", "Guests cannot reach IPv4-only destinations."])
                        } else if !network.resolverEnabled {
                            table.addRow(["DNS64", "Resolver disabled. Strato supplies no NAT64 addresses."])
                        }
                    }
                    if let warning = network.uplinkWarning {
                        table.addRow(["uplink", warning])
                    }
                    if network.announcement != nil {
                        table.addRow(["announced outside", "yes"])
                    }
                    table.addRow(["attached NICs", String(network.attachedInterfaceCount)])
                    table.addRow(["labels", formatMetadata(network.labels?.additionalProperties)])
                    table.addRow(["annotations", formatMetadata(network.annotations?.additionalProperties)])
                    table.addRow(["created", formatDate(network.createdAt)])
                    return table
                }
            }
        }
    }

    struct ConnectivityOptions: ParsableArguments {
        @Flag(
            name: .long, inversion: .prefixedNo,
            help: "Enable IPv6. New networks have it unless you pass --no-ipv6.")
        var ipv6: Bool?

        @Option(name: .long, help: "IPv6 /64 subnet. Without it, a new network gets a generated private (ULA) one.")
        var subnet6: String?

        @Option(name: .long, help: "IPv6 gateway. On creation, requires --subnet6.")
        var gateway6: String?

        @Option(name: .long, help: "DHCP lease duration in seconds.")
        var leaseTime: Int?

        @Flag(name: .long, inversion: .prefixedNo, help: "Allow guests to reach destinations through the site uplink.")
        var externalAccess: Bool?

        func validate() throws {
            if ipv6 == false && (subnet6 != nil || gateway6 != nil) {
                throw ValidationError("--no-ipv6 cannot be combined with --subnet6 or --gateway6.")
            }
            if let leaseTime, leaseTime <= 0 {
                throw ValidationError("--lease-time must be positive.")
            }
        }
    }

    struct Create: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Create a network.",
            discussion: """
                A network has IPv6, and IPv4 only when you pass --subnet. Without IPv4, guests need site \
                NAT64 and the built-in resolver to reach IPv4-only destinations by name.
                """)

        @OptionGroup var global: GlobalOptions
        @OptionGroup var metadataOptions: NewMetadataOptions
        @OptionGroup var connectivity: ConnectivityOptions

        @Argument(help: "Network name.")
        var name: String

        @Option(name: .long, help: "IPv4 subnet in CIDR form, e.g. 10.1.0.0/24. Without it, the network has no IPv4.")
        var subnet: String?

        @Option(name: .long, help: "IPv4 gateway (defaults to the subnet's first host). Requires --subnet.")
        var gateway: String?

        @Option(name: .long, help: "Project id (defaults to the context's project).")
        var project: String?

        @Option(name: .long, help: "Site id where the network is placed.")
        var site: String

        @Flag(name: .long, inversion: .prefixedNo, help: "Program OVN's DHCP responder for guests.")
        var dhcp = true

        @Option(
            name: .customLong("dns-server"), parsing: .singleValue,
            help: """
                With --resolver (the default), an upstream the built-in resolver forwards to; \
                without it, a resolver advertised to guests over DHCP. Repeat for several.
                """)
        var dnsServers: [String] = []

        @Option(
            name: .long,
            help: "Search domain advertised over DHCP (the domain_name option), e.g. corp.example.com.")
        var domainName: String?

        @Flag(
            name: .long, inversion: .prefixedNo,
            help: "Publish the link-local instance metadata service to guests. Enabled by default.")
        var metadata: Bool?

        @Flag(
            name: .long, inversion: .prefixedNo,
            help: """
                Give guests a built-in DNS resolver at a link-local address of the network's \
                own, serving this network's zones in full — including the CNAME, TXT and SRV \
                records the datapath cannot express — and forwarding the rest through the \
                hypervisor's own egress. Enabled by default; --no-resolver hands guests the \
                --dns-server list directly instead.
                """)
        var resolver: Bool?

        @Flag(name: .long, inversion: .prefixedNo, help: privateObjectStorageHelp)
        var privateObjectStorage: Bool?

        func validate() throws {
            if connectivity.gateway6 != nil && connectivity.subnet6 == nil {
                throw ValidationError("--gateway6 requires --subnet6 when creating a network.")
            }
            if gateway != nil && subnet == nil {
                throw ValidationError("--gateway requires --subnet when creating a network.")
            }
            if connectivity.ipv6 == false && subnet == nil {
                throw ValidationError("--no-ipv6 requires --subnet, because a network needs IPv6 or IPv4.")
            }
        }

        func run() async throws {
            try await runHandlingCLIErrors {
                let env = try CLIEnvironment.resolve(global)
                let network = try await env.makeClient().createNetwork(
                    body: .json(
                        .init(
                            name: name, subnet: subnet, gateway: gateway,
                            subnet6: connectivity.subnet6, gateway6: connectivity.gateway6,
                            ipv6Enabled: connectivity.ipv6,
                            projectId: try resolveProject(project, environment: env), dhcpEnabled: dhcp,
                            dnsServers: dnsServers.isEmpty ? nil : dnsServers, domainName: domainName,
                            leaseTime: connectivity.leaseTime, externalAccess: connectivity.externalAccess,
                            metadataEnabled: metadata, resolverEnabled: resolver,
                            privateObjectStorage: privateObjectStorage, siteId: site,
                            labels: try metadataOptions.labels, annotations: try metadataOptions.annotations))
                ).ok.body.json
                switch global.output {
                case .table:
                    print("Network '\(network.name)' created (\(network.id ?? "")).")
                case .json:
                    print(try renderJSON(network))
                }
            }
        }
    }

    struct Update: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Update a network's name, addressing, guest services, DNS or external access.")

        @OptionGroup var global: GlobalOptions
        @OptionGroup var connectivity: ConnectivityOptions

        @Argument(help: "Network id.")
        var id: String

        @Option(name: .long, help: "New network name.")
        var name: String?

        @Option(name: .long, help: "New IPv4 subnet in CIDR notation. Adds IPv4 to a network without it.")
        var subnet: String?

        @Option(name: .long, help: "New IPv4 gateway.")
        var gateway: String?

        @Flag(name: .long, inversion: .prefixedNo, help: "Program OVN's DHCP responder for guests.")
        var dhcp: Bool?

        @Flag(name: .long, help: "Remove all DNS servers.")
        var clearDnsServers = false

        @Option(
            name: .customLong("dns-server"), parsing: .singleValue,
            help: """
                Replace the network's resolvers — upstream forwarders when --resolver is on. \
                Repeat for several.
                """)
        var dnsServers: [String] = []

        @Option(name: .long, help: "Search domain advertised over DHCP. Pass an empty string to clear it.")
        var domainName: String?

        @Option(
            name: .long,
            help: "Zone id VMs on this network register into. Must already be attached to the network.")
        var primaryDnsZone: String?

        @Flag(name: .long, help: "Unset the network's primary DNS zone.")
        var clearPrimaryDnsZone = false

        @Option(name: .long, help: "Apply the update only if this zone id is still primary.")
        var expectedPrimaryDnsZone: String?

        @Flag(
            name: .long, inversion: .prefixedNo,
            help: "Publish the link-local instance metadata service to guests.")
        var metadata: Bool?

        @Flag(
            name: .long, inversion: .prefixedNo,
            help: "Give guests a built-in DNS resolver at a link-local address of the network's own.")
        var resolver: Bool?

        @Flag(name: .long, inversion: .prefixedNo, help: privateObjectStorageHelp)
        var privateObjectStorage: Bool?

        func validate() throws {
            if clearDnsServers && !dnsServers.isEmpty {
                throw ValidationError("--clear-dns-servers cannot be combined with --dns-server.")
            }
            if clearPrimaryDnsZone && primaryDnsZone != nil {
                throw ValidationError("--clear-primary-dns-zone cannot be combined with --primary-dns-zone.")
            }
        }

        func run() async throws {
            try await runHandlingCLIErrors {
                let environment = try CLIEnvironment.resolve(global)
                let network = try await environment.makeClient().updateNetwork(
                    path: .init(networkId: id),
                    body: .json(
                        .init(
                            name: name, subnet: subnet, gateway: gateway,
                            subnet6: connectivity.subnet6, gateway6: connectivity.gateway6,
                            ipv6Enabled: connectivity.ipv6, dhcpEnabled: dhcp,
                            dnsServers: clearDnsServers || !dnsServers.isEmpty ? dnsServers : nil,
                            domainName: domainName, leaseTime: connectivity.leaseTime,
                            externalAccess: connectivity.externalAccess,
                            metadataEnabled: metadata,
                            resolverEnabled: resolver,
                            privateObjectStorage: privateObjectStorage,
                            primaryDnsZoneId: primaryDnsZone,
                            clearPrimaryDnsZone: clearPrimaryDnsZone ? true : nil,
                            expectedPrimaryDnsZoneId: expectedPrimaryDnsZone))
                ).ok.body.json
                switch global.output {
                case .table:
                    print("Network '\(network.name)' updated.")
                case .json:
                    print(try renderJSON(network))
                }
            }
        }
    }

    struct Announcement: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "announcement",
            abstract: "Choose whether outside clients can reach a network's VMs at their private addresses.",
            discussion: """
                A site of type BGP can announce the network's private subnets to its upstream routers. \
                This needs the network:announce permission.
                """,
            subcommands: [Enable.self, Disable.self]
        )

        struct Enable: AsyncParsableCommand {
            static let configuration = CommandConfiguration(abstract: "Announce a network's private subnets.")

            @OptionGroup var global: GlobalOptions

            @Argument(help: "Network id.")
            var id: String

            func run() async throws {
                try await Announcement.set(.routes, network: id, global: global)
            }
        }

        struct Disable: AsyncParsableCommand {
            static let configuration = CommandConfiguration(abstract: "Stop announcing a network's private subnets.")

            @OptionGroup var global: GlobalOptions

            @Argument(help: "Network id.")
            var id: String

            func run() async throws {
                try await Announcement.set(nil, network: id, global: global)
            }
        }

        fileprivate static func set(
            _ type: Components.Schemas.NetworkAnnouncementType?, network id: String, global: GlobalOptions
        ) async throws {
            try await runHandlingCLIErrors {
                let environment = try CLIEnvironment.resolve(global)
                let network = try await environment.makeClient().setNetworkAnnouncement(
                    path: .init(networkId: id), body: .json(.init(_type: type))
                ).ok.body.json
                switch global.output {
                case .table:
                    print("Network '\(network.name)' is \(type == nil ? "no longer" : "now") announced outside.")
                case .json:
                    print(try renderJSON(network))
                }
            }
        }
    }

    struct Delete: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Delete a network.")

        @OptionGroup var global: GlobalOptions

        @Argument(help: "Network id.")
        var id: String

        func run() async throws {
            try await runHandlingCLIErrors {
                let environment = try CLIEnvironment.resolve(global)
                _ = try await environment.makeClient().deleteNetwork(path: .init(networkId: id)).noContent
                try printAcknowledgment("Network \(id) deleted.", ids: ["id": id], format: global.output)
            }
        }
    }
}
