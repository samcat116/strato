import Foundation
import StratoShared
import Testing

@testable import StratoAgentCore

@Suite("Desired-state network derivations")
struct DesiredStateDerivationsTests {
    private let networkA = UUID(uuidString: "00000000-0000-0000-0000-00000000000a")!
    private let networkB = UUID(uuidString: "00000000-0000-0000-0000-00000000000b")!
    private let group = UUID(uuidString: "00000000-0000-0000-0000-00000000000c")!

    @Test("Sandbox memberships and metadata networks are projected once")
    func membershipsAndMetadata() throws {
        let message = DesiredStateMessage(
            vms: [],
            sandboxes: [
                sandbox(
                    id: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!,
                    network: NetworkSpec(
                        network: "b", networkId: networkB,
                        securityGroupIds: [group], metadataEnabled: true)),
                sandbox(
                    id: UUID(uuidString: "00000000-0000-0000-0000-000000000002")!,
                    network: NetworkSpec(
                        network: "a", networkId: networkA, metadataEnabled: true)),
                sandbox(
                    id: UUID(uuidString: "00000000-0000-0000-0000-000000000003")!,
                    network: NetworkSpec(
                        network: "b-copy", networkId: networkB, metadataEnabled: true)),
            ])

        let result = try DesiredStateDerivations(message: message)

        #expect(result.metadataNetworkIDs == [networkA, networkB])
        #expect(result.portMemberships.count == 3)
        #expect(result.portMemberships[0].securityGroupIds == [group])
        #expect(
            result.portMemberships[0].portName
                == OVNNaming.sandboxPortName(
                    sandboxId: "00000000-0000-0000-0000-000000000001", nicIndex: 0))
    }

    @Test("Only the networks that asked for it get the way to the S3 gateway")
    func privateObjectStorage() throws {
        func spec(_ id: UUID) -> NetworkSpec {
            NetworkSpec(
                network: "n", networkId: id, resolverEnabled: true, resolverAddresses: ["169.254.1.1"])
        }
        var message = DesiredStateMessage(
            vms: [],
            sandboxes: [sandbox(id: UUID(), network: spec(networkA)), sandbox(id: UUID(), network: spec(networkB))])
        #expect(try DesiredStateDerivations(message: message).resolverNetworks?.map(\.objectGateway) == [nil, nil])

        message.privateObjectStorage = DesiredPrivateObjectStorage(
            endpoint: "https://s3.example.com", networkIds: [networkB])
        #expect(
            try DesiredStateDerivations(message: message).resolverNetworks?.map(\.objectGateway)
                == [nil, ObjectGatewayAddress(host: "s3.example.com", port: 443)])
    }

    @Test("A VM about to arrive by live migration has its networks served before it does")
    func arrivingVM() throws {
        let vmId = UUID(uuidString: "00000000-0000-0000-0000-000000000009")!
        let vm = DesiredVMState(
            vmId: vmId, hypervisorType: .qemu,
            spec: VMSpec(
                cpus: 1, memoryBytes: 1 << 30, boot: .disk(firmware: nil),
                networks: [
                    NetworkSpec(
                        network: "a", networkId: networkA, securityGroupIds: [group], metadataEnabled: true)
                ]),
            desiredStatus: .running, generation: 3)
        var message = DesiredStateMessage(vms: [])
        message.migrations.values = [
            .target(
                migrationId: UUID(), directive: .run, peerSPIFFEID: "spiffe://strato.local/agent/a", vm: vm,
                volumes: [])
        ]

        let arriving = try DesiredStateDerivations(message: message)
        #expect(arriving.metadataNetworkIDs == [networkA])
        #expect(arriving.portMemberships.map(\.securityGroupIds) == [[group]])

        // Once it is this host's own, it is listed twice for a moment.
        message.vms.values = [vm]
        #expect(try DesiredStateDerivations(message: message).portMemberships.count == 1)
    }

    @Test("A held sandbox keeps network services until the control plane supersedes them")
    func heldSandboxServices() throws {
        let id = UUID()
        let nic = NetworkSpec(
            network: "held", networkId: networkA, securityGroupIds: [group], metadataEnabled: true,
            resolverEnabled: true, resolverAddresses: ["169.254.1.1"])
        let local = [id.uuidString: VMManifestEntry(sandboxSpec: sandbox(id: id, network: nic).spec)]
        let held = try DesiredStateDerivations(
            message: DesiredStateMessage(vms: [], networksAuthoritative: false), localSandboxes: local)
        #expect(held.resolverNetworks?.map(\.networkId) == [networkA])
        #expect(held.metadataNetworkIDs == [networkA])
        #expect(held.portMemberships.isEmpty)

        var topology = DesiredNetworkState(
            networkId: networkA, name: "held", subnet: "10.0.0.0/24", gateway: nil, routerKey: "site",
            externalAccess: false, resolverEnabled: true, resolverAddresses: ["169.254.1.2"], generation: 2)
        let current = try DesiredStateDerivations(
            message: DesiredStateMessage(vms: [], networks: [topology]), localSandboxes: local)
        #expect(current.resolverNetworks?.first?.addresses == ["169.254.1.2"])
        #expect(current.metadataNetworkIDs.isEmpty)
        topology.resolverEnabled = false
        let disabled = NetworkSpec(network: "held", networkId: networkA, resolverEnabled: false)
        for message in [
            DesiredStateMessage(vms: []),
            DesiredStateMessage(vms: [], networks: [topology]),
            DesiredStateMessage(
                vms: [], sandboxes: [sandbox(id: UUID(), network: disabled)], networksAuthoritative: false),
            DesiredStateMessage(
                vms: [], networksAuthoritative: false,
                tombstones: [.init(kind: .sandbox, workloadId: id, generation: 2)]),
            DesiredStateMessage(vms: [], sandboxes: [sandbox(id: id, network: disabled)], networksAuthoritative: false),
        ] {
            let updated = try DesiredStateDerivations(message: message, localSandboxes: local)
            #expect(updated.resolverNetworks == [])
            #expect(updated.metadataNetworkIDs.isEmpty)
        }
    }

    @Test("An absent resolver opinion stays absent")
    func absentResolverOpinion() throws {
        let message = DesiredStateMessage(
            vms: [],
            sandboxes: [
                sandbox(
                    id: UUID(),
                    network: NetworkSpec(network: "a", networkId: networkA))
            ])

        #expect(try DesiredStateDerivations(message: message).resolverNetworks == nil)
        #expect(try DesiredStateDerivations(message: DesiredStateMessage(vms: [])).resolverNetworks == [])
    }

    @Test("Enabled resolvers are grouped by network and sorted")
    func enabledResolvers() throws {
        let message = DesiredStateMessage(
            vms: [],
            sandboxes: [
                sandbox(
                    id: UUID(),
                    network: NetworkSpec(
                        network: "b", networkId: networkB,
                        dnsServers: ["1.1.1.1"], domainName: "example.test",
                        resolverEnabled: true, resolverAddresses: ["169.254.1.2"])),
                sandbox(
                    id: UUID(),
                    network: NetworkSpec(
                        network: "a", networkId: networkA,
                        resolverEnabled: true, resolverAddresses: ["169.254.1.1"])),
            ])

        let resolvers = try DesiredStateDerivations(message: message).resolverNetworks

        #expect(resolvers?.map(\.networkId) == [networkA, networkB])
        #expect(resolvers?[1].upstreams == ["1.1.1.1"])
        #expect(resolvers?[1].searchDomain == "example.test")
    }

    private func sandbox(id: UUID, network: NetworkSpec) -> DesiredSandboxState {
        DesiredSandboxState(
            sandboxId: id,
            spec: SandboxSpec(
                image: "example.invalid/test:latest", cpus: 1,
                memoryBytes: 128 * 1024 * 1024, network: network),
            desiredStatus: .running,
            generation: 1)
    }
}
