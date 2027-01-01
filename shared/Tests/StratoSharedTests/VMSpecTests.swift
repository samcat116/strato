import Foundation
import Testing
@testable import StratoShared

@Suite("VMSpec stored JSON")
struct VMSpecTests {
    @Test(
        "Every boot source round-trips, absent parts included",
        arguments: [
            BootSource.disk(firmware: "/fw/OVMF.fd"), .disk(firmware: nil),
            .directKernel(
                kernel: "/boot/vmlinux", initramfs: "/boot/initrd", cmdline: "console=ttyS0 root=/dev/vda"),
            .directKernel(kernel: "/boot/vmlinux", initramfs: nil, cmdline: nil),
        ])
    func bootRoundTrip(boot: BootSource) throws {
        #expect(try roundTrip(VMSpec(cpus: 1, memoryBytes: 536_870_912, boot: boot)).boot == boot)
    }

    /// Sets every field, so that one the hand-written codec forgets makes the values differ.
    @Test func fullSpecRoundTrip() throws {
        let policy = WorkloadResourceClassPolicy.burstable
        let spec = VMSpec(
            cpus: 4,
            maxCpus: 8,
            memoryBytes: 8_589_934_592,
            maxMemoryBytes: 17_179_869_184,
            balloonTargetBytes: 4_294_967_296,
            diskBytes: 10_737_418_240,
            sharedMemory: true,
            hugepages: true,
            boot: .disk(firmware: nil),
            machine: MachineProfile(secureBoot: true, tpm: false),
            guestAgentEnabled: true,
            guestIdentityEnabled: true,
            volumes: [
                VolumeSpec(
                    volumeId: Fixtures.uuidA, deviceName: .disk(0),
                    attachment: .file(path: "/v/disk0.qcow2", format: .qcow2), readonly: false,
                    bootOrder: 0, ioLimits: VolumeIOLimits(iopsTotal: 500, bpsTotal: 1 << 20), blockMode: .direct,
                    appliedBlockPolicy: AppliedBlockDevicePolicy(
                        active: true, requestedMode: .direct, cacheMode: BlockDeviceCacheMode.none, ioMode: .ioUring,
                        discard: true, nonRotational: true, queueCount: 8)),
                VolumeSpec(
                    volumeId: Fixtures.uuidB, deviceName: .disk(1), attachment: nil, readonly: true, bootOrder: 1),
            ],
            // A name is unique only within a project: the id tells these two apart.
            networks: [
                NetworkSpec(network: "default", networkId: Fixtures.uuidA, mtu: 9000),
                NetworkSpec(network: "default", networkId: Fixtures.uuidB),
            ],
            console: ConsoleSpec(graphics: .vnc),
            sshAuthorizedKeys: ["ssh-ed25519 AAAAC3Nz test@example"],
            userData: "#cloud-config\npackages:\n  - nginx\n",
            metadataSource: .imds,
            resourceClass: try WorkloadResourceClassSnapshot(
                classID: WorkloadResourceClassSnapshot.burstableID, siteID: Fixtures.uuidA, revision: 2,
                policy: policy),
            admittedReservation: WorkloadAdmittedReservation(
                cpus: 4, memory: .init(guestBytes: 8_589_934_592, backendOverheadBytes: 268_435_456), policy: policy),
            cpuType: .portable(.v3)
        )
        let decoded = try roundTrip(spec)
        #expect(decoded == spec)
        #expect(decoded._jsonMaxCpus == 8)
        #expect(decoded._jsonMaxMemoryBytes == 17_179_869_184)
        #expect(decoded._jsonBalloonTargetBytes == 4_294_967_296)
        #expect(decoded.effectiveMachine == MachineProfile(secureBoot: true, tpm: false))
    }

    /// Without headroom the ceilings are the boot size, which is what tells
    /// the agent not to realize a hot-pluggable memory device at all.
    @Test func minimalSpecRoundTrip() throws {
        let decoded = try roundTrip(VMSpec(cpus: 1, memoryBytes: 268_435_456, boot: .disk(firmware: nil)))
        #expect(decoded._jsonMaxCpus == 1)
        #expect(decoded._jsonMaxMemoryBytes == 268_435_456)
        #expect(decoded._jsonBalloonTargetBytes == nil)
        #expect(!decoded._jsonSharedMemory)
        #expect(!decoded._jsonHugepages)
        #expect(decoded._jsonVolumes.isEmpty)
        #expect(decoded._jsonNetworks.isEmpty)
        #expect(decoded._jsonConsole == nil)
        #expect(decoded._jsonDiskBytes == nil)
        #expect(!decoded._jsonGuestAgentEnabled)
        #expect(decoded._jsonMetadataSource == .iso)
    }

    /// The agent manifest holds specs from before these keys existed. Absence
    /// keeps the old, safe behavior, or says that there is nothing to report.
    @Test func specWithoutOptionalKeysKeepsTheOldBehavior() throws {
        let json = """
            {"cpus":2,"maxCpus":2,"memoryBytes":1073741824,"maxMemoryBytes":1073741824,
             "sharedMemory":false,"hugepages":false,"boot":{"disk":{}},"volumes":[],"networks":[],
             "sshAuthorizedKeys":[]}
            """
        let decoded = try decodeJSON(VMSpec.self, from: json)
        #expect(decoded._jsonCpus == 2)
        #expect(!decoded._jsonGuestAgentEnabled)
        #expect(!decoded.guestIdentityEnabled)
        #expect(decoded._jsonMetadataSource == .iso)
        #expect(decoded._jsonDiskBytes == nil)
        #expect(decoded._jsonBalloonTargetBytes == nil)
        #expect(decoded._jsonUserData == nil)
        #expect(decoded._jsonMachine == nil)
        #expect(decoded.effectiveMachine == .default)
        #expect(!decoded.effectiveMachine._jsonSecureBoot)
        #expect(!decoded.effectiveMachine._jsonTpm)
        #expect(decoded.requestedCPUType == .host)
    }

    @Test(
        "A spec without a required key is refused",
        arguments: [
            "cpus", "maxCpus", "memoryBytes", "maxMemoryBytes", "sharedMemory", "hugepages", "boot", "volumes",
            "networks", "sshAuthorizedKeys",
        ])
    func specRequires(key: String) throws {
        let spec = VMSpec(cpus: 2, memoryBytes: 1_073_741_824, boot: .disk(firmware: nil))
        let incomplete = try json(of: spec, without: key)
        #expect(throws: DecodingError.self) { try decodeJSON(VMSpec.self, from: incomplete) }
    }

    /// `networkId` has no fallback (issue #765): without it the agent cannot
    /// tell which switch the port belongs on, and the name cannot stand in.
    @Test(
        "A NIC without a required key is refused",
        arguments: ["network", "networkId", "dhcpEnabled", "dnsServers", "metadataEnabled"])
    func networkSpecRequires(key: String) throws {
        let incomplete = try json(of: NetworkSpec(network: "default", networkId: Fixtures.uuidA), without: key)
        #expect(throws: DecodingError.self) { try decodeJSON(NetworkSpec.self, from: incomplete) }
    }

    private func json<T: Encodable>(of value: T, without key: String) throws -> Data {
        var object = try #require(JSONSerialization.jsonObject(with: encodeJSON(value)) as? [String: Any])
        let removed = object.removeValue(forKey: key)
        try #require(removed != nil)
        return try JSONSerialization.data(withJSONObject: object)
    }

    @Test("The identity daemon gets a vsock device of its own accord and is off in older specs")
    func guestIdentityOptIn() throws {
        func spec(agent: Bool, identity: Bool) -> VMSpec {
            VMSpec(
                cpus: 1, memoryBytes: 268_435_456, boot: .disk(firmware: nil),
                guestAgentEnabled: agent, guestIdentityEnabled: identity)
        }
        #expect(try throughProtobuf(spec(agent: false, identity: true)).guestIdentityEnabled)
        #expect(spec(agent: false, identity: true).needsGuestVsock)
        #expect(spec(agent: true, identity: false).needsGuestVsock)
        #expect(!spec(agent: false, identity: false).needsGuestVsock)
        // A stored spec from before the setting equals one with it off, so it causes no work.
        #expect(!spec(agent: false, identity: false).hasGuestIdentityEnabled)
        let resized = spec(agent: false, identity: true).withSizing(from: spec(agent: false, identity: false))
        #expect(resized.guestIdentityEnabled)
    }

    @Test("The CPU type survives both encodings, and its absence is told apart from the host's own CPU")
    func cpuType() throws {
        func spec(_ type: VMCPUType?) -> VMSpec {
            VMSpec(cpus: 1, memoryBytes: 268_435_456, boot: .disk(firmware: nil), cpuType: type)
        }
        for type in [VMCPUType.host, .portable(.v3), .model("EPYC-Milan")] {
            #expect(try roundTrip(spec(type)).requestedCPUType == type)
            #expect(try throughProtobuf(spec(type)).requestedCPUType == type)
        }
        #expect(!spec(nil).hasCpuType)
        #expect(spec(nil).requestedCPUType == .host)
        var unreadable = spec(nil)
        unreadable.cpuType = "x86-64-v9"
        #expect(unreadable.requestedCPUType == nil)
        // A running guest keeps the CPU it booted with.
        #expect(spec(.host).withSizing(from: spec(.portable(.v3))).requestedCPUType == .host)
    }

    @Test func copyHelpersReplaceOnlyTheirOwnedFields() {
        let volume = VolumeSpec(volumeId: Fixtures.uuidA, deviceName: .disk(0))
        let network = NetworkSpec(network: "realized", networkId: Fixtures.uuidB)
        let spec = VMSpec(
            cpus: 1, maxCpus: 2, memoryBytes: 1_024, maxMemoryBytes: 2_048,
            balloonTargetBytes: 512, diskBytes: 10, boot: .disk(firmware: nil),
            guestAgentEnabled: true, volumes: [volume], networks: [network], metadataSource: .imds)

        let withoutVolumes = spec.withVolumes([])
        #expect(withoutVolumes._jsonVolumes.isEmpty)
        #expect(withoutVolumes._jsonNetworks == [network])
        #expect(withoutVolumes._jsonGuestAgentEnabled)

        let withoutNetworks = spec.withNetworks([])
        #expect(withoutNetworks._jsonNetworks.isEmpty)
        #expect(withoutNetworks._jsonVolumes.first?._jsonVolumeId == Fixtures.uuidA)
        #expect(withoutNetworks._jsonMetadataSource == .imds)

        let desired = VMSpec(
            cpus: 2, maxCpus: 4, memoryBytes: 2_048, maxMemoryBytes: 4_096,
            balloonTargetBytes: 1_024, diskBytes: 20, sharedMemory: true,
            boot: .directKernel(kernel: "/different", initramfs: nil, cmdline: nil))
        let resized = spec.withSizing(from: desired)
        #expect(resized._jsonCpus == 2)
        #expect(resized._jsonMaxCpus == 4)
        #expect(resized._jsonMemoryBytes == 2_048)
        #expect(resized._jsonMaxMemoryBytes == 4_096)
        #expect(resized._jsonBalloonTargetBytes == 1_024)
        #expect(resized._jsonDiskBytes == 20)
        #expect(!resized._jsonSharedMemory)
        #expect(resized._jsonVolumes.first?._jsonVolumeId == Fixtures.uuidA)
        #expect(resized._jsonNetworks == [network])
        #expect(resized._jsonGuestAgentEnabled)
        #expect(resized._jsonMetadataSource == .imds)
    }

    @Test func unknownMetadataSourceFailsDecode() {
        let json = """
            {"cpus":2,"maxCpus":2,"memoryBytes":1073741824,"maxMemoryBytes":1073741824,
             "sharedMemory":false,"hugepages":false,"boot":{"disk":{}},"volumes":[],"networks":[],
             "sshAuthorizedKeys":[],"metadataSource":"future"}
            """
        #expect(throws: DecodingError.self) {
            try decodeJSON(VMSpec.self, from: json)
        }
    }

    /// A ceiling below the boot size is meaningless; it clamps rather than
    /// producing a spec that claims memory can shrink below what it booted.
    @Test func maxMemoryBytesBelowMemoryClamps() throws {
        let spec = VMSpec(
            cpus: 1, memoryBytes: 268_435_456, maxMemoryBytes: 1024, boot: .disk(firmware: nil))
        #expect(spec._jsonMaxMemoryBytes == 268_435_456)
    }

    /// A balloon can only take memory away, never hand out more than the
    /// grant, so a target above `memoryBytes` clamps rather than encoding an
    /// instruction the agent could not carry out.
    @Test func balloonTargetAboveMemoryClamps() throws {
        let spec = VMSpec(
            cpus: 1, memoryBytes: 268_435_456, balloonTargetBytes: 1_073_741_824,
            boot: .disk(firmware: nil))
        #expect(spec._jsonBalloonTargetBytes == 268_435_456)
    }

    /// Sets every field, for the same reason as `fullSpecRoundTrip`.
    @Test func fullNetworkSpecRoundTrip() throws {
        let spec = NetworkSpec(
            interfaceId: Fixtures.uuidB,
            deviceName: "net5",
            orderIndex: 5,
            network: "default",
            networkId: Fixtures.uuidA,
            macAddress: "52:54:00:00:00:01",
            ipAddress: "10.0.0.5",
            netmask: "255.255.255.0",
            gateway: "10.0.0.1",
            ipv6Address: "fd12:3456:789a::100",
            ipv6PrefixLength: 64,
            gateway6: "fd12:3456:789a::1",
            mtu: 9000,
            dhcpEnabled: true,
            dnsServers: ["1.1.1.1"],
            domainName: "corp.example.com",
            leaseTime: 7200,
            securityGroupIds: [Fixtures.uuidA],
            metadataEnabled: true,
            // A sited agent that doesn't own the topology gets no networks, so
            // its workloads' NICs are all that tells it about the resolver.
            resolverEnabled: true,
            resolverAddresses: ["169.254.1.0", "fd00:ec2:1::100"])
        let decoded = try roundTrip(spec)
        #expect(decoded == spec)
        #expect(decoded._jsonOrderIndex == 5)
        #expect(decoded._jsonIpv6PrefixLength == 64)
        #expect(decoded._jsonResolverEnabled == true)
    }

    /// Absence is no value or no opinion, never a default.
    @Test func networkSpecWithoutOptionalKeysDecodesToNil() throws {
        let json = """
            {"network":"default","networkId":"\(UUID().uuidString)",
             "macAddress":"52:54:00:00:00:01",
             "ipAddress":"10.0.0.5","netmask":"255.255.255.0","gateway":"10.0.0.1",
             "dhcpEnabled":false,"dnsServers":[],"metadataEnabled":false}
            """
        let decoded = try decodeJSON(NetworkSpec.self, from: json)
        #expect(decoded._jsonIpAddress == "10.0.0.5")
        #expect(!decoded._jsonDhcpEnabled)
        #expect(!decoded._jsonMetadataEnabled)
        #expect(decoded._jsonIpv6Address == nil)
        #expect(decoded._jsonIpv6PrefixLength == nil)
        #expect(decoded._jsonGateway6 == nil)
        #expect(decoded._jsonInterfaceId == nil)
        #expect(decoded._jsonDeviceName == nil)
        #expect(decoded._jsonOrderIndex == nil)
        #expect(decoded._jsonSecurityGroupIds == nil)
        #expect(decoded._jsonResolverEnabled == nil)
    }

    // MARK: - Machine profile (issue #565)

    @Test func currentMachineProfileRequiresBothFlags() {
        #expect(throws: DecodingError.self) {
            try decodeJSON(MachineProfile.self, from: #"{"tpm":true}"#)
        }
    }

    // MARK: - Graphics console (issue #566)

    /// A console spec with no `graphics` key must read as headless rather
    /// than throwing.
    @Test func consoleSpecWithoutGraphicsDecodesToHeadless() throws {
        let decoded = try decodeJSON(ConsoleSpec.self, from: #"{}"#)
        #expect(decoded._jsonGraphics == nil)
        #expect(decoded.effectiveGraphics == .headless)
        #expect(ConsoleSpec(graphics: .vnc).effectiveGraphics == .vnc)
    }

    /// The reason `graphics` is Optional rather than a defaulted
    /// `GraphicsMode`: a headless VM's spec omits the key entirely, keeping it
    /// out of the sync digest.
    @Test func headlessConsoleSpecOmitsGraphicsKey() throws {
        let json = String(decoding: try encodeJSON(ConsoleSpec()), as: UTF8.self)
        #expect(!json.contains("graphics"))
    }

    /// Graphics decoding is strict, like `DesiredVMStatus` and unlike
    /// `VMStatus`: a mode this build does not know must not degrade to "no
    /// display" on a VM the API describes as having one.
    @Test func unknownGraphicsModeFailsDecode() {
        #expect(throws: DecodingError.self) {
            try decodeJSON(ConsoleSpec.self, from: #"{"console":"Pty","serial":"Pty","graphics":"Spice"}"#)
        }
    }

    /// An unknown boot-source case from a newer peer must fail loudly (there
    /// is no tolerant fallback for BootSource) — pin that so a change here is
    /// a deliberate decision, not an accident.
    @Test func unknownBootSourceCaseThrows() throws {
        let spec = VMSpec(cpus: 1, memoryBytes: 1, boot: .disk(firmware: nil))
        var object = try #require(JSONSerialization.jsonObject(with: encodeJSON(spec)) as? [String: Any])
        object["boot"] = ["pxe": [String: String]()]
        let invalid = try JSONSerialization.data(withJSONObject: object)
        do {
            _ = try decodeJSON(VMSpec.self, from: invalid)
            Issue.record("An unknown boot source must fail decoding")
        } catch DecodingError.typeMismatch(_, let context) {
            #expect(context.codingPath.map(\.stringValue) == ["boot"])
        } catch DecodingError.dataCorrupted(let context) {
            #expect(context.codingPath.map(\.stringValue) == ["boot"])
        }
    }
}
