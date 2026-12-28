import Testing
import Vapor
import StratoShared
@testable import App

/// Canonical test fixture: even the compact builder tests exercise the same
/// managed boot-volume path production uses. There is intentionally no
/// path-only VMSpec helper.
private extension VMSpecBuilder {
    static func testBootVolume(for vm: VM) -> Volume {
        if vm.id == nil { vm.id = UUID() }
        let volume = Volume(
            id: UUID(uuidString: "00000000-0000-4000-8000-000000000001")!,
            name: "boot", description: "", projectID: vm.$project.id,
            environment: vm.environment, size: vm.disk, format: .qcow2,
            volumeType: .boot, status: .attached, createdByID: UUID())
        volume.$vm.id = vm.id!
        volume.deviceName = VolumeDeviceName.disk(0).rawValue
        volume.bootOrder = 0
        volume.readonly = false
        volume.generation = 1
        volume.observedGeneration = 1
        return volume
    }

    static func buildVMSpec(
        from vm: VM, image: Image, networkInterfaces: [VMNetworkInterface],
        networks: [UUID: LogicalNetwork] = [:]
    ) -> VMSpec {
        let boot = testBootVolume(for: vm)
        return try! buildVMSpec(
            from: vm, image: image, volumes: [boot], networkInterfaces: networkInterfaces,
            diskAttachmentsByVolumeID: [
                boot.id!: .file(
                    path: "/var/lib/strato/volumes/boot/volume.qcow2", format: .qcow2)
            ],
            networks: networks)
    }

    static func buildCanonicalVMSpec(
        from vm: VM, image: Image?, volumes: [Volume], networkInterfaces: [VMNetworkInterface],
        diskAttachmentsByVolumeID: [UUID: DiskAttachment] = [:],
        networks: [UUID: LogicalNetwork] = [:],
        securityGroupsByInterface: [UUID: [UUID]] = [:],
        siteResolverCapable: Bool? = true
    ) -> VMSpec {
        let boot = testBootVolume(for: vm)
        var attachments = diskAttachmentsByVolumeID
        attachments[boot.id!] = .file(
            path: "/var/lib/strato/volumes/boot/volume.qcow2", format: .qcow2)
        return try! buildVMSpec(
            from: vm, image: image, volumes: [boot] + volumes,
            networkInterfaces: networkInterfaces, diskAttachmentsByVolumeID: attachments,
            networks: networks, securityGroupsByInterface: securityGroupsByInterface,
            siteResolverCapable: siteResolverCapable)
    }
}

@Suite("VMSpecBuilder Tests", .serialized)
struct VMSpecBuilderTests {

    // MARK: - Test Data Helpers

    func createTestImage(
        defaultCpu: Int? = nil,
        defaultMemory: Int64? = nil,
        defaultCmdline: String? = nil
    ) -> Image {
        return Image(
            name: "test-image",
            description: "Test image",
            projectID: UUID(),
            uploadedByID: UUID(),
            defaultCpu: defaultCpu,
            defaultMemory: defaultMemory,
            defaultCmdline: defaultCmdline
        )
    }

    func createTestVM(
        cpu: Int = 2,
        maxCpu: Int = 4,
        memory: Int64 = 2048,
        disk: Int64 = 20000,
        hugepages: Bool = false,
        sharedMemory: Bool = false,
        consoleMode: ConsoleMode = .pty,
        serialMode: ConsoleMode = .pty,
        kernelPath: String? = nil,
        initramfsPath: String? = nil,
        firmwarePath: String? = nil,
        cmdline: String? = nil
    ) -> VM {
        let vm = VM(
            name: "test-vm",
            description: "Test VM",
            image: "test-image",
            projectID: UUID(),
            environment: "test",
            cpu: cpu,
            memory: memory,
            disk: disk,
            maxCpu: maxCpu
        )
        vm.hugepages = hugepages
        vm.sharedMemory = sharedMemory
        vm.consoleMode = consoleMode
        vm.serialMode = serialMode
        vm.kernelPath = kernelPath
        vm.initramfsPath = initramfsPath
        vm.firmwarePath = firmwarePath
        vm.cmdline = cmdline
        return vm
    }

    func createTestInterface(
        logicalNetworkID: UUID = UUID(),
        macAddress: String = "52:54:00:12:34:56",
        ipAddress: String? = "192.168.1.10",
        netmask: String? = "255.255.255.0",
        gateway: String? = nil,
        mtu: Int? = nil,
        deviceName: String = "net0",
        orderIndex: Int = 0
    ) -> VMNetworkInterface {
        let interface = VMNetworkInterface(
            id: UUID(),
            vmID: UUID(),
            logicalNetworkID: logicalNetworkID,
            macAddress: macAddress,
            mtu: mtu,
            deviceName: deviceName,
            orderIndex: orderIndex
        )
        // Addressing lives in per-family child rows now; mirror what the
        // create path persists (an ipv4 row when IPAM allocated one).
        if let ipAddress {
            let prefix = netmask.flatMap { StratoShared.IPv4Address($0)?.prefixLength } ?? 24
            interface.$addresses.value = [
                VMInterfaceAddress(
                    interfaceID: interface.id!,
                    logicalNetworkID: logicalNetworkID,
                    family: .ipv4,
                    address: ipAddress,
                    prefixLength: prefix,
                    gateway: gateway
                )
            ]
        } else {
            interface.$addresses.value = []
        }
        return interface
    }

    /// The network index `networkSpecs` renders a NIC through. Since issue #765
    /// a NIC references its network by id, so the builder needs the row itself —
    /// there is no name to fall back on.
    func networkIndex(
        for interface: VMNetworkInterface,
        name: String = "default",
        subnet: String = "192.168.1.0/24",
        gateway: String? = "192.168.1.1",
        dhcpEnabled: Bool = false,
        dnsServers: [String] = [],
        domainName: String? = nil,
        leaseTime: Int? = nil
    ) -> [UUID: LogicalNetwork] {
        let network = LogicalNetwork(
            id: interface.logicalNetworkID,
            name: name,
            subnet: subnet,
            gateway: gateway,
            projectID: UUID(),
            dhcpEnabled: dhcpEnabled,
            dnsServers: dnsServers,
            domainName: domainName,
            leaseTime: leaseTime,
            siteID: UUID()
        )
        return [interface.logicalNetworkID: network]
    }

    struct TestAbort: Error {}

    /// Unwraps a direct-kernel boot source or fails the test.
    func directKernel(
        _ spec: VMSpec,
        sourceLocation: SourceLocation = #_sourceLocation
    ) throws -> (kernel: String, initramfs: String?, cmdline: String?) {
        guard case .directKernel(let boot) = spec.boot.value else {
            Issue.record("Expected direct kernel boot, got \(spec.boot)", sourceLocation: sourceLocation)
            throw TestAbort()
        }
        return (boot.kernel, boot.hasInitramfs ? boot.initramfs : nil, boot.hasCmdline ? boot.cmdline : nil)
    }

    // MARK: - Resource Configuration Tests

    @Test("VMSpecBuilder carries the VM's disk requirement on both build paths")
    func testDiskBytes() throws {
        let image = createTestImage()
        let vm = createTestVM(disk: 10_737_418_240)

        let spec = VMSpecBuilder.buildVMSpec(from: vm, image: image, networkInterfaces: [])
        #expect(spec.diskBytes == 10_737_418_240)

        let specWithVolumes = VMSpecBuilder.buildCanonicalVMSpec(
            from: vm, image: image, volumes: [], networkInterfaces: [])
        #expect(specWithVolumes.diskBytes == 10_737_418_240)
    }

    @Test("VMSpecBuilder always names the CPU type, also when it is the host's own")
    func cpuType() throws {
        let vm = createTestVM()
        #expect(vm.cpuType == .host)
        func spec() -> VMSpec {
            VMSpecBuilder.buildVMSpec(from: vm, image: createTestImage(), networkInterfaces: [])
        }
        #expect(spec().hasCpuType && spec().cpuType == "host")
        vm.cpuType = .portable(.v3)
        #expect(spec().requestedCPUType == .portable(.v3))
    }

    // MARK: - Boot Source Tests

    @Test("VMSpecBuilder uses VM boot paths")
    func testVMBootPaths() throws {
        let image = createTestImage()
        let vm = createTestVM(
            kernelPath: "/vm/kernel",
            initramfsPath: "/vm/initramfs",
            firmwarePath: "/vm/firmware",
            cmdline: "vm cmdline"
        )

        let spec = VMSpecBuilder.buildVMSpec(from: vm, image: image, networkInterfaces: [])
        let boot = try directKernel(spec)

        #expect(boot.kernel == "/vm/kernel")
        #expect(boot.initramfs == "/vm/initramfs")
        #expect(boot.cmdline == "vm cmdline console=tty0 console=ttyS0,115200 console=ttyAMA0,115200 console=hvc0")
    }

    @Test("The control plane normalizes a supplied serial baud rate without appending another ttyS0")
    func explicitBaudRate() throws {
        let vm = createTestVM(kernelPath: "/vm/kernel", cmdline: "quiet console=ttyS0,9600")
        let spec = VMSpecBuilder.buildVMSpec(from: vm, image: createTestImage(), networkInterfaces: [])
        let boot = try directKernel(spec)
        #expect(boot.cmdline == "quiet console=ttyS0,115200 console=tty0 console=ttyAMA0,115200 console=hvc0")
    }

    @Test("VMSpecBuilder falls back to image cmdline when the VM has none")
    func testImageCmdlineFallback() throws {
        let image = createTestImage(defaultCmdline: "image cmdline")
        let vm = createTestVM(kernelPath: "/vm/kernel", cmdline: nil)

        let spec = VMSpecBuilder.buildVMSpec(from: vm, image: image, networkInterfaces: [])
        let boot = try directKernel(spec)

        #expect(boot.kernel == "/vm/kernel")
        #expect(
            boot.cmdline == "image cmdline console=tty0 console=ttyS0,115200 console=ttyAMA0,115200 console=hvc0")
    }

    @Test("A Firecracker VM's cmdline reaches the agent without a kernel path")
    func testFirecrackerCmdline() throws {
        let image = createTestImage(defaultCmdline: "console=ttyS0 image=1")
        let vm = createTestVM(kernelPath: nil, cmdline: " console=ttyS0 vm=1\n")
        vm.hypervisorType = .firecracker

        let own = try directKernel(VMSpecBuilder.buildVMSpec(from: vm, image: image, networkInterfaces: []))
        #expect(own.kernel == "")
        #expect(own.initramfs == nil)
        #expect(own.cmdline == "console=ttyS0 vm=1")

        vm.cmdline = nil
        let inherited = try directKernel(VMSpecBuilder.buildVMSpec(from: vm, image: image, networkInterfaces: []))
        #expect(inherited.cmdline == "console=ttyS0 image=1")
    }

    @Test("A cmdline changes nothing where there is no kernel to pass it to")
    func testCmdlineWithoutDirectKernel() throws {
        let vm = createTestVM(kernelPath: nil, cmdline: "quiet")
        let qemu = VMSpecBuilder.buildVMSpec(from: vm, image: createTestImage(), networkInterfaces: [])
        #expect(qemu.boot == .disk(firmware: vm.firmwarePath))

        vm.hypervisorType = .firecracker
        vm.cmdline = nil
        let firecracker = VMSpecBuilder.buildVMSpec(from: vm, image: createTestImage(), networkInterfaces: [])
        #expect(firecracker.boot == .disk(firmware: vm.firmwarePath))
    }

    @Test("VMSpecBuilder handles missing optional boot paths")
    func testMissingOptionalPaths() throws {
        let image = createTestImage()
        let vm = createTestVM(
            kernelPath: "/vm/kernel",
            initramfsPath: nil,
            firmwarePath: nil,
            cmdline: "cmdline"
        )

        let spec = VMSpecBuilder.buildVMSpec(from: vm, image: image, networkInterfaces: [])
        let boot = try directKernel(spec)

        #expect(boot.kernel == "/vm/kernel")
        #expect(boot.initramfs == nil)
        #expect(boot.cmdline == "cmdline console=tty0 console=ttyS0,115200 console=ttyAMA0,115200 console=hvc0")
    }

    @Test("VMSpecBuilder falls back to firmware boot when no kernel is specified")
    func testFirmwareBootWithoutKernel() throws {
        let image = createTestImage()
        let vm = createTestVM(kernelPath: nil, firmwarePath: "/vm/firmware")

        let spec = VMSpecBuilder.buildVMSpec(from: vm, image: image, networkInterfaces: [])

        guard case .disk(let disk) = spec.boot.value else {
            Issue.record("Expected disk (firmware) boot, got \(spec.boot)")
            return
        }
        #expect(disk.hasFirmware && disk.firmware == "/vm/firmware")
    }

    // MARK: - Volume Tests

    @Test("VMSpecBuilder carries a managed boot volume identity")
    func testVolumeConfiguration() throws {
        let image = createTestImage()
        let vm = createTestVM()

        let spec = VMSpecBuilder.buildVMSpec(from: vm, image: image, networkInterfaces: [])

        #expect(spec.volumes.values.count == 1)
        #expect(
            spec.volumes.values.first?.attachment
                == .file(path: "/var/lib/strato/volumes/boot/volume.qcow2", format: .qcow2))
        #expect(spec.volumes.values.first?.readonly == false)
        #expect(spec.volumes.values.first?.deviceName == "disk0")
        #expect(spec.volumes.values.first?.volumeID == "00000000-0000-4000-8000-000000000001")
    }

    /// An attached volume, as `volumeSpecs` sees it after `.with(\.$volumes)`.
    /// Filtered on the *desired* attachment since STR-148, so the VM binding —
    /// not the observed status — is what puts it in the spec.
    private func attachedVolume(id: UUID, deviceName: String?, bootOrder: Int?) -> Volume {
        let volume = Volume(
            id: id, name: "v-\(id.uuidString.prefix(4))", description: "",
            projectID: UUID(), environment: "development", size: 1 << 30, status: .attached, createdByID: UUID())
        volume.$vm.id = UUID()
        volume.deviceName = deviceName
        volume.bootOrder = bootOrder
        return volume
    }

    private func diskAttachments(for volumes: [Volume]) -> [UUID: DiskAttachment] {
        Dictionary(
            uniqueKeysWithValues: volumes.compactMap { volume in
                volume.id.map {
                    ($0, .file(path: "/var/lib/strato/volumes/\($0).qcow2", format: .qcow2))
                }
            })
    }

    @Test("Volume order is the same whatever order the rows arrive in")
    func testVolumeOrderIsTotal() throws {
        // Two pairs the old comparator left incomparable: equal explicit boot
        // orders, and no boot order at all. `.with(\.$volumes)` has no ORDER BY
        // and `sort` is not stable, so a partial order let two assemblies of the
        // same unchanged VM emit different specs (STR-129).
        let ids = (0..<4).map { _ in UUID() }.sorted { $0.uuidString < $1.uuidString }
        let volumes = [
            attachedVolume(id: ids[0], deviceName: "disk2", bootOrder: 1),
            attachedVolume(id: ids[1], deviceName: "disk1", bootOrder: 1),
            attachedVolume(id: ids[2], deviceName: "disk9", bootOrder: nil),
            attachedVolume(id: ids[3], deviceName: "disk3", bootOrder: nil),
        ]

        let attachments = diskAttachments(for: volumes)
        let forward = try VMSpecBuilder.volumeSpecs(
            from: volumes, diskAttachmentsByVolumeID: attachments
        ).map(\.deviceName)
        let reversed = try VMSpecBuilder.volumeSpecs(
            from: volumes.reversed(), diskAttachmentsByVolumeID: attachments
        ).map(\.deviceName)

        // Explicit boot orders first, then device name inside each tier.
        #expect(forward == ["disk1", "disk2", "disk3", "disk9"])
        #expect(reversed == forward)
    }

    @Test("Volume specs carry the requested QEMU block mode")
    func volumeSpecsCarryBlockMode() throws {
        let volume = attachedVolume(id: UUID(), deviceName: "disk1", bootOrder: 1)
        volume.blockMode = .cachedShared

        let spec = try #require(
            VMSpecBuilder.volumeSpecs(
                from: [volume], diskAttachmentsByVolumeID: diskAttachments(for: [volume])
            ).first)

        #expect(spec.blockMode == .cachedShared)
        #expect(!spec.hasAppliedBlockPolicy)
    }

    @Test("Volumes with identical names and orders still sort deterministically")
    func testVolumeOrderFallsBackToID() throws {
        // Only reachable through data that predates the unique index, but the
        // comparator must still be a total order over it rather than depending
        // on which row Postgres returned first.
        let first = UUID(uuidString: "00000000-0000-0000-0000-00000000000A")!
        let second = UUID(uuidString: "00000000-0000-0000-0000-00000000000B")!
        let volumes = [
            attachedVolume(id: second, deviceName: "disk0", bootOrder: 0),
            attachedVolume(id: first, deviceName: "disk0", bootOrder: 0),
        ]

        let attachments = diskAttachments(for: volumes)
        #expect(
            try VMSpecBuilder.volumeSpecs(
                from: volumes, diskAttachmentsByVolumeID: attachments
            ).map(\.volumeID) == [first.uuidString, second.uuidString])
        #expect(
            try VMSpecBuilder.volumeSpecs(
                from: volumes.reversed(), diskAttachmentsByVolumeID: attachments
            ).map(\.volumeID) == [first.uuidString, second.uuidString])
    }

    @Test("An attached volume with no legal device name fails assembly")
    func testVolumeWithoutALegalNameFails() throws {
        // Unrepresentable under the current schema, but the fallback
        // it replaced synthesized `disk<count>` — a name that could collide with
        // an explicit one on the same VM, and a duplicate device id is what
        // stops the VM booting at all.
        let invalidVolumeID = UUID()
        let volumes = [attachedVolume(id: invalidVolumeID, deviceName: nil, bootOrder: nil)]

        #expect(
            throws: VMSpecBuilder.AssemblyError.invalidAttachmentDeviceName(
                volumeID: invalidVolumeID)
        ) {
            try VMSpecBuilder.volumeSpecs(
                from: volumes, diskAttachmentsByVolumeID: diskAttachments(for: volumes))
        }
    }

    @Test("VMSpecBuilder never omits the managed boot volume")
    func testManagedBootVolumeIsRequired() throws {
        let image = createTestImage()
        let vm = createTestVM()

        let spec = VMSpecBuilder.buildVMSpec(from: vm, image: image, networkInterfaces: [])

        #expect(spec.volumes.values.count == 1)
        #expect(spec.volumes.values[0].hasAttachment)
    }

    // MARK: - Network Tests

    @Test("VMSpecBuilder maps a network interface to a network spec")
    func testNetworkConfiguration() throws {
        let image = createTestImage()
        let vm = createTestVM()
        let interface = createTestInterface(
            macAddress: "52:54:00:12:34:56",
            ipAddress: "192.168.1.10",
            netmask: "255.255.255.0"
        )

        let spec = VMSpecBuilder.buildVMSpec(
            from: vm, image: image, networkInterfaces: [interface],
            networks: networkIndex(for: interface))

        #expect(spec.networks.values.count == 1)
        #expect(spec.networks.values.first?.network == "default")
        #expect(spec.networks.values.first?.networkID == interface.logicalNetworkID.uuidString)
        #expect(spec.networks.values.first?.macAddress == "52:54:00:12:34:56")
        #expect(spec.networks.values.first?.ipAddress == "192.168.1.10")
        #expect(spec.networks.values.first?.netmask == "255.255.255.0")
    }

    @Test("VMSpecBuilder passes the NIC's gateway through to the network spec")
    func testGatewayPassthrough() throws {
        let image = createTestImage()
        let vm = createTestVM()
        let interface = createTestInterface(gateway: "192.168.1.1")

        let spec = VMSpecBuilder.buildVMSpec(
            from: vm, image: image, networkInterfaces: [interface],
            networks: networkIndex(for: interface))

        #expect(spec.networks.values.first?.gateway == "192.168.1.1")
    }

    @Test("networkSpecs populates DHCP/DNS from the matching logical network")
    func testDHCPConfigFromNetwork() throws {
        let interface = createTestInterface()
        let networks = networkIndex(
            for: interface, dhcpEnabled: true, dnsServers: ["1.1.1.1", "8.8.8.8"],
            domainName: "corp.example.com", leaseTime: 7200)

        let specs = VMSpecBuilder.networkSpecs(from: [interface], networks: networks)

        #expect(specs.first?.dhcpEnabled == true)
        #expect(specs.first?.dnsServers.values == ["1.1.1.1", "8.8.8.8"])
        #expect(specs.first?.domainName == "corp.example.com")
        #expect(specs.first?.leaseTime == 7200)
    }

    @Test("networkSpecs emits nothing for a NIC whose network was not loaded")
    func testNICWithoutLoadedNetworkIsSkipped() throws {
        // A NIC's network row is guaranteed by a foreign key, so an absent
        // entry means the caller under-fetched. Emitting a half-configured
        // spec would put the port on the wrong switch (issue #765).
        let interface = createTestInterface()

        let specs = VMSpecBuilder.networkSpecs(from: [interface])

        #expect(specs.isEmpty)
    }

    @Test("VMSpecBuilder does not fabricate an IP when none is assigned")
    func testNoFabricatedIPAddress() throws {
        let image = createTestImage()
        let vm = createTestVM()
        let interface = createTestInterface(ipAddress: nil, netmask: nil)

        let spec = VMSpecBuilder.buildVMSpec(
            from: vm, image: image, networkInterfaces: [interface],
            networks: networkIndex(for: interface))

        #expect(spec.networks.values.first?.hasIpAddress == false)
        #expect(spec.networks.values.first?.hasNetmask == false)
    }

    @Test("VMSpecBuilder orders multiple interfaces by order index, then device name")
    func testMultipleInterfaceOrdering() throws {
        let image = createTestImage()
        let vm = createTestVM()
        let second = createTestInterface(
            macAddress: "52:54:00:00:00:02",
            deviceName: "net1",
            orderIndex: 1
        )
        let first = createTestInterface(
            macAddress: "52:54:00:00:00:01",
            deviceName: "net0",
            orderIndex: 0
        )
        let networks = networkIndex(for: first)
            .merging(networkIndex(for: second, name: "backend")) { current, _ in current }

        // Passed out of order; the builder must sort.
        let spec = VMSpecBuilder.buildVMSpec(
            from: vm, image: image, networkInterfaces: [second, first], networks: networks)

        #expect(spec.networks.values.count == 2)
        #expect(spec.networks.values.first?.macAddress == "52:54:00:00:00:01")
        #expect(spec.networks.values.first?.network == "default")
        #expect(spec.networks.values.last?.macAddress == "52:54:00:00:00:02")
        #expect(spec.networks.values.last?.network == "backend")
    }

    // MARK: - Console Tests

    @Test("VMSpecBuilder carries console and serial mode preferences")
    func testConsoleConfiguration() throws {
        let image = createTestImage()
        let vm = createTestVM(consoleMode: .pty, serialMode: .tty)

        let spec = VMSpecBuilder.buildVMSpec(from: vm, image: image, networkInterfaces: [])

        #expect(spec.hasConsole)
        #expect(spec.console.effectiveGraphics == .headless)
    }

    // MARK: - Image-Based Tests

    @Test("VMSpecBuilder builds firmware-boot spec from image without kernel")
    func testImageBasedSpec() throws {
        let image = createTestImage()
        let vm = createTestVM(kernelPath: nil, firmwarePath: nil)

        let spec = VMSpecBuilder.buildVMSpec(from: vm, image: image, networkInterfaces: [])

        #expect(spec.cpus == 2)
        #expect(spec.maxCpus == 4)
        #expect(spec.sharedMemory == false)
        #expect(spec.hugepages == false)
        #expect(spec.memoryBytes == 2048)
        #expect(spec.volumes.values.count == 1)
        guard case .disk(let disk) = spec.boot.value else {
            Issue.record("Expected disk (firmware) boot, got \(spec.boot)")
            return
        }
        #expect(!disk.hasFirmware)
    }

    @Test("VMSpecBuilder uses image defaults when VM resources are unset")
    func testImageDefaults() throws {
        let image = createTestImage(defaultCpu: 4, defaultMemory: 4096)
        let vm = createTestVM(cpu: 0, maxCpu: 0, memory: 0)

        let spec = VMSpecBuilder.buildVMSpec(from: vm, image: image, networkInterfaces: [])

        #expect(spec.cpus == 4)
        #expect(spec.maxCpus == 4)
        #expect(spec.memoryBytes == 4096)
    }

    // MARK: - Integration Tests

    @Test("VMSpecBuilder creates complete spec with all components")
    func testCompleteSpec() throws {
        let image = createTestImage()
        let vm = createTestVM(
            cpu: 4,
            maxCpu: 8,
            memory: 8192,
            disk: 50000,
            hugepages: true,
            sharedMemory: true,
            kernelPath: "/vm/kernel"
        )
        let interface = createTestInterface(ipAddress: "192.168.1.100")

        let spec = VMSpecBuilder.buildVMSpec(
            from: vm, image: image, networkInterfaces: [interface],
            networks: networkIndex(for: interface))
        let boot = try directKernel(spec)

        #expect(spec.cpus == 4)
        #expect(spec.maxCpus == 8)
        #expect(spec.memoryBytes == 8192)
        #expect(spec.hugepages == true)
        #expect(spec.sharedMemory == true)
        #expect(!spec.volumes.values.isEmpty)
        #expect(!spec.networks.values.isEmpty)
        #expect(!boot.kernel.isEmpty)
    }

    @Test("VMSpecBuilder creates minimal spec without optional components")
    func testMinimalSpec() throws {
        let image = createTestImage()
        let vm = createTestVM()

        let spec = VMSpecBuilder.buildVMSpec(from: vm, image: image, networkInterfaces: [])

        #expect(spec.cpus == 2)
        #expect(spec.memoryBytes == 2048)
        #expect(spec.volumes.values.count == 1)
        #expect(spec.networks.values.isEmpty)
        #expect(!spec.hasUserData)
    }

    @Test("VMSpecBuilder carries cloud-init user data verbatim")
    func testUserDataPassthrough() throws {
        let image = createTestImage()
        let vm = createTestVM()
        let payload = "#cloud-config\npackages:\n  - nginx\nruncmd:\n  - systemctl enable --now nginx\n"
        vm.userData = payload

        let spec = VMSpecBuilder.buildVMSpec(from: vm, image: image, networkInterfaces: [])
        #expect(spec.userData == payload)

        let specWithVolumes = VMSpecBuilder.buildCanonicalVMSpec(
            from: vm, image: image, volumes: [], networkInterfaces: [])
        #expect(specWithVolumes.userData == payload)
    }

    @Test("VMSpecBuilder carries the VM's guest-bootstrap source")
    func testMetadataSourcePassthrough() throws {
        let image = createTestImage()
        let vm = createTestVM()
        vm.metadataSource = .imds

        let spec = VMSpecBuilder.buildVMSpec(from: vm, image: image, networkInterfaces: [])
        #expect(spec.metadataSource == .imds)

        let specWithVolumes = VMSpecBuilder.buildCanonicalVMSpec(
            from: vm, image: image, volumes: [], networkInterfaces: [])
        #expect(specWithVolumes.metadataSource == .imds)
    }

    // MARK: - Machine profile (issue #565)

    @Test("VMSpecBuilder carries the VM's Secure Boot and TPM intent")
    func testMachineProfilePassthrough() throws {
        let image = createTestImage()
        let vm = createTestVM()
        vm.secureBoot = true
        vm.tpmEnabled = true

        let spec = VMSpecBuilder.buildVMSpec(from: vm, image: image, networkInterfaces: [])
        #expect(spec.machine.secureBoot == true)
        #expect(spec.machine.tpm == true)

        let specWithVolumes = VMSpecBuilder.buildCanonicalVMSpec(
            from: vm, image: image, volumes: [], networkInterfaces: [])
        #expect(specWithVolumes.machine.secureBoot == true)
        #expect(specWithVolumes.machine.tpm == true)
    }

    @Test("A VM with no machine features sends the default profile, not garbage")
    func testDefaultMachineProfile() throws {
        let image = createTestImage()
        let vm = createTestVM()

        let spec = VMSpecBuilder.buildVMSpec(from: vm, image: image, networkInterfaces: [])
        #expect(spec.effectiveMachine == .default)
        #expect(spec.machine.secureBoot == false)
        #expect(spec.machine.tpm == false)
    }

    // MARK: - Graphics console (issue #566)

    @Test("VMSpecBuilder carries the Strato guest-agent opt-in")
    func testGuestAgentPassthrough() throws {
        let image = createTestImage()
        let vm = createTestVM()
        vm.guestAgentEnabled = true

        let spec = VMSpecBuilder.buildVMSpec(from: vm, image: image, networkInterfaces: [])
        #expect(spec.guestAgentEnabled)

        let specWithVolumes = VMSpecBuilder.buildCanonicalVMSpec(
            from: vm, image: image, volumes: [], networkInterfaces: [])
        #expect(specWithVolumes.guestAgentEnabled)
    }

    @Test("VMSpecBuilder carries the VM's identity daemon setting")
    func testGuestIdentityPassthrough() throws {
        let vm = createTestVM()
        #expect(
            !VMSpecBuilder.buildVMSpec(from: vm, image: createTestImage(), networkInterfaces: []).guestIdentityEnabled)
        vm.guestIdentityEnabled = true
        let spec = VMSpecBuilder.buildVMSpec(from: vm, image: createTestImage(), networkInterfaces: [])
        #expect(spec.guestIdentityEnabled)
        #expect(!spec.guestAgentEnabled)
    }

    @Test("VMSpecBuilder carries the VM's graphics console intent")
    func testGraphicsConsolePassthrough() throws {
        let image = createTestImage()
        let vm = createTestVM()
        vm.graphicsConsole = true

        let spec = VMSpecBuilder.buildVMSpec(from: vm, image: image, networkInterfaces: [])
        #expect(spec.console.graphics == .vnc)
        #expect(spec.console.effectiveGraphics == .vnc)

        let specWithVolumes = VMSpecBuilder.buildCanonicalVMSpec(
            from: vm, image: image, volumes: [], networkInterfaces: [])
        #expect(specWithVolumes.console.graphics == .vnc)
    }

    /// The default is headless, and it reaches the agent as an *absent* field
    /// rather than an explicit `None`. That is what makes a headless VM's spec
    /// byte-identical to what a pre-v23 agent already receives — the invariant
    /// the whole v23 gating story rests on — so asserting it here is what stops
    /// the production path from quietly drifting away from the claim.
    @Test("A headless VM's spec omits the graphics key entirely")
    func testHeadlessOmitsGraphics() throws {
        let image = createTestImage()
        let vm = createTestVM()

        for spec in [
            VMSpecBuilder.buildVMSpec(from: vm, image: image, networkInterfaces: []),
            VMSpecBuilder.buildCanonicalVMSpec(from: vm, image: image, volumes: [], networkInterfaces: []),
        ] {
            #expect(!spec.hasConsole || !spec.console.hasGraphics)
            #expect(spec.console.effectiveGraphics == .headless)

            let json = String(decoding: try WireProtocol.makeEncoder().encode(spec), as: UTF8.self)
            #expect(!json.contains("graphics"))
        }
    }
}

@Suite("VM create user-data validation")
struct VMUserDataValidationTests {
    @Test("nil and blank normalize to nil")
    func blankNormalizesToNil() throws {
        #expect(try VMController.validatedUserData(nil) == nil)
        #expect(try VMController.validatedUserData("") == nil)
        #expect(try VMController.validatedUserData("  \n\t ") == nil)
    }

    @Test("recognized formats pass through verbatim")
    func recognizedFormatsPass() throws {
        let cloudConfig = "#cloud-config\npackages: [nginx]\n"
        #expect(try VMController.validatedUserData(cloudConfig) == cloudConfig)
        let script = "#!/bin/bash\necho hello > /root/hello.txt\n"
        #expect(try VMController.validatedUserData(script) == script)
        let mime = "Content-Type: multipart/mixed; boundary=\"b\"\nMIME-Version: 1.0\n\n--b--\n"
        #expect(try VMController.validatedUserData(mime) == mime)
    }

    @Test("payload without a cloud-init header is rejected")
    func missingHeaderRejected() {
        #expect(throws: Abort.self) {
            _ = try VMController.validatedUserData("echo missing shebang\n")
        }
    }

    @Test("oversized payload is rejected")
    func oversizedRejected() {
        let big = "#cloud-config\n" + String(repeating: "a", count: CloudInitUserDataFormat.maxBytes)
        #expect(throws: Abort.self) {
            _ = try VMController.validatedUserData(big)
        }
    }
}
