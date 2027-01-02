import Foundation
import StratoAgentKit
import StratoShared

public enum DomainMigrationXMLError: Error, LocalizedError, Equatable {
    case refused(String)

    public var errorDescription: String? {
        switch self {
        case .refused(let reason): return "the VM's definition cannot move to this host: \(reason)"
        }
    }
}

/// Rewrites a running domain's document for the host it is about to move to
/// (STR-13).
///
/// The hardware the guest sees has to stay exactly as it is: libvirt compares
/// the two documents and refuses a migration that would change it. What may
/// differ is everything that names a resource of *this host*: the VM's own
/// directory, the firmware image, the vsock context ID and the way a Ceph image
/// is reached. This edits those and nothing else, for the reason
/// `DomainRedefinition` gives: rebuilding the document from the spec would have
/// to rediscover everything libvirt has decided since the VM was created.
///
/// The document comes from another host, so it is also checked: it may only
/// contain what `DomainXMLBuilder` emits and libvirt adds to that, and may only
/// name this VM's own files, volumes and network devices. A compromised host
/// that is allowed to send one VM here must not be able to open anything else.
public enum DomainMigrationXML {
    /// The receiving host's names for the things the document points at.
    public struct Destination: Sendable {
        public let vmId: String
        public let sourceVMDirectory: String
        public let vmDirectory: String
        /// The firmware executable on the receiving host. Required when the
        /// document names one.
        public let firmwareCodePath: String?
        /// Required when the document carries a vsock device.
        public let vsockCID: UInt32?
        /// How the receiving host reaches each managed volume, by volume id.
        public let attachments: [String: DiskAttachment]
        /// The TAP devices this host prepared for the VM.
        public let tapInterfaces: Set<String>

        public init(
            vmId: String, sourceVMDirectory: String, vmDirectory: String, firmwareCodePath: String?,
            vsockCID: UInt32?, attachments: [String: DiskAttachment], tapInterfaces: Set<String>
        ) {
            self.vmId = vmId
            self.tapInterfaces = tapInterfaces
            self.sourceVMDirectory = sourceVMDirectory
            self.vmDirectory = vmDirectory
            self.firmwareCodePath = firmwareCodePath
            self.vsockCID = vsockCID
            self.attachments = Dictionary(
                attachments.map { ($0.key.lowercased(), $0.value) }, uniquingKeysWith: { _, last in last })
        }
    }

    /// Only a single managed writable virtio file may be mirrored. Neither
    /// the peer's file name nor the guest device index selects the volume.
    public static func copyTarget(in xml: String, volume: VolumeSpec, vmId: String? = nil) throws -> String {
        let domain = try DomainXMLNode.parse(xml)
        if let vmId { try checkIdentity(domain, vmId: vmId) }
        guard let devices = domain.child(named: "devices"),
            case .file(let expected) = volume.attachment.value
        else { throw refusal("the local disk is missing") }
        var result: String?
        for disk in devices.children where disk.name == "disk" {
            guard disk.child(named: "mirror") == nil, disk.child(named: "dataStore") == nil,
                disk.child(named: "backingStore")?.children.isEmpty ?? true
            else { throw refusal("disk job or backing chain in progress") }
            if disk.attribute("type") == "network" || disk.child(named: "readonly") != nil { continue }
            try check(disk, allows: diskElements)
            guard result == nil, disk.attribute("device") == "disk", disk.attribute("type") == "file",
                disk.children.filter({ $0.name == "source" }).count == 1,
                disk.child(named: "source")?.attribute("file") == expected.path,
                disk.child(named: "source")?.children.isEmpty == true,
                disk.child(named: "serial")?.text?.lowercased()
                    == QEMUDiskIdentity.deviceID(volumeId: volume.volumeID).lowercased(),
                disk.child(named: "driver")?.attribute("name") == "qemu",
                disk.child(named: "driver")?.attribute("type") == expected.format.protocolValue,
                disk.child(named: "target")?.attribute("bus") == "virtio",
                let name = disk.child(named: "target")?.attribute("dev"),
                name.hasPrefix("vd"), name.count > 2,
                name.dropFirst(2).allSatisfy({ $0.isASCII && $0.isLowercase })
            else { throw refusal("unexpected writable local disk") }
            result = name
        }
        guard let result else { throw refusal("missing local disk") }
        return result
    }

    /// Whether the guest runs on its host's own CPU. It may then be using
    /// anything that CPU can do. Of any other CPU, libvirt knows every feature,
    /// and it refuses the guest on a host that lacks one.
    public static func usesHostCPU(_ xml: String) throws -> Bool {
        try DomainXMLNode.parse(xml).child(named: "cpu")?.attribute("mode") != "custom"
    }

    public static func retargeting(_ xml: String, to destination: Destination) throws -> String {
        var domain = try DomainXMLNode.parse(xml)
        guard domain.name == "domain" else { throw refusal("it is not a domain document") }
        try checkIdentity(domain, vmId: destination.vmId)
        try check(domain, allows: domainElements)

        // A runtime id belongs to the process on the source, and labels and the
        // emulator's path are the receiving libvirt's to choose.
        domain.removeAttribute("id")
        domain.removeChildren(named: "seclabel")
        movePaths(
            in: &domain, from: directoryPrefix(destination.sourceVMDirectory),
            to: directoryPrefix(destination.vmDirectory))

        if let sysinfo = domain.child(named: "sysinfo"), sysinfo.attribute("type") != "smbios" {
            throw refusal("it passes host files to the guest's firmware")
        }
        try edit(&domain, "os") { try retarget(os: &$0, destination) }
        try edit(&domain, "devices") { devices in
            try check(devices, allows: deviceElements)
            devices.removeChildren(named: "emulator")
            for index in devices.children.indices {
                var device = devices.children[index]
                try retarget(device: &device, destination)
                devices.editChild(at: index) { $0 = device }
            }
        }
        return domain.render()
    }

    // MARK: - What the document may contain

    private static let domainElements: Set<String> = [
        "name", "uuid", "genid", "title", "description", "metadata", "maxMemory", "memory", "currentMemory", "memtune",
        "vcpu", "vcpus", "iothreads", "cputune", "resource", "sysinfo", "os", "features", "cpu", "clock", "on_poweroff",
        "on_reboot", "on_crash", "on_lockfailure", "pm", "devices", "seclabel",
    ]
    private static let osElements: Set<String> = [
        "type", "firmware", "loader", "nvram", "boot", "bootmenu", "bios", "smbios",
    ]
    private static let deviceElements: Set<String> = [
        "emulator", "disk", "controller", "interface", "serial", "console", "channel", "graphics", "audio", "video",
        "input", "memballoon", "memory", "vsock", "watchdog",
    ]
    private static let diskElements: Set<String> = [
        "driver", "source", "auth", "target", "iotune", "readonly", "serial", "boot", "alias", "address",
        "backingStore",
    ]
    private static let interfaceElements: Set<String> = [
        "mac", "target", "model", "driver", "mtu", "link", "boot", "alias", "address",
    ]

    private static func refusal(_ reason: String) -> DomainMigrationXMLError { .refused(reason) }

    private static func check(_ node: DomainXMLNode, allows names: Set<String>) throws {
        guard let stranger = node.children.first(where: { !names.contains($0.name) }) else { return }
        throw refusal("<\(node.name)> contains <\(stranger.name)>, which Strato does not use")
    }

    private static func checkIdentity(_ domain: DomainXMLNode, vmId: String) throws {
        guard domain.child(named: "name")?.text == vmId else { throw refusal("it describes a different VM") }
        if let uuid = UUID(uuidString: vmId) {
            guard domain.child(named: "uuid")?.text.flatMap(UUID.init(uuidString:)) == uuid else {
                throw refusal("it carries a different VM's UUID")
            }
        }
    }

    /// `editChild` for an edit that can fail.
    private static func edit(
        _ node: inout DomainXMLNode, _ name: String, _ body: (inout DomainXMLNode) throws -> Void
    ) throws {
        guard let index = node.firstIndex(ofChildNamed: name) else { return }
        var child = node.children[index]
        try body(&child)
        node.editChild(at: index) { $0 = child }
    }

    // MARK: - Rewriting

    private static func retarget(os: inout DomainXMLNode, _ destination: Destination) throws {
        try check(os, allows: osElements)
        if os.child(named: "loader") != nil {
            guard let firmware = destination.firmwareCodePath else {
                throw refusal("this host has no firmware image to match the guest's")
            }
            os.editChild(named: "loader") { $0.setText(firmware) }
        }
        guard let nvram = os.child(named: "nvram") else { return }
        guard nvram.text == VMDirectoryLayout.nvram(vmDirectory: destination.vmDirectory), nvram.children.isEmpty else {
            throw refusal("its UEFI variable store is not in the VM's directory")
        }
        // A template is only read to create a store that does not exist, and it
        // names a file of the source host.
        os.editChild(named: "nvram") {
            $0.removeAttribute("template")
            $0.removeAttribute("templateFormat")
        }
    }

    private static func retarget(device: inout DomainXMLNode, _ destination: Destination) throws {
        switch device.name {
        case "disk":
            try retarget(disk: &device, destination)
        case "vsock":
            guard let assigned = destination.vsockCID else {
                throw refusal("this host assigned no vsock context ID to the guest")
            }
            device.editChild(named: "cid") { cid in
                cid.setAttribute("auto", "no")
                cid.setAttribute("address", String(assigned))
            }
        case "interface":
            try check(device, allows: interfaceElements)
            guard device.attribute("type") == "ethernet", let target = device.child(named: "target"),
                target.attribute("managed") == "no",
                let name = target.attribute("dev"), destination.tapInterfaces.contains(name)
            else { throw refusal("a network interface is not one of the VM's own") }
        case "serial", "console", "channel":
            guard device.attribute("type") == "unix", device.child(named: "log") == nil else {
                throw refusal("a <\(device.name)> device is not a socket in the VM's directory")
            }
            try checkPaths(in: device, destination)
        case "graphics":
            let listeners = device.children.filter { $0.name == "listen" }
            guard device.attribute("type") == "vnc", device.attribute("listen") == nil, !listeners.isEmpty,
                listeners.allSatisfy({ $0.attribute("type") == "socket" })
            else { throw refusal("its display is not a socket in the VM's directory") }
            try checkPaths(in: device, destination)
        case "memory":
            guard device.attribute("model") == "virtio-mem", device.child(named: "source") == nil else {
                throw refusal("a memory device is backed by the host")
            }
        case "audio":
            guard device.attribute("type") == "none" else { throw refusal("it uses the host's audio devices") }
        case "input":
            guard ["tablet", "keyboard", "mouse"].contains(device.attribute("type")) else {
                throw refusal("it uses the host's input devices")
            }
        default:
            try checkPaths(in: device, destination)
        }
    }

    private static func retarget(disk: inout DomainXMLNode, _ destination: Destination) throws {
        try check(disk, allows: diskElements)
        guard disk.attribute("device") == "disk", let source = disk.child(named: "source"),
            disk.child(named: "backingStore")?.children.isEmpty ?? true
        else { throw refusal("a disk is of a kind Strato does not use") }

        if disk.attribute("type") == "network" {
            let prefix = QEMUDiskIdentity.deviceID(volumeId: "")
            guard let serial = disk.child(named: "serial")?.text, serial.hasPrefix(prefix),
                let attachment = destination.attachments[serial.dropFirst(prefix.count).lowercased()]
            else { throw refusal("a Ceph disk is not one of the volumes the migration names") }
            let resolved = try DomainXMLBuilder.diskNode(
                attachment: attachment, target: "", readonly: false, bootOrder: nil, volumeId: nil)
            guard source.attribute("protocol") == "rbd", let replacement = resolved.child(named: "source"),
                replacement.attribute("protocol") == "rbd",
                replacement.attribute("name") == source.attribute("name")
            else { throw refusal("a Ceph disk resolves to a different image on this host") }
            // libvirt reports `<auth>` inside `<source>` or beside it depending
            // on version; the builder's shape is accepted by all of them.
            disk.removeChildren(named: "auth")
            disk.replaceChild(named: "source", with: replacement)
            if let auth = resolved.child(named: "auth") { disk.append(auth) }
            return
        }
        if disk.attribute("type") == "file", disk.child(named: "readonly") == nil {
            let prefix = QEMUDiskIdentity.deviceID(volumeId: "")
            guard let serial = disk.child(named: "serial")?.text, serial.hasPrefix(prefix),
                case .file(let file) = destination.attachments[serial.dropFirst(prefix.count).lowercased()]?.value,
                source.attribute("file") == file.path, source.children.isEmpty,
                disk.child(named: "driver")?.attribute("type") == file.format.protocolValue
            else { throw refusal("a local disk is not the image this host prepared") }
            disk.replaceChild(named: "source", with: DomainXMLNode("source", [("file", file.path)]))
            return
        }
        // The only other disk is the NoCloud seed, which is recreated in the
        // VM's directory here. Anything else only exists on the source.
        guard disk.attribute("type") == "file", source.children.isEmpty,
            source.attribute("file") == VMDirectoryLayout.cloudInitISO(vmDirectory: destination.vmDirectory),
            disk.child(named: "readonly") != nil
        else { throw refusal("it has a disk that only exists on its current host") }
    }

    private static func checkPaths(in node: DomainXMLNode, _ destination: Destination) throws {
        let prefix = directoryPrefix(destination.vmDirectory)
        for value in node.attributes.map(\.value) + [node.text].compactMap({ $0 }) where value.hasPrefix("/") {
            guard value.hasPrefix(prefix), !value.split(separator: "/").contains("..") else {
                throw refusal("<\(node.name)> names a file outside the VM's directory")
            }
        }
        for child in node.children { try checkPaths(in: child, destination) }
    }

    private static func directoryPrefix(_ directory: String) -> String {
        directory.hasSuffix("/") ? directory : directory + "/"
    }

    private static func movePaths(in node: inout DomainXMLNode, from old: String, to new: String) {
        for attribute in node.attributes where attribute.value.hasPrefix(old) {
            node.setAttribute(attribute.name, new + attribute.value.dropFirst(old.count))
        }
        if let text = node.text, text.hasPrefix(old) { node.setText(new + text.dropFirst(old.count)) }
        for index in 0..<node.children.count {
            node.editChild(at: index) { movePaths(in: &$0, from: old, to: new) }
        }
    }
}
