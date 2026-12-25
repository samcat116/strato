import Testing
import Foundation
@testable import StratoShared

@Suite("Reconciliation Protocol Tests")
struct ReconciliationProtocolTests {

    private func makeDesiredState() -> DesiredStateMessage {
        DesiredStateMessage(
            syncId: "sync-1",
            vms: [
                DesiredVMState(
                    vmId: UUID(),
                    hypervisorType: .qemu,
                    spec: VMSpec(cpus: 2, memoryBytes: 2 << 30, boot: .disk(firmware: nil)),
                    desiredStatus: .running,
                    generation: 7,
                    imageInfo: ImageInfo(
                        imageId: UUID(),
                        projectId: UUID(),
                        architecture: .x86_64,
                        artifacts: [
                            ArtifactInfo(
                                kind: .diskImage, filename: "debian.qcow2",
                                checksum: String(repeating: "a", count: 64), size: 1024,
                                downloadURL: "https://example.test/dl?artifact=disk-image")
                        ]
                    )
                )
            ]
        )
    }

    @Test("DesiredStateMessage round-trips through the envelope")
    func desiredStateRoundTrip() throws {
        let message = makeDesiredState()
        let envelope = try MessageEnvelope(message: message)
        #expect(envelope.type == .desiredState)

        let decoded = try envelope.decode(as: DesiredStateMessage.self)
        #expect(decoded._jsonSyncId == message._jsonSyncId)
        #expect(decoded._jsonVms.count == 1)
        #expect(decoded._jsonVms[0]._jsonVmId == message._jsonVms[0]._jsonVmId)
        #expect(decoded._jsonVms[0]._jsonDesiredStatus == .running)
        #expect(decoded._jsonVms[0]._jsonGeneration == 7)
        #expect(decoded._jsonVms[0]._jsonImageInfo?.artifact(ofKind: .diskImage)?._jsonFilename == "debian.qcow2")
    }

    @Test("A clone source carries the source VM serialization lane")
    func cloneSourceVMLaneRoundTrip() throws {
        let sourceVolumeId = UUID()
        let sourceVMId = UUID()
        let source = DesiredVolumeSource.clone(
            from: sourceVolumeId, sourceVMId: sourceVMId, format: "qcow2")
        let decoded = try throughProtobuf(source)

        #expect(decoded._jsonKind == DesiredVolumeSource.clone)
        #expect(decoded._jsonSourceVolumeId == sourceVolumeId)
        #expect(decoded._jsonSourceVMId == sourceVMId)
        #expect(decoded._jsonSourceFormat == "qcow2")
    }

    @Test("DesiredStateMessage carries networks through the envelope")
    func desiredStateNetworksRoundTrip() throws {
        let networkId = UUID()
        let projectKey = "project-\(UUID().uuidString)"
        let message = DesiredStateMessage(
            syncId: "sync-net",
            vms: [],
            networks: [
                DesiredNetworkState(
                    networkId: networkId,
                    name: "default",
                    subnet: "192.168.1.0/24",
                    gateway: "192.168.1.1",
                    subnet6: "fd12:3456:789a::/64",
                    gateway6: "fd12:3456:789a::1",
                    routerKey: projectKey,
                    externalAccess: true,
                    dhcpEnabled: true,
                    dnsServers: ["1.1.1.1", "fd00::53"],
                    domainName: "corp.example.com",
                    leaseTime: 7200,
                    metadataEnabled: true,
                    generation: 4
                ),
                DesiredNetworkState(
                    networkId: UUID(),
                    name: "isolated",
                    subnet: "10.0.5.0/24",
                    gateway: nil,
                    routerKey: projectKey,
                    externalAccess: false,
                    generation: 1
                ),
            ]
        )
        let envelope = try MessageEnvelope(message: message)
        let decoded = try envelope.decode(as: DesiredStateMessage.self)

        #expect(decoded._jsonNetworks.count == 2)
        #expect(decoded._jsonNetworks[0]._jsonNetworkId == networkId)
        #expect(decoded._jsonNetworks[0]._jsonSubnet == "192.168.1.0/24")
        #expect(decoded._jsonNetworks[0]._jsonGateway == "192.168.1.1")
        #expect(decoded._jsonNetworks[0]._jsonRouterKey == projectKey)
        #expect(decoded._jsonNetworks[0]._jsonExternalAccess)
        #expect(decoded._jsonNetworks[0]._jsonGeneration == 4)
        #expect(decoded._jsonNetworks[0]._jsonSubnet6 == "fd12:3456:789a::/64")
        #expect(decoded._jsonNetworks[0]._jsonGateway6 == "fd12:3456:789a::1")
        #expect(decoded._jsonNetworks[0]._jsonDhcpEnabled == true)
        #expect(decoded._jsonNetworks[0]._jsonDnsServers == ["1.1.1.1", "fd00::53"])
        #expect(decoded._jsonNetworks[0]._jsonDomainName == "corp.example.com")
        #expect(decoded._jsonNetworks[0]._jsonLeaseTime == 7200)
        #expect(decoded._jsonNetworks[0]._jsonMetadataEnabled == true)
        // Same router key: both networks share one per-project logical router.
        #expect(decoded._jsonNetworks[1]._jsonRouterKey == projectKey)
        #expect(decoded._jsonNetworks[1]._jsonGateway == nil)
        #expect(decoded._jsonNetworks[1]._jsonSubnet6 == nil)
        #expect(decoded._jsonNetworks[1]._jsonGateway6 == nil)
        #expect(decoded._jsonNetworks[1]._jsonDhcpEnabled == false)
        #expect(decoded._jsonNetworks[1]._jsonMetadataEnabled == false)
        #expect(!decoded._jsonNetworks[1]._jsonExternalAccess)
    }

    @Test("DesiredNetworkState requires authoritative service fields")
    func desiredNetworkStateRequiresServiceFields() throws {
        let network = DesiredNetworkState(
            networkId: UUID(), name: "default", subnet: "192.168.1.0/24", gateway: "192.168.1.1",
            routerKey: "project-x", externalAccess: true, generation: 1)
        try network.validateProtocol()
        for clear: (inout DesiredNetworkState) -> Void in [
            { $0.clearDhcpEnabled() }, { $0.clearDnsServers() }, { $0.clearMetadataEnabled() },
        ] {
            var missing = network
            clear(&missing)
            #expect(throws: AgentProtocolDecodeError.self) { try missing.validateProtocol() }
        }
    }

    @Test("DesiredStateMessage carries topology authority through the envelope")
    func desiredStateAuthorityRoundTrip() throws {
        let peer = DesiredStateMessage(syncId: "sync-peer", vms: [], networksAuthoritative: false)
        let decodedPeer = try MessageEnvelope(message: peer).decode(as: DesiredStateMessage.self)
        #expect(!decodedPeer._jsonNetworksAuthoritative)

        // Default: an agent that owns its NB (site-less) is authoritative.
        let solo = DesiredStateMessage(syncId: "sync-solo", vms: [])
        let decodedSolo = try MessageEnvelope(message: solo).decode(as: DesiredStateMessage.self)
        #expect(decodedSolo._jsonNetworksAuthoritative)
    }

    @Test("DesiredStateMessage carries the network controller epoch only when set")
    func desiredStateControllerEpochRoundTrip() throws {
        let controller = DesiredStateMessage(
            syncId: "sync-controller", vms: [], networksAuthoritative: true, networkControllerEpoch: 42)
        let decoded = try MessageEnvelope(message: controller).decode(as: DesiredStateMessage.self)
        #expect(decoded.optionalNetworkControllerEpoch == 42)
        let binary = try DesiredStateMessage(serializedBytes: controller.serializedBytes() as [UInt8])
        #expect(binary.optionalNetworkControllerEpoch == 42)

        // Absent, not zero: an agent reads absence as "write unfenced".
        let legacy = DesiredStateMessage(syncId: "sync-legacy", vms: [])
        let decodedLegacy = try MessageEnvelope(message: legacy).decode(as: DesiredStateMessage.self)
        #expect(decodedLegacy.optionalNetworkControllerEpoch == nil)
    }

    @Test("DesiredStateMessage carries the site's uplink settings only when set")
    func desiredStateSiteUplinkRoundTrip() throws {
        let host = SiteUplinkGatewayHost(agentId: UUID(), name: "host-a")
        let settings = DesiredSiteUplink(
            type: .lan, gatewayCIDR: "203.0.113.1/24", addressPools: ["203.0.113.64/26"], gatewayHosts: [host])
        let decoded = try throughEnvelope(DesiredStateMessage(syncId: "s", vms: [], siteUplink: settings))
        #expect(decoded.optionalSiteUplink == settings)
        #expect(decoded.siteUplink.optionalGatewayCidr6 == nil && decoded.siteUplink.optionalAsNumber == nil)

        #expect(decoded.siteUplink.announcedNetworks.values.isEmpty)

        var announcing = settings
        announcing.announcedNetworks.values = [
            SiteUplinkAnnouncedNetwork(
                networkId: UUID(), type: .routes, routeTable: 10001, subnet: "10.20.0.0/24", nextHop: "203.0.113.20",
                subnet6: "fd20::/64", nextHop6: "2001:db8:1::20")
        ]
        #expect(
            try throughEnvelope(DesiredStateMessage(syncId: "s", vms: [], siteUplink: announcing)).optionalSiteUplink
                == announcing)

        // Absent, not empty: the agent then goes by its own configuration.
        #expect(try throughEnvelope(DesiredStateMessage(syncId: "s", vms: [])).optionalSiteUplink == nil)

        for change: (inout DesiredSiteUplink) -> Void in [
            { $0.uplinkType = .unspecified }, { $0.clearGatewayCidr() }, { $0.clearGatewayHosts() },
        ] {
            var malformed = settings
            change(&malformed)
            #expect(throws: AgentProtocolDecodeError.self) {
                try throughEnvelope(DesiredStateMessage(syncId: "s", vms: [], siteUplink: malformed))
            }
        }
    }

    @Test("A host's part in the site's Ceph cluster survives the envelope, in both directions")
    func cephClusterRoundTrip() throws {
        let desired = DesiredCephCluster(
            clusterId: UUID(), fsid: UUID(), generation: 3, orchestratorKey: "ssh-ed25519 AAAA",
            controller: DesiredCephController(containerImage: "ceph:v20", needsBootstrap: true))
        let decoded = try throughEnvelope(DesiredStateMessage(syncId: "s", vms: [], cephCluster: desired))
        #expect(decoded.optionalCephCluster == desired)
        #expect(decoded.cephCluster.controller.optionalClusterNetwork == nil)
        #expect(try throughEnvelope(DesiredStateMessage(syncId: "s", vms: [])).optionalCephCluster == nil)

        // An agent must not guess whether it is to create a cluster.
        for change: (inout DesiredCephCluster) -> Void in [
            { $0.clearFsid() }, { $0.fsid = "../etc" }, { $0.controller.clearNeedsBootstrap() },
        ] {
            var malformed = desired
            change(&malformed)
            #expect(throws: AgentProtocolDecodeError.self) {
                try throughEnvelope(DesiredStateMessage(syncId: "s", vms: [], cephCluster: malformed))
            }
        }

        var report = ObservedStateReport(agentId: UUID().uuidString, vms: [], resources: Fixtures.resources)
        report.cephCluster = ObservedCephCluster(
            clusterId: desired.clusterID, observedGeneration: 3, hostname: "node-1",
            controller: ObservedCephController(
                fsid: desired.fsid, orchestratorKey: "ssh-ed25519 AAAA", monEndpoints: ["v2:10.0.0.1:3300"]))
        let observed = try MessageEnvelope(message: report).decode(as: ObservedStateReport.self)
        #expect(observed.optionalCephCluster == report.cephCluster)
        #expect(observed.cephCluster.controller.optionalStatus == nil)
    }

    @Test("The current desired schema requires every authoritative collection")
    func desiredStateRequiresCurrentCollections() throws {
        for clear: (inout DesiredStateMessage) -> Void in [
            { $0.clearSandboxes() }, { $0.clearNetworks() }, { $0.clearNetworksAuthoritative() },
            { $0.clearTombstones() }, { $0.clearVolumes() }, { $0.clearSnapshots() },
        ] {
            var malformed = DesiredStateMessage(syncId: "s", vms: [])
            clear(&malformed)
            #expect(throws: AgentProtocolDecodeError.self) { try throughEnvelope(malformed) }
        }
    }

    @Test("ObservedStateReport round-trips through the envelope")
    func observedStateRoundTrip() throws {
        let message = ObservedStateReport(
            agentId: "agent-1",
            vms: [
                ObservedVMState(
                    vmId: UUID(),
                    status: .running,
                    observedGeneration: 7,
                    convergencePhase: nil,
                    lastError: nil
                ),
                ObservedVMState(
                    vmId: UUID(),
                    status: .unknown,
                    observedGeneration: 0,
                    convergencePhase: "downloading image",
                    lastError: "previous attempt: disk full",
                    failedGeneration: 3,
                    failureClassification: .blocked
                ),
            ],
            resources: AgentResources(
                totalCPU: 8, availableCPU: 4,
                totalMemory: 16, availableMemory: 8,
                totalDisk: 100, availableDisk: 50
            )
        )
        let envelope = try MessageEnvelope(message: message)
        #expect(envelope.type == .observedState)

        let decoded = try envelope.decode(as: ObservedStateReport.self)
        #expect(decoded._jsonAgentId == "agent-1")
        #expect(decoded._jsonVms.count == 2)
        #expect(decoded._jsonVms[0]._jsonObservedGeneration == 7)
        #expect(decoded._jsonVms[1]._jsonConvergencePhase == "downloading image")
        #expect(decoded._jsonVms[1]._jsonLastError == "previous attempt: disk full")
        #expect(decoded._jsonVms[1]._jsonFailedGeneration == 3)
        #expect(decoded._jsonVms[1]._jsonFailureClassification == .blocked)
        #expect(decoded._jsonVms[0]._jsonFailureClassification == nil)
        // No qga probe: guestInfo stays nil rather than a fabricated empty.
        #expect(decoded._jsonVms[0]._jsonGuestInfo == nil)
    }

    @Test("Network fabric observations round-trip and preserve nil as no opinion")
    func observedNetworkFabricRoundTrip() throws {
        let networkID = UUID()
        let groupID = UUID()
        let interfaceID = UUID()
        let message = ObservedStateReport(
            agentId: "agent-1",
            vms: [],
            resources: Fixtures.resources,
            networks: [
                ObservedNetworkState(
                    id: networkID, observedGeneration: 6, status: .error,
                    lastError: "OVSDB unavailable", failedGeneration: 7,
                    failureClassification: .transient)
            ],
            securityGroups: [
                ObservedSecurityGroupState(
                    id: groupID, observedGeneration: 4, status: .active)
            ],
            portMemberships: [
                ObservedPortMembershipState(
                    interfaceId: interfaceID, portName: "vm-a-net0",
                    securityGroupIds: [groupID], status: .error,
                    lastError: "drop group missing", failureClassification: .blocked)
            ])

        let decoded = try MessageEnvelope(message: message).decode(as: ObservedStateReport.self)
        #expect(decoded._jsonNetworks?.first?._jsonId == networkID)
        #expect(decoded._jsonNetworks?.first?._jsonFailedGeneration == 7)
        #expect(decoded._jsonNetworks?.first?._jsonFailureClassification == .transient)
        #expect(decoded._jsonSecurityGroups?.first?._jsonStatus == .active)
        #expect(decoded._jsonPortMemberships?.first?._jsonInterfaceId == interfaceID)
        #expect(decoded._jsonPortMemberships?.first?._jsonFailureClassification == .blocked)

        let noOpinion = ObservedStateReport(
            agentId: "agent-2", vms: [], resources: Fixtures.resources)
        let decodedNoOpinion = try MessageEnvelope(message: noOpinion)
            .decode(as: ObservedStateReport.self)
        #expect(decodedNoOpinion._jsonNetworks == nil)
        #expect(decodedNoOpinion._jsonSecurityGroups == nil)
        #expect(decodedNoOpinion._jsonPortMemberships == nil)
    }

    @Test("The current observed schema requires sandbox and unrecognized inventories")
    func observedStateRequiresCurrentCollections() throws {
        for clear: (inout ObservedStateReport) -> Void in [
            { $0.clearSandboxes() }, { $0.clearUnrecognized() },
        ] {
            var malformed = ObservedStateReport(agentId: "agent-1", vms: [], resources: Fixtures.resources)
            clear(&malformed)
            #expect(throws: AgentProtocolDecodeError.self) { try throughEnvelope(malformed) }
        }
    }

    @Test("ObservedVMState carries qga guestInfo through the envelope (issue #563)")
    func observedStateGuestInfoRoundTrip() throws {
        let vmId = UUID()
        let message = ObservedStateReport(
            agentId: "agent-1",
            vms: [
                ObservedVMState(
                    vmId: vmId,
                    status: .running,
                    observedGeneration: 4,
                    guestInfo: GuestInfo(
                        qgaAvailable: true,
                        hostname: "web-01",
                        interfaces: [
                            GuestNetworkInterface(
                                name: "enp0s3",
                                hardwareAddress: "52:54:00:12:34:56",
                                addresses: [
                                    GuestIPAddress(family: .ipv4, address: "10.0.0.5", prefixLength: 24),
                                    GuestIPAddress(
                                        family: .ipv6, address: "fe80::5054:ff:fe12:3456", prefixLength: 64),
                                ]
                            ),
                            GuestNetworkInterface(name: "lo", hardwareAddress: nil, addresses: []),
                        ]
                    )
                )
            ],
            resources: AgentResources(
                totalCPU: 8, availableCPU: 4,
                totalMemory: 16, availableMemory: 8,
                totalDisk: 100, availableDisk: 50
            )
        )
        let decoded = try MessageEnvelope(message: message).decode(as: ObservedStateReport.self)
        let guest = try #require(decoded._jsonVms.first?._jsonGuestInfo)
        #expect(guest._jsonQgaAvailable)
        #expect(guest._jsonHostname == "web-01")
        #expect(guest._jsonInterfaces.count == 2)
        let eth = try #require(guest._jsonInterfaces.first { $0._jsonName == "enp0s3" })
        #expect(eth._jsonHardwareAddress == "52:54:00:12:34:56")
        #expect(eth._jsonAddresses.count == 2)
        #expect(eth._jsonAddresses[0]._jsonFamily == .ipv4)
        #expect(eth._jsonAddresses[0]._jsonAddress == "10.0.0.5")
        #expect(eth._jsonAddresses[0]._jsonPrefixLength == 24)
        #expect(eth._jsonAddresses[1]._jsonFamily == .ipv6)
        // The MAC-less loopback interface survives the round trip.
        let lo = try #require(guest._jsonInterfaces.first { $0._jsonName == "lo" })
        #expect(lo._jsonHardwareAddress == nil)
        #expect(lo._jsonAddresses.isEmpty)
    }

    @Test("ObservedVMState carries balloon memoryStats through the envelope (issue #567)")
    func observedStateMemoryStatsRoundTrip() throws {
        let message = ObservedStateReport(
            agentId: "agent-1",
            vms: [
                ObservedVMState(
                    vmId: UUID(),
                    status: .running,
                    observedGeneration: 4,
                    memoryStats: VMMemoryStats(
                        totalBytes: 8_254_390_272,
                        availableBytes: 6_442_450_944
                    )
                ),
                // A guest without the virtio_balloon driver reports nothing:
                // nil survives, never a fabricated zero.
                ObservedVMState(vmId: UUID(), status: .running, observedGeneration: 4),
            ],
            resources: AgentResources(
                totalCPU: 8, availableCPU: 4,
                totalMemory: 16, availableMemory: 8,
                totalDisk: 100, availableDisk: 50
            )
        )
        let decoded = try MessageEnvelope(message: message).decode(as: ObservedStateReport.self)
        let stats = try #require(decoded._jsonVms.first?._jsonMemoryStats)
        #expect(stats._jsonTotalBytes == 8_254_390_272)
        #expect(stats._jsonAvailableBytes == 6_442_450_944)
        #expect(decoded._jsonVms[1]._jsonMemoryStats == nil)
    }

    @Test("Observed workload resource telemetry preserves zero and unavailable signals")
    func observedStateResourceTelemetryRoundTrip() throws {
        let resourceTelemetry = WorkloadResourceTelemetry(
            sampledAt: Date(timeIntervalSince1970: 1_000),
            health: .healthy,
            cgroupV2: .available,
            memoryCurrentBytes: .available(0),
            memoryEvents: WorkloadMemoryEventsTelemetry(
                availability: .available, low: 0, high: 0, max: 0,
                oom: 0, oomKill: 0, oomGroupKill: 0),
            memoryPressure: .unavailable,
            cpuPressure: .unavailable,
            ioPressure: .unavailable,
            cpuUsageMicroseconds: .available(0),
            cpuThrottledMicroseconds: .available(0),
            cpuThrottledPeriodsTotal: .available(0),
            guestStealMicroseconds: .unavailable)
        let original = ObservedVMState(
            vmId: UUID(), status: .running, observedGeneration: 1,
            resourceTelemetry: resourceTelemetry)
        let decoded = try throughProtobuf(original)

        #expect(decoded._jsonResourceTelemetry == resourceTelemetry)
        #expect(decoded._jsonResourceTelemetry?._jsonMemoryCurrentBytes._jsonValue == 0)
        #expect(decoded._jsonResourceTelemetry?._jsonGuestStealMicroseconds._jsonAvailability == .unavailable)

        let absent = try throughProtobuf(
            ObservedVMState(
                vmId: UUID(), status: .running, observedGeneration: 2, appliedNetworkInterfaceIds: []))
        #expect(absent._jsonResourceTelemetry == nil)
        #expect(absent._jsonGuestInfo == nil)
        #expect(absent._jsonMemoryStats == nil)
        #expect(absent._jsonAppliedNetworkInterfaceIds == [])
    }

    @Test("ObservedVMState carries applied interface ids and preserves an authoritative empty list")
    func observedStateAppliedInterfaceIDsRoundTrip() throws {
        let first = UUID()
        let withNIC = try throughProtobuf(
            ObservedVMState(
                vmId: UUID(), status: .running, observedGeneration: 8,
                appliedNetworkInterfaceIds: [first]))
        #expect(withNIC._jsonAppliedNetworkInterfaceIds == [first])

        let networkless = try throughProtobuf(
            ObservedVMState(
                vmId: UUID(), status: .shutdown, observedGeneration: 9,
                appliedNetworkInterfaceIds: []))
        #expect(networkless._jsonAppliedNetworkInterfaceIds == [])

        let unknown = try throughProtobuf(
            ObservedVMState(vmId: UUID(), status: .unknown, observedGeneration: 0))
        #expect(unknown._jsonAppliedNetworkInterfaceIds == nil)
    }

    @Test("DesiredVMStatus decoding is strict: unknown values fail the sync")
    func desiredStatusStrictDecoding() throws {
        let decoder = WireProtocol.makeDecoder()
        // Misinterpreting a desired status could stop or delete a running VM,
        // so — unlike VMStatus — there is deliberately no tolerant fallback.
        #expect(throws: (any Error).self) {
            _ = try decoder.decode(DesiredVMStatus.self, from: Data("\"Hibernated\"".utf8))
        }
    }

    @Test("Desired status satisfaction mapping")
    func desiredStatusSatisfaction() {
        #expect(DesiredVMStatus.running.isSatisfied(by: .running))
        #expect(!DesiredVMStatus.running.isSatisfied(by: .paused))
        #expect(DesiredVMStatus.paused.isSatisfied(by: .paused))
        // A defined-but-never-booted VM satisfies "shutdown" — same resting state.
        #expect(DesiredVMStatus.shutdown.isSatisfied(by: .created))
        #expect(DesiredVMStatus.shutdown.isSatisfied(by: .shutdown))
        #expect(!DesiredVMStatus.shutdown.isSatisfied(by: .running))
        // Absence is confirmed by omission from the observed set, never by a status.
        for status in VMStatus.knownCases {
            #expect(!DesiredVMStatus.absent.isSatisfied(by: status))
        }
    }

    @Test("DesiredStateMessage carries DNS zones through the envelope")
    func desiredDNSZonesRoundTrip() throws {
        let zoneID = UUID()
        let networkID = UUID()
        let message = DesiredStateMessage(
            vms: [],
            dnsZones: [
                DesiredDNSZone(
                    zoneId: zoneID,
                    zoneName: "acme.internal",
                    networkIds: [networkID],
                    records: [
                        DesiredDNSRecord(
                            name: "web.acme.internal", type: "A", values: ["10.0.0.5", "10.0.0.6"]),
                        DesiredDNSRecord(
                            name: "5.0.0.10.in-addr.arpa", type: "PTR", values: ["web.acme.internal"]),
                    ],
                    recordsHash: "abc123")
            ])
        let decoded = try MessageEnvelope(message: message).decode(as: DesiredStateMessage.self)
        let zone = try #require(decoded._jsonDnsZones?.first)
        #expect(zone._jsonZoneId == zoneID)
        #expect(zone._jsonZoneName == "acme.internal")
        #expect(zone._jsonNetworkIds == [networkID])
        #expect(zone._jsonRecordsHash == "abc123")
        #expect(zone._jsonRecords.count == 2)
        #expect(zone._jsonRecords[0]._jsonValues == ["10.0.0.5", "10.0.0.6"])
    }

    @Test("A non-authoritative sync without DNS zones decodes to nil")
    func desiredDNSZonesSemanticAbsence() throws {
        // Nil is what makes the agent leave every managed DNS row alone; `[]`
        // would have it sweep the site's rows.
        let decoded = try throughEnvelope(
            DesiredStateMessage(syncId: "s", vms: [], networksAuthoritative: false))
        #expect(decoded._jsonDnsZones == nil)

        let empty = DesiredStateMessage(vms: [], dnsZones: [])
        let decodedEmpty = try MessageEnvelope(message: empty).decode(as: DesiredStateMessage.self)
        #expect(decodedEmpty._jsonDnsZones?.isEmpty == true)
    }

    @Test("An unknown record type decodes rather than failing the whole sync")
    func desiredDNSRecordUnknownType() throws {
        // Types travel as strings precisely so a newer control plane's
        // vocabulary reaches an older agent as an entry it can skip.
        let record = DesiredDNSRecord(
            name: "acme.internal", type: "CAA", values: [#"0 issue "letsencrypt.org""#], ttl: 300)
        #expect(try throughProtobuf(record)._jsonType == "CAA")
    }

    // MARK: - Per-network resolver (wire v37, STR-40)

    @Test("resolverEnabled rides the network carrier and survives a round trip")
    func desiredNetworkResolverRoundTrip() throws {
        let network = DesiredNetworkState(
            networkId: UUID(), name: "default", subnet: "10.0.0.0/24", gateway: "10.0.0.1",
            routerKey: "project-x", externalAccess: false, metadataEnabled: true,
            resolverEnabled: true, generation: 3)
        let message = DesiredStateMessage(vms: [], networks: [network])
        let decoded = try MessageEnvelope(message: message).decode(as: DesiredStateMessage.self)
        #expect(decoded._jsonNetworks.first?._jsonResolverEnabled == true)
    }

    @Test("A sync without resolverEnabled decodes to nil, never to off")
    func resolverEnabledAbsenceIsSilence() throws {
        // Reading a pre-v37 control plane's silence as "off" would strip the
        // resolver's addresses from every localport on the host during a
        // rollback — the teardown-on-omission failure the protocol's absence
        // rules exist to prevent.
        let decoded = try throughProtobuf(
            DesiredNetworkState(
                networkId: UUID(), name: "default", subnet: "10.0.0.0/24", gateway: nil, routerKey: "k",
                externalAccess: false, metadataEnabled: false, generation: 1))
        #expect(decoded._jsonResolverEnabled == nil)
        #expect(decoded._jsonMetadataEnabled == false)
    }

    @Test("NetworkSpec carries the per-NIC resolver flag, which is what reaches the chassis")
    func networkSpecResolverRoundTrip() throws {
        // A sited non-authority agent receives an empty `networks` list by
        // design, so its own workloads' specs are the only input it has.
        let spec = NetworkSpec(
            network: "default", networkId: UUID(), dhcpEnabled: true,
            dnsServers: ["1.1.1.1"], domainName: "corp.example.com",
            metadataEnabled: true, resolverEnabled: true)
        let data = try WireProtocol.makeEncoder().encode(spec)
        let decoded = try WireProtocol.makeDecoder().decode(NetworkSpec.self, from: data)
        #expect(decoded._jsonResolverEnabled == true)
        // The resolver's upstreams and search domain ride fields that already
        // existed, so no other field was needed.
        #expect(decoded._jsonDnsServers == ["1.1.1.1"])
        #expect(decoded._jsonDomainName == "corp.example.com")
    }

    @Test("A NetworkSpec with no resolver opinion decodes with a nil flag")
    func networkSpecResolverSemanticAbsence() throws {
        let noOpinion = """
            {"network":"default","networkId":"\(UUID().uuidString)",
             "dhcpEnabled":false,"dnsServers":[],"metadataEnabled":false}
            """
        let decoded = try WireProtocol.makeDecoder().decode(NetworkSpec.self, from: Data(noOpinion.utf8))
        #expect(decoded._jsonResolverEnabled == nil)
    }

    @Test("A record's TTL travels, which is what a zone file needs and OVN never did")
    func desiredDNSRecordTTLRoundTrip() throws {
        let record = DesiredDNSRecord(name: "web.acme.internal", type: "A", values: ["10.0.0.5"], ttl: 60)
        #expect(try throughProtobuf(record)._jsonTtl == 60)
    }

    @Test("A record requires an explicit TTL")
    func desiredDNSRecordRequiresTTL() throws {
        var record = DesiredDNSRecord(name: "web.acme.internal", type: "A", values: ["10.0.0.5"], ttl: 60)
        record.clearTtl()
        #expect(throws: AgentProtocolDecodeError.self) { try record.validateProtocol() }
    }

    @Test("resolverCapable rides registration and is required")
    func agentRegisterResolverCapable() throws {
        // Speaking v37 is not the same as having a CoreDNS; the two are folded
        // site-wide before the control plane enables any network's resolver.
        let message = AgentRegisterMessage(
            agentId: "a", hostname: "h", version: "1",
            resources: AgentResources(
                totalCPU: 1, availableCPU: 1, totalMemory: 1, availableMemory: 1, totalDisk: 1,
                availableDisk: 1),
            resolverCapable: true)
        let decoded = try MessageEnvelope(message: message).decode(as: AgentRegisterMessage.self)
        #expect(decoded._jsonResolverCapable == true)

        var withoutCapability = message
        withoutCapability.clearResolverCapable()
        #expect(throws: AgentProtocolDecodeError.self) { try throughEnvelope(withoutCapability) }
    }

    @Test("Each network's resolver addresses are distinct and derive from one index")
    func resolverAddressesAreDistinctPerNetwork() {
        // The property the whole design rests on: distinct addresses are what
        // let every resolver on a host share the *host* namespace, which is what
        // lets them forward at all.
        let first = NetworkResolverEndpoint.firstIndex
        #expect(NetworkResolverEndpoint.address(forIndex: first) == "169.254.1.0")
        #expect(NetworkResolverEndpoint.address(forIndex: first + 1) == "169.254.1.1")
        #expect(NetworkResolverEndpoint.address(forIndex: 512) == "169.254.2.0")
        #expect(
            NetworkResolverEndpoint.address(forIndex: NetworkResolverEndpoint.lastIndex)
                == "169.254.254.255")
        #expect(NetworkResolverEndpoint.addressV6(forIndex: first) == "fd00:ec2:1::100")
        // Disjoint from the instance metadata ULA, while sharing the /32 the
        // security-group carve-out matches.
        #expect(!NetworkResolverEndpoint.addressV6(forIndex: first).hasPrefix("fd00:ec2::"))
    }

    @Test("The metadata address is never handed to a network")
    func metadataAddressIsReserved() {
        // 169.254.169.254 falls inside the allocatable range, so without the
        // reservation a network would eventually be given the metadata address
        // and its guests' DNS would arrive at a namespace serving HTTP.
        let metadata = (169 << 8) | 254
        #expect(NetworkResolverEndpoint.address(forIndex: metadata) == "169.254.169.254")
        #expect(!NetworkResolverEndpoint.isValidIndex(metadata))
        #expect(!NetworkResolverEndpoint.isValidIndex((169 << 8) | 253))
        #expect(NetworkResolverEndpoint.isValidIndex(NetworkResolverEndpoint.firstIndex))
        #expect(!NetworkResolverEndpoint.isValidIndex(NetworkResolverEndpoint.firstIndex - 1))
        #expect(!NetworkResolverEndpoint.isValidIndex(NetworkResolverEndpoint.lastIndex + 1))
    }

    @Test("Routing tables are per network and clear of the reserved ids")
    func routingTablesAreSafe() {
        // 253/254/255 are `default`/`main`/`local`; colliding would silently
        // merge a tenant network's routes into the host's own table.
        #expect(
            NetworkResolverEndpoint.routingTable(forIndex: NetworkResolverEndpoint.firstIndex) > 255)
        #expect(
            NetworkResolverEndpoint.routingTable(forIndex: 1)
                != NetworkResolverEndpoint.routingTable(forIndex: 2))
    }

    @Test("The resolver addresses ride both carriers")
    func resolverAddressesRoundTrip() throws {
        let addresses = ["169.254.1.0", "fd00:ec2:1::100"]
        let network = DesiredNetworkState(
            networkId: UUID(), name: "default", subnet: "10.0.0.0/24", gateway: "10.0.0.1",
            routerKey: "k", externalAccess: false, resolverEnabled: true,
            resolverAddresses: addresses, generation: 1)
        let decoded = try MessageEnvelope(message: DesiredStateMessage(vms: [], networks: [network]))
            .decode(as: DesiredStateMessage.self)
        #expect(decoded._jsonNetworks.first?._jsonResolverAddresses == addresses)

        let spec = NetworkSpec(
            network: "default", networkId: UUID(), resolverEnabled: true,
            resolverAddresses: addresses)
        let data = try WireProtocol.makeEncoder().encode(spec)
        #expect(
            try WireProtocol.makeDecoder().decode(NetworkSpec.self, from: data)._jsonResolverAddresses
                == addresses)
    }
}
