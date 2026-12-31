import Foundation
import Testing
@testable import StratoShared

@Suite("Agent registration and heartbeat messages")
struct AgentMessageTests {
    @Test func agentRegisterRoundTrip() throws {
        let message = AgentRegisterMessage(
            requestId: Fixtures.requestId,
            timestamp: Fixtures.timestamp,
            agentId: "agent-1",
            hostname: "hv-01.example",
            version: "1.2.3",
            resources: Fixtures.resources,
            hypervisors: [
                HypervisorSupport(
                    type: .qemu, available: true, accelerated: true,
                    supportsVsock: true, supportsGuestExec: true,
                    supportsVolumeIOLimits: true)
            ]
        )
        let decoded = try throughEnvelope(message)
        #expect(decoded.type == .agentRegister)
        #expect(decoded._jsonRequestId == message._jsonRequestId)
        #expect(decoded._jsonTimestamp == message._jsonTimestamp)
        #expect(decoded._jsonAgentId == "agent-1")
        #expect(decoded._jsonHostname == "hv-01.example")
        #expect(decoded._jsonVersion == "1.2.3")
        #expect(decoded._jsonHypervisors.map(\._jsonType) == [.qemu])
        #expect(decoded._jsonHypervisors.first?._jsonSupportsVsock == true)
        #expect(decoded._jsonHypervisors.first?._jsonSupportsGuestExec == true)
        #expect(decoded._jsonHypervisors.first?._jsonSupportsVolumeIOLimits == true)
        #expect(decoded.resources._jsonTotalCPU == Fixtures.resources._jsonTotalCPU)
        #expect(decoded.resources._jsonAvailableCPU == Fixtures.resources._jsonAvailableCPU)
        #expect(decoded.resources._jsonTotalMemory == Fixtures.resources._jsonTotalMemory)
        #expect(decoded.resources._jsonAvailableMemory == Fixtures.resources._jsonAvailableMemory)
        #expect(decoded.resources._jsonTotalDisk == Fixtures.resources._jsonTotalDisk)
        #expect(decoded.resources._jsonAvailableDisk == Fixtures.resources._jsonAvailableDisk)
        #expect(decoded.resources._jsonPhysicalFreeDisk == Fixtures.resources._jsonPhysicalFreeDisk)
    }

    @Test("Agent resources from the previous wire version preserve disk availability")
    func legacyAgentResourcesDecodeWithoutPhysicalFreeDisk() throws {
        let json = """
            {"totalCPU":4,"availableCPU":3,"totalMemory":16,"availableMemory":8,
             "totalDisk":100,"availableDisk":40}
            """

        let decoded = try decodeJSON(AgentResources.self, from: json)
        #expect(decoded._jsonAvailableDisk == 40)
        #expect(decoded._jsonPhysicalFreeDisk == 40)
    }

    @Test("Persisted hypervisor reports from before vsock probing still decode as unknown")
    func oldHypervisorReportDecodesWithoutVsockCapability() throws {
        let json = """
            {
              "type": "qemu",
              "available": true,
              "accelerated": true,
              "capabilities": {
                "type": "qemu",
                "supportsPause": true,
                "supportsLiveMigration": true,
                "supportsSnapshots": true,
                "requiresDirectKernelBoot": false,
                "maxVCPUs": 1024,
                "maxMemory": 17592186044416
              }
            }
            """

        let decoded = try JSONDecoder().decode(HypervisorSupport.self, from: Data(json.utf8))
        #expect(decoded._jsonSupportsVsock == nil)
        #expect(decoded._jsonSupportsGuestExec == nil)
        #expect(decoded._jsonSupportsVolumeIOLimits == nil)
    }

    @Test("Sandbox capability defaults to false unless the runtime advertises it")
    func agentRegisterSandboxCapability() throws {
        // Default: a build that merely links protocol v5 does not claim the
        // capability — placement eligibility requires the explicit flag, so
        // agents without the sandbox runtime stay out of sandbox scheduling.
        let implicit = AgentRegisterMessage(
            agentId: "agent-1",
            hostname: "hv-01.example",
            version: "1.2.3",
            resources: Fixtures.resources
        )
        let decodedImplicit = try throughEnvelope(implicit)
        #expect(decodedImplicit._jsonSandboxCapable == false)

        let capable = AgentRegisterMessage(
            agentId: "agent-2",
            hostname: "hv-02.example",
            version: "1.2.3",
            resources: Fixtures.resources,
            sandboxCapable: true
        )
        let decodedCapable = try throughEnvelope(capable)
        #expect(decodedCapable._jsonSandboxCapable == true)
    }

    /// Sandbox *networking* (STR-103) is a second flag on the same contract,
    /// and is deliberately independent of the first on the wire: a host that
    /// runs sandboxes but cannot give them a NIC is a real state, and it is the
    /// one an agent falls into when its separately-installed guest image lags.
    @Test("Sandbox networking capability travels separately from the runtime one")
    func agentRegisterSandboxNetworkingCapable() throws {
        let runtimeOnly = AgentRegisterMessage(
            agentId: "agent-1",
            hostname: "hv-01.example",
            version: "1.2.3",
            resources: Fixtures.resources,
            sandboxCapable: true
        )
        let decodedRuntimeOnly = try throughEnvelope(runtimeOnly)
        #expect(decodedRuntimeOnly._jsonSandboxCapable == true)
        #expect(decodedRuntimeOnly._jsonSandboxNetworkingCapable == false)

        let networked = AgentRegisterMessage(
            agentId: "agent-2",
            hostname: "hv-02.example",
            version: "1.2.3",
            resources: Fixtures.resources,
            sandboxCapable: true,
            sandboxNetworkingCapable: true
        )
        #expect(try throughEnvelope(networked)._jsonSandboxNetworkingCapable == true)
    }

    @Test("TPM capability defaults to false and is carried when advertised")
    func agentRegisterTPMCapable() throws {
        let implicit = AgentRegisterMessage(
            agentId: "agent-1",
            hostname: "hv-01.example",
            version: "1.2.3",
            resources: Fixtures.resources
        )
        #expect(try throughEnvelope(implicit)._jsonTpmCapable == false)

        let capable = AgentRegisterMessage(
            agentId: "agent-2",
            hostname: "hv-02.example",
            version: "1.2.3",
            resources: Fixtures.resources,
            tpmCapable: true
        )
        #expect(try throughEnvelope(capable)._jsonTpmCapable == true)
    }

    @Test("Metadata service capability defaults to false")
    func agentRegisterMetadataServiceCapable() throws {
        let implicit = AgentRegisterMessage(
            agentId: "agent-1",
            hostname: "hv-01.example",
            version: "1.2.3",
            resources: Fixtures.resources
        )
        #expect(try throughEnvelope(implicit)._jsonMetadataServiceCapable == false)

        let capable = AgentRegisterMessage(
            agentId: "agent-2",
            hostname: "hv-02.example",
            version: "1.2.3",
            resources: Fixtures.resources,
            metadataServiceCapable: true
        )
        #expect(try throughEnvelope(capable)._jsonMetadataServiceCapable == true)
    }

    @Test("Operating system reporting defaults to the build platform")
    func agentRegisterOperatingSystem() throws {
        let implicit = AgentRegisterMessage(
            agentId: "agent-1",
            hostname: "hv-01.example",
            version: "1.2.3",
            resources: Fixtures.resources
        )
        let decodedImplicit = try throughEnvelope(implicit)
        #expect(decodedImplicit._jsonOperatingSystem == .current)

        let reporting = AgentRegisterMessage(
            agentId: "agent-2",
            hostname: "hv-02.example",
            version: "1.2.3",
            resources: Fixtures.resources,
            operatingSystem: .linux
        )
        let decodedReporting = try throughEnvelope(reporting)
        #expect(decodedReporting._jsonOperatingSystem == .linux)
    }

    @Test("Host info: absent for old builds, carried field-by-field when reported")
    func agentRegisterHostInfo() throws {
        let implicit = AgentRegisterMessage(
            agentId: "agent-1",
            hostname: "hv-01.example",
            version: "1.2.3",
            resources: Fixtures.resources
        )
        let decodedImplicit = try throughEnvelope(implicit)
        #expect(decodedImplicit._jsonHostInfo == nil)

        let bootTime = Date(timeIntervalSince1970: 1_700_000_000)
        let hostInfo = HostInfo(
            osName: "Ubuntu 24.04.1 LTS",
            kernelVersion: "6.8.0-45-generic",
            cpuModel: "Intel(R) Xeon(R) Platinum 8375C CPU @ 2.90GHz",
            cpuVendor: "GenuineIntel",
            physicalCoreCount: 8,
            logicalCoreCount: 16,
            totalMemoryBytes: 68_719_476_736,
            machineModel: "PowerEdge R650",
            bootTime: bootTime
        )
        let reporting = AgentRegisterMessage(
            agentId: "agent-2",
            hostname: "hv-02.example",
            version: "1.2.3",
            resources: Fixtures.resources,
            hostInfo: hostInfo
        )
        let decoded = try throughEnvelope(reporting)
        #expect(decoded._jsonHostInfo == hostInfo)
        #expect(decoded._jsonHostInfo?._jsonCpuModel == "Intel(R) Xeon(R) Platinum 8375C CPU @ 2.90GHz")
        #expect(decoded._jsonHostInfo?._jsonPhysicalCoreCount == 8)
        #expect(decoded._jsonHostInfo?._jsonBootTime == bootTime)
    }

    @Test("Artifact URL redaction strips credentials but keeps the shape")
    func agentUpdateURLRedaction() {
        // Presigned query tokens are credentials.
        #expect(
            DesiredAgentUpdate.redactURL(
                "https://cdn.example.com/strato.tar.gz?X-Amz-Signature=secret&X-Amz-Credential=key")
                == "https://cdn.example.com/strato.tar.gz?[redacted]")
        // Userinfo is a credential.
        #expect(
            DesiredAgentUpdate.redactURL("https://user:pass@mirror.internal/strato.tar.gz")
                == "https://mirror.internal/strato.tar.gz")
        // Plain URLs pass through unchanged.
        let plain = "https://github.com/samcat116/strato/releases/download/v1.2.3/strato-linux-x86_64.tar.gz"
        #expect(DesiredAgentUpdate.redactURL(plain) == plain)
        // Modern Foundation percent-encodes rather than failing to parse, so
        // garbage comes back encoded — the guarantee is only that credentials
        // (query/userinfo) never survive, not that garbage is flagged.
        #expect(!DesiredAgentUpdate.redactURL("://tok en@x?secret=1").contains("secret"))
    }

    @Test func agentHeartbeatRoundTrip() throws {
        let dependency = NodeDependencyObservation(
            id: .libvirt, role: .compute, desiredState: .required,
            ownership: .observeOnly, supervisorState: .active,
            daemonVersion: "11.5.0", compatibility: .compatible,
            functionalState: .healthy, checkedAt: Fixtures.timestamp,
            lastHealthyAt: Fixtures.timestamp, affectedCapabilities: [.qemuPlacement])
        let message = AgentHeartbeatMessage(
            requestId: Fixtures.requestId,
            timestamp: Fixtures.timestamp,
            agentId: "agent-1",
            resources: Fixtures.resources,
            dependencyObservations: [dependency]
        )
        let decoded = try throughEnvelope(message)
        #expect(decoded.type == .agentHeartbeat)
        #expect(decoded._jsonAgentId == "agent-1")
        #expect(decoded.resources._jsonAvailableMemory == Fixtures.resources._jsonAvailableMemory)
        #expect(decoded._jsonDependencyObservations == [dependency])
    }

    @Test("A heartbeat carries guest identity health, zeros included, only when there is any")
    func agentHeartbeatCarriesGuestIdentityHealth() throws {
        var vms = GuestIdentityKindHealth(openStreams: 2)
        vms.ready = 5
        let health = GuestIdentityHealth(vms: vms)
        let with = try throughEnvelope(
            AgentHeartbeatMessage(agentId: "agent-1", resources: Fixtures.resources, guestIdentityHealth: health))
        #expect(with.optionalGuestIdentityHealth == health)
        #expect(with.guestIdentityHealth.optionalSandboxes == nil)
        #expect(with.guestIdentityHealth.vms.renewals == .none)

        let without = try throughEnvelope(
            AgentHeartbeatMessage(agentId: "agent-1", resources: Fixtures.resources))
        #expect(without.optionalGuestIdentityHealth == nil)
    }

    @Test func agentHeartbeatCarriesAvailabilityBearingHostTelemetry() throws {
        let host = HostResourceTelemetry(
            sampledAt: Fixtures.timestamp,
            health: .unknown,
            cpuPressure: .unavailable,
            memoryPressure: .unavailable,
            ioPressure: .unavailable,
            swapTotalBytes: .available(0),
            swapUsedBytes: .available(0),
            zswapStoredBytes: .unavailable,
            zswapPoolBytes: .unavailable,
            zramUsedBytes: .unavailable,
            majorFaultsTotal: .available(0),
            reclaimScannedPagesTotal: .available(0),
            reclaimReclaimedPagesTotal: .available(0),
            oomKillsTotal: .available(0),
            mglruEnabled: .unavailable,
            memoryProfile: HostMemoryProfileObservation(
                configured: nil, effectiveTier: .zram, thpPolicy: "madvise",
                ksmRunning: false, reason: nil),
            swapInPagesTotal: .available(12), swapOutPagesTotal: .available(24),
            zramOriginalBytes: .available(4096), swapInPagesPerSecond: 1,
            swapOutPagesPerSecond: 2, memoryWarnings: ["swap_thrashing"])
        let decoded = try throughEnvelope(
            AgentHeartbeatMessage(
                requestId: Fixtures.requestId,
                timestamp: Fixtures.timestamp,
                agentId: "agent-1",
                resources: Fixtures.resources,
                hostResourceTelemetry: host))

        #expect(decoded._jsonHostResourceTelemetry == host)
        #expect(decoded._jsonHostResourceTelemetry?._jsonSwapUsedBytes._jsonValue == 0)
        #expect(decoded._jsonHostResourceTelemetry?._jsonZswapStoredBytes._jsonAvailability == .unavailable)
    }

    @Test func agentHeartbeatCarriesNetworkPorts() throws {
        var uplink = HostNetworkPort(name: "enp5s0f0", linkUp: true)
        uplink.speedMbps = 10_000
        uplink.connector = "fibre"
        uplink.addresses.values = []
        uplink.carriesVmUplink = true
        uplink.sentBitsPerSecond = 0
        let unused = HostNetworkPort(name: "enp3s0", linkUp: false)

        func decode(_ ports: [HostNetworkPort]?) throws -> AgentHeartbeatMessage {
            try throughEnvelope(
                AgentHeartbeatMessage(
                    requestId: Fixtures.requestId, timestamp: Fixtures.timestamp, agentId: "agent-1",
                    resources: Fixtures.resources, networkPorts: ports))
        }

        #expect(try decode([unused, uplink]).networkPorts.values == [unused, uplink])
        // An agent that can't read its ports differs from a host without any.
        #expect(try !decode(nil).hasNetworkPorts)
        #expect(try decode([]).hasNetworkPorts)

        let json = try JSONEncoder().encode([unused, uplink])
        #expect(try JSONDecoder().decode([HostNetworkPort].self, from: json) == [unused, uplink])
    }

    @Test func agentHeartbeatCarriesHostSetup() throws {
        let report = HostSetupReport(
            mode: "managed", appliedVersion: "v0.1.6",
            changes: [
                HostSetupChange(id: "coredns", summary: "Update CoreDNS."),
                HostSetupChange(
                    id: "frr-update", summary: "Update FRR.", interrupts: "Sessions drop.", needsOperator: true,
                    updatesPackages: true, fixesSecurity: true),
            ],
            recentChanges: [
                HostSetupPastChange(
                    id: "alloy", summary: "Install Alloy.", at: Fixtures.timestamp, version: "v0.1.6", automatic: true)
            ], makesChanges: true, packagesCheckedAt: Fixtures.timestamp)
        func decode(_ report: HostSetupReport?) throws -> AgentHeartbeatMessage {
            try throughEnvelope(
                AgentHeartbeatMessage(
                    requestId: Fixtures.requestId, timestamp: Fixtures.timestamp, agentId: "agent-1",
                    resources: Fixtures.resources, hostSetup: report))
        }
        #expect(try decode(report).hostSetup == report)
        #expect(try !decode(nil).hasHostSetup)

        let unreadable = HostSetupReport(mode: "managed", problem: "A line without a setting.")
        for report in [report, unreadable] {
            let json = try JSONEncoder().encode(report)
            #expect(try JSONDecoder().decode(HostSetupReport.self, from: json) == report)
        }
    }

    @Test func updatePreviewIsAskedForAndAnswered() throws {
        let question = DesiredAgentUpdate(
            targetVersion: "v0.1.7", artifactURL: "https://example.com/agent.tar.gz", sha256: "abc",
            artifactKind: .tarball,
            tarballMember: "strato-agent", assignedAtMs: 42)
        let asked = try throughEnvelope(
            DesiredStateMessage(syncId: "s", vms: [], previewedAgentUpdate: question))
        #expect(asked.previewedAgentUpdate == question)
        #expect(!asked.hasDesiredAgentUpdate)

        let answer = AgentUpdatePreview(
            targetVersion: "v0.1.7", requestedAtMs: 42,
            hostSetup: HostSetupReport(
                mode: "managed", changes: [HostSetupChange(id: "coredns", summary: "Update CoreDNS.")]),
            obstacles: [
                AgentUpdateObstacle(summary: "CoreDNS is too old", changeId: "coredns"),
                AgentUpdateObstacle(summary: "The disk is full"),
            ])
        func decode(_ preview: AgentUpdatePreview?) throws -> AgentHeartbeatMessage {
            try throughEnvelope(
                AgentHeartbeatMessage(
                    requestId: Fixtures.requestId, timestamp: Fixtures.timestamp, agentId: "agent-1",
                    resources: Fixtures.resources, updatePreview: preview))
        }
        #expect(try decode(answer).updatePreview == answer)
        #expect(try !decode(nil).hasUpdatePreview)
    }

    @Test func onlyWhatNobodyNoticesIsAutomatic() {
        let changes = [
            HostSetupChange(id: "coredns", summary: "Update CoreDNS."),
            HostSetupChange(id: "frr", summary: "Restart FRR.", needsOperator: true),
            HostSetupChange(id: "alloy", summary: "Update Alloy.", conflict: "Something else manages it."),
        ]
        func automatic(_ mode: String, _ makesChanges: Bool?) -> [String] {
            HostSetupReport(mode: mode, changes: changes, makesChanges: makesChanges).automaticChanges.map(\.id)
        }
        #expect(automatic("managed", true) == ["coredns"])
        #expect(automatic("managed", nil) == [])
        #expect(automatic("external", true) == [])
    }

    @Test func agentUnregisterRoundTrip() throws {
        let message = AgentUnregisterMessage(
            requestId: Fixtures.requestId,
            timestamp: Fixtures.timestamp,
            agentId: "agent-1")
        let decoded = try throughEnvelope(message)
        #expect(decoded.type == .agentUnregister)
        #expect(decoded._jsonAgentId == "agent-1")
    }

    @Test func agentRegisterResponseRoundTrip() throws {
        let message = AgentRegisterResponseMessage(
            requestId: Fixtures.requestId,
            timestamp: Fixtures.timestamp,
            agentId: Fixtures.uuidA.uuidString,
            name: "hv-01",
            agreement: try AgentProtocolCompatibility.negotiate(
                local: AgentProtocolCompatibility.localOffer, remote: AgentProtocolCompatibility.localOffer,
                inventorySessionID: Fixtures.uuidA)
        )
        let decoded = try throughEnvelope(message)
        #expect(decoded.type == .agentRegisterResponse)
        #expect(decoded._jsonRequestId == message._jsonRequestId)
        #expect(decoded._jsonAgentId == Fixtures.uuidA.uuidString)
        #expect(decoded._jsonName == "hv-01")
        #expect(decoded.agreement.major == AgentProtocolCompatibility.major)
    }

    @Test func agentRegisterResponseRequiresAgreement() throws {
        var message = AgentRegisterResponseMessage(
            requestId: Fixtures.requestId, timestamp: Fixtures.timestamp,
            agentId: Fixtures.uuidA.uuidString, name: "hv-01",
            agreement: try AgentProtocolCompatibility.negotiate(
                local: AgentProtocolCompatibility.localOffer, remote: AgentProtocolCompatibility.localOffer,
                inventorySessionID: Fixtures.uuidA))
        message.clearAgreement()
        #expect(throws: AgentProtocolDecodeError.self) { try throughEnvelope(message) }
    }
}
