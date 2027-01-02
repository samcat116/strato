import Foundation
import StratoAgentCore
import StratoShared
import Testing

@testable import StratoAgentDomainXML

/// The document a target accepts from a source (STR-13): the guest's hardware
/// unchanged, every host path its own, and nothing that reaches past the VM.
@Suite("Domain XML for live migration")
struct DomainMigrationXMLTests {
    @Test("Only the named writable local file is copied alongside RBD and the seed")
    func localCopy() throws {
        let id = UUID()
        let volume = VolumeSpec(
            volumeId: id, deviceName: .disk(1), attachment: .file(path: "/managed/disk", format: .qcow2))
        let xml = """
            <domain><devices>
              <disk type="network" device="disk"><source protocol="rbd"/></disk>
              <disk type="file" device="disk"><readonly/><source file="/seed"/></disk>
              <disk type="file" device="disk">
                <driver name="qemu" type="qcow2"/><source file="/managed/disk"/>
                <serial>vol-\(id.uuidString.lowercased())</serial><target dev="vdb" bus="virtio"/>
              </disk>
            </devices></domain>
            """
        #expect(try DomainMigrationXML.copyTarget(in: xml, volume: volume) == "vdb")
        for extra in ["<mirror/>", "<backingStore><source file='/other'/></backingStore>", "<readonly/>"] {
            let unsafe = xml.replacingOccurrences(of: "<serial>", with: extra + "<serial>")
            #expect(throws: DomainMigrationXMLError.self) {
                try DomainMigrationXML.copyTarget(in: unsafe, volume: volume)
            }
        }
    }

    private static let vmId = DomainXMLBuilderTests.vmId
    private static let sourceDirectory = DomainXMLBuilderTests.vmDirectory
    private static let targetDirectory = "/srv/strato/\(vmId)"
    private static let volumeId = DomainXMLBuilderTests.dataVolumeId
    private static let image = "strato-volume-\(volumeId)"
    private static let firmware = "/usr/share/target/OVMF_CODE.fd"
    private static let taps: Set<String> = ["tap0f9ea1b23c4d", "tap0f9ea1b23c4e", "tap0f9ea1b23c4f"]

    private static func rbd(client: String, image: String = image) -> DiskAttachment {
        .rbd(
            pool: "vms", image: image, namespace: "project", user: "client.\(client)",
            monEndpoints: ["10.0.0.1:3300"], clusterId: UUID(uuidString: "11111111-1111-4111-8111-111111111111")!,
            credentialId: UUID(
                uuidString: client == "source"
                    ? "22222222-2222-4222-8222-222222222222" : "33333333-3333-4333-8333-333333333333")!,
            configPath: "/\(client)/ceph.conf")
    }

    private static func document(graphics: GraphicsMode? = .vnc) throws -> String {
        try DomainXMLBuilder.build(
            DomainXMLBuilderTests.input(
                spec: DomainXMLBuilderTests.spec(
                    maxCpus: 4, maxMemoryBytes: 4 << 30, guestAgentEnabled: true, graphics: graphics),
                disks: [ResolvedDisk(attachment: rbd(client: "source"), bootOrder: 0, volumeId: volumeId)],
                networks: [DomainXMLBuilderTests.primaryNIC, DomainXMLBuilderTests.jumboNIC],
                firmware: .pflash(code: "/usr/share/source/CODE.fd", varsTemplate: "/usr/share/source/VARS.fd"),
                vsockCID: 42))
    }

    private static func destination(
        image: String = image, firmware: String? = firmware, vsockCID: UInt32? = 77, taps: Set<String> = taps,
        vmId: String = vmId
    ) -> DomainMigrationXML.Destination {
        .init(
            vmId: vmId, sourceVMDirectory: sourceDirectory, vmDirectory: targetDirectory, firmwareCodePath: firmware,
            vsockCID: vsockCID, attachments: [volumeId.uppercased(): rbd(client: "target", image: image)],
            tapInterfaces: taps)
    }

    @Test("Every host-specific name becomes the target's, and the hardware stays as it was")
    func retargets() throws {
        let original = try Self.document()
        let moved = try DomainMigrationXML.retargeting(original, to: Self.destination())

        for leftover in [Self.sourceDirectory, "/usr/share/source", "22222222-2222", "/source/ceph.conf"] {
            #expect(!moved.contains(leftover), "\(leftover) belongs to the source")
        }
        for expected in ["\(Self.targetDirectory)/nvram.fd", Self.firmware, "address=\"77\"", "33333333-3333"] {
            #expect(moved.contains(expected) || moved.contains(expected.replacingOccurrences(of: "\"", with: "'")))
        }
        // The guest-visible parts, compared as parsed documents.
        let (before, after) = (try DomainXMLNode.parse(original), try DomainXMLNode.parse(moved))
        for name in ["name", "uuid", "memory", "maxMemory", "vcpu", "cpu", "features", "clock"] {
            #expect(before.child(named: name)?.render() == after.child(named: name)?.render(), "\(name)")
        }
        func devices(_ domain: DomainXMLNode) -> [String] {
            (domain.child(named: "devices")?.children ?? []).map(\.name).filter { $0 != "emulator" }
        }
        #expect(devices(before) == devices(after))
    }

    @Test("Only a guest on its host's own CPU depends on what else that CPU can do")
    func hostCPU() throws {
        func document(_ type: VMCPUType) throws -> String {
            let cpu = try DomainCPU.xml(for: type, architecture: .x86_64, accelerator: .kvm, basis: .amd)
            return "<domain type='kvm'><name>vm</name>\(cpu)</domain>"
        }
        #expect(try DomainMigrationXML.usesHostCPU(document(.host)))
        #expect(try !DomainMigrationXML.usesHostCPU(document(.portable(.v3))))
        #expect(try !DomainMigrationXML.usesHostCPU(document(.model("EPYC-Rome"))))
        // A document that doesn't say gets the careful answer.
        #expect(try DomainMigrationXML.usesHostCPU("<domain type='kvm'><name>vm</name></domain>"))
    }

    @Test("Rewriting for the same host twice changes nothing the second time")
    func idempotent() throws {
        let once = try DomainMigrationXML.retargeting(Self.document(), to: Self.destination())
        #expect(try DomainMigrationXML.retargeting(once, to: Self.destination()) == once)
    }

    @Test("What libvirt adds to a running domain is accepted and dropped where it names the source")
    func runtimeAdditions() throws {
        let live = try Self.document()
            .replacingOccurrences(of: "<devices>", with: "<seclabel type='dynamic' model='dac'/><devices>")
            .replacingOccurrences(
                of: "<devices>", with: "<devices><emulator>/usr/libexec/source-qemu</emulator>"
            )
            .replacingOccurrences(of: "<domain type", with: "<domain id='7' type")
        let moved = try DomainMigrationXML.retargeting(live, to: Self.destination())
        #expect(!moved.contains("seclabel"))
        #expect(!moved.contains("source-qemu"))
        #expect(try DomainXMLNode.parse(moved).attribute("id") == nil)
    }

    @Test(
        "A document that reaches for anything outside the VM is refused",
        arguments: [
            ("<devices>", "<devices><hostdev mode='subsystem' type='pci'/>"),
            ("<devices>", "<devices><filesystem type='mount'><source dir='/'/></filesystem>"),
            ("<devices>", "<devices><disk type='file' device='disk'><source file='/etc/shadow'/></disk>"),
            ("<devices>", "<devices><disk type='block' device='disk'><source dev='/dev/sda'/></disk>"),
            ("<devices>", "<devices><disk type='file' device='cdrom'><source file='/etc/shadow'/></disk>"),
            ("<devices>", "<devices><serial type='file'><source path='/etc/cron.d/x'/></serial>"),
            ("<devices>", "<devices><serial type='tcp'><source mode='bind' host='::' service='1'/></serial>"),
            ("<devices>", "<devices><channel type='unix'><source mode='bind' path='/run/x.sock'/></channel>"),
            ("<devices>", "<devices><interface type='bridge'><source bridge='br-ex'/></interface>"),
            ("<devices>", "<devices><graphics type='vnc' port='5900' listen='0.0.0.0'/>"),
            ("<devices>", "<devices><input type='passthrough'/>"),
            ("<devices>", "<devices><rng model='virtio'><backend model='random'>/dev/sda</backend></rng>"),
            ("<devices>", "<qemu:commandline/><devices>"),
            ("<os>", "<sysinfo type='fwcfg'><entry name='x' file='/etc/shadow'/></sysinfo><os>"),
            ("<os>", "<os><kernel>/etc/shadow</kernel>"),
            ("<os>", "<os><init>/bin/sh</init>"),
            ("\(sourceDirectory)/serial.sock", "\(sourceDirectory)/../other/serial.sock"),
            ("\(sourceDirectory)/nvram.fd", "/var/lib/strato/vms/other/nvram.fd"),
        ])
    func refusesReachingOut(find: String, replacement: String) throws {
        let original = try Self.document()
        let tampered = original.replacingOccurrences(of: find, with: replacement)
        try #require(tampered != original, "the fixture no longer contains \(find)")
        #expect(throws: (any Error).self) {
            try DomainMigrationXML.retargeting(tampered, to: Self.destination())
        }
    }

    @Test("A document for another VM, or for volumes, devices or firmware this host did not prepare, is refused")
    func refusesMismatches() throws {
        let original = try Self.document()
        let other = "7f9ea1b2-3c4d-4e5f-8a9b-0c1d2e3f4a5b"
        let destinations = [
            Self.destination(vmId: other), Self.destination(image: "strato-volume-other"),
            Self.destination(firmware: nil), Self.destination(vsockCID: nil),
            Self.destination(taps: ["tap0f9ea1b23c4d"]),
        ]
        for destination in destinations {
            #expect(throws: DomainMigrationXMLError.self) {
                try DomainMigrationXML.retargeting(original, to: destination)
            }
        }
        // The name alone is not the VM: libvirt goes by the UUID.
        let swapped = original.replacingOccurrences(of: "<uuid>\(Self.vmId)", with: "<uuid>\(other)")
        try #require(swapped != original)
        #expect(throws: DomainMigrationXMLError.self) {
            try DomainMigrationXML.retargeting(swapped, to: Self.destination())
        }
    }

    @Test("A writable local disk must match the image prepared on the target")
    func requiresPreparedLocalDisk() throws {
        let file = DiskAttachment.file(path: "/managed/disk", format: .qcow2)
        let local = try DomainXMLBuilder.build(
            DomainXMLBuilderTests.input(
                spec: DomainXMLBuilderTests.spec(),
                disks: [ResolvedDisk(attachment: file, bootOrder: 0, volumeId: Self.volumeId)]))

        func prepared(_ attachment: DiskAttachment) -> DomainMigrationXML.Destination {
            .init(
                vmId: Self.vmId, sourceVMDirectory: Self.sourceDirectory, vmDirectory: Self.targetDirectory,
                firmwareCodePath: nil, vsockCID: nil, attachments: [Self.volumeId: attachment], tapInterfaces: Self.taps
            )
        }

        let moved = try DomainMigrationXML.retargeting(local, to: prepared(file))
        #expect(moved.contains("/managed/disk"))
        for destination in [
            Self.destination(), prepared(.file(path: "/managed/other", format: .qcow2)),
            prepared(.file(path: "/managed/disk", format: .raw)),
        ] {
            #expect(throws: DomainMigrationXMLError.refused("a local disk is not the image this host prepared")) {
                try DomainMigrationXML.retargeting(local, to: destination)
            }
        }
    }
}
