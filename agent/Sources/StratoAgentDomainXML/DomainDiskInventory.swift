import Foundation
import StratoShared

#if canImport(FoundationXML)
import FoundationXML
#endif

/// One `<disk>` read back out of a live domain document.
///
/// Only the fields a hot-unplug needs to *identify* the disk. Everything else
/// libvirt knows already, and copying more of the element into Swift would only
/// create a second, staler description of the domain.
public struct DomainDisk: Sendable, Equatable {
    /// `<target dev='…'>` — the guest device name, and the identifier libvirt
    /// matches a detach against.
    public let target: String
    /// `<target bus='…'>` — virtio for every disk this driver writes.
    public let bus: String?
    /// `<disk type='…'>` — `file` for every disk this driver writes.
    public let type: String?
    /// `<disk device='…'>` — `disk`, as opposed to `cdrom` or `lun`.
    public let device: String?
    /// `<source file='…'>`, absent for a disk with no source (an empty cdrom).
    public let sourceFile: String?
    /// `<serial>` — for a Strato volume, `QEMUDiskIdentity.deviceID`.
    public let serial: String?
    /// `<driver type='…'>` — the image format.
    public let driverType: String?
    /// `<readonly/>` — libvirt leaves a read-only disk out of a snapshot by
    /// default, which is what lets a raw config drive ride along with a
    /// checkpoint of otherwise-qcow2 disks.
    public let readonly: Bool
    /// `<source protocol='…'>` of a `type='network'` disk — `rbd` for a Ceph
    /// volume — and nil for every local disk.
    public let sourceProtocol: String?
    /// Network source identity, including the RBD pool and namespace.
    public let sourceName: String?

    public init(
        target: String, bus: String? = nil, type: String? = nil, device: String? = nil,
        sourceFile: String? = nil, serial: String? = nil, driverType: String? = nil,
        readonly: Bool = false, sourceProtocol: String? = nil, sourceName: String? = nil
    ) {
        self.target = target
        self.bus = bus
        self.type = type
        self.device = device
        self.sourceFile = sourceFile
        self.serial = serial
        self.driverType = driverType
        self.readonly = readonly
        self.sourceProtocol = sourceProtocol
        self.sourceName = sourceName
    }

    /// The volume this disk realizes, read back from its serial, or nil for a
    /// disk Strato did not tag (the config drive).
    public var volumeId: String? {
        let prefix = QEMUDiskIdentity.deviceID(volumeId: "")
        guard let serial, serial.hasPrefix(prefix), serial.count > prefix.count else { return nil }
        return String(serial.dropFirst(prefix.count))
    }
}

/// Reads a domain's disks back out of `virDomainGetXMLDesc`.
///
/// `LibvirtService` keeps no model of a domain — the whole point of driving
/// libvirtd is that it is the durable store — so hot-plug has to *ask* which
/// target names are taken and which disk carries a given volume. That answer
/// comes as a document, and parsing it is the kind of thing that has to be
/// tested away from a running daemon: this lives in the core library for the
/// same reason `DomainXMLBuilder` does.
public enum DomainDiskInventory {

    /// Why a `direct` disk isn't one, when only the domain document was there to
    /// ask. `QEMUBlockDevicePolicy.explaining` has the storage backend's reason.
    public static let directModeNotInstalled = "the installed disk does not use cache-none/io_uring"

    /// Recovers the installed policy after an interrupted attachment. Missing
    /// or unsupported attributes must not become an invented conservative echo.
    public static func blockPolicy(
        inDomainXML xml: String, volumeId: String, requestedMode: VolumeBlockMode
    ) throws -> AppliedBlockDevicePolicy {
        let domain = try DomainXMLNode.parse(xml)
        let disks =
            domain.child(named: "devices")?.children.filter {
                $0.name == "disk"
                    && $0.child(named: "serial")?.text == QEMUDiskIdentity.deviceID(volumeId: volumeId)
            } ?? []
        guard domain.name == "domain", disks.count == 1,
            let driver = disks.first?.child(named: "driver")
        else { throw DomainInventoryError.unparseable("no unique driver for volume \(volumeId)") }
        let cache = driver.attribute("cache")
        let io = driver.attribute("io")
        let queues = driver.attribute("queues")
        let cacheMode = cache.flatMap(BlockDeviceCacheMode.init(rawValue:))
        let ioMode = io.flatMap(BlockDeviceIOMode.init(rawValue:))
        let queueCount = queues.flatMap(Int.init)
        guard cache == nil || cacheMode != nil,
            io == nil || ioMode != nil,
            queues == nil || (queueCount ?? 0) > 0
        else { throw DomainInventoryError.unparseable("unsupported block policy for volume \(volumeId)") }
        var reasons = ["non-rotational model disabled: libvirt cannot express rotation_rate for virtio-blk"]
        if requestedMode == .direct && (cacheMode != BlockDeviceCacheMode.none || ioMode != .ioUring) {
            reasons.append(directModeNotInstalled)
        }
        return AppliedBlockDevicePolicy(
            active: true, requestedMode: requestedMode,
            cacheMode: cacheMode, ioMode: ioMode,
            discard: driver.attribute("discard") == "unmap",
            queueCount: queueCount,
            fallbackReason: reasons.joined(separator: "; "))
    }
    /// The disks that could be a volume this build cannot name: no serial, and
    /// not media that is known to be something else.
    ///
    /// A detach that does not find its volume may call it detached only when
    /// this is empty. Two kinds of disk are left out. A cdrom is never a
    /// volume. Neither is the cloud-init seed, which `DomainXMLBuilder` writes
    /// as a read-only virtio *disk* with no serial, so a rule that only knew
    /// about cdroms refused every retried detach on a VM that has a seed
    /// (STR-491). The seed is matched by its exact path as well as by being
    /// read-only, so a legacy read-only volume with no serial still counts.
    public static func unidentifiedDisks(in disks: [DomainDisk], seedPath: String) -> [DomainDisk] {
        disks.filter { disk in
            guard disk.serial == nil, disk.device != "cdrom" else { return false }
            return !(disk.readonly && disk.sourceFile == seedPath)
        }
    }

    /// Every `<devices><disk>` in a domain document, in document order.
    ///
    /// Returns an empty array for a document that has none. A document that
    /// cannot be parsed at all throws, because the two are not the same thing:
    /// "this domain has no disks" would let a hot-plug pick `vda` on a VM whose
    /// boot disk is already there.
    public static func disks(inDomainXML xml: String) throws -> [DomainDisk] {
        guard let data = xml.data(using: .utf8) else {
            throw DomainInventoryError.unparseable("the domain document is not valid UTF-8")
        }
        let parser = XMLParser(data: data)
        let delegate = DiskCollector()
        parser.delegate = delegate
        // `parse()` alone is not the check: swift-corelibs-foundation answers
        // **true** for a document that simply stops early (`<domain><devices>`
        // and nothing more), reporting the truncation only through
        // `parserError`. Trusting the return value there would turn a half-read
        // document into "this domain has no disks" — which is exactly the
        // answer that lets a hot-plug take `vda` and shadow the boot disk.
        guard parser.parse(), parser.parserError == nil else {
            throw DomainInventoryError.unparseable(
                parser.parserError?.localizedDescription ?? "the domain document could not be parsed")
        }
        // And an empty document parses cleanly while describing nothing at all.
        guard delegate.sawDomain else {
            throw DomainInventoryError.unparseable("no <domain> element")
        }
        return delegate.disks
    }

    /// The disk realizing `volumeId`, or nil when the domain has none.
    ///
    /// Matched on the serial rather than on the source path: a path is a fact
    /// about the host that the domain merely records, while the serial is the
    /// volume's identity written into the document on purpose (STR-129).
    public static func disk(forVolume volumeId: String, in disks: [DomainDisk]) -> DomainDisk? {
        let serial = QEMUDiskIdentity.deviceID(volumeId: volumeId)
        return disks.first { $0.serial == serial }
    }

    /// The lowest `vd…` name no disk in `disks` has taken.
    ///
    /// Lowest-free rather than next-after-highest, so a VM that has had volumes
    /// come and go does not walk its target names off toward `vdz` — and so the
    /// name a guest sees is a function of what is attached rather than of the
    /// order it happened in.
    public static func nextTargetDevice(after disks: [DomainDisk]) -> String {
        let used = Set(disks.map(\.target))
        var index = 0
        while used.contains(DomainXMLBuilder.targetDeviceName(index: index)) {
            index += 1
        }
        return DomainXMLBuilder.targetDeviceName(index: index)
    }
}

/// A domain document that could not be read, from either inventory
/// (`DomainDiskInventory` or `DomainMemoryInventory`).
///
/// One case, because there is one thing a caller can do about it: nothing that
/// reads a domain has a partial answer worth acting on, and every empty one is
/// actively dangerous — "no disks" lets a hot-plug take `vda`, and "no memory"
/// would make a resize compute a size from zero.
public enum DomainInventoryError: Error, Equatable, CustomStringConvertible {
    case unparseable(String)

    public var description: String {
        switch self {
        case .unparseable(let detail):
            return "libvirt's domain document could not be read: \(detail)"
        }
    }
}

/// Collects `<devices><disk>` elements. Scoped to that parent deliberately:
/// `<domainsnapshot>` documents carry a `<disks><disk name='vda'/>` list of
/// their own, and reading one of those as a domain disk would produce a disk
/// with no target and a name that means something else.
private final class DiskCollector: NSObject, XMLParserDelegate {
    private(set) var disks: [DomainDisk] = []
    /// Whether this was a domain document at all — an empty one parses cleanly.
    private(set) var sawDomain = false
    /// Ancestors of the element being parsed, innermost last.
    private var path: [String] = []
    private var target: String?
    private var bus: String?
    private var type: String?
    private var device: String?
    private var sourceFile: String?
    private var serial: String?
    private var driverType: String?
    private var readonly = false
    private var sourceName: String?
    private var sourceProtocol: String?
    private var inDisk = false
    /// Character data of the `<serial>` currently open, if any. Accumulated
    /// rather than assigned: `XMLParser` may split text across callbacks.
    private var serialText: String?

    func parser(
        _ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
        qualifiedName: String?, attributes: [String: String] = [:]
    ) {
        defer { path.append(elementName) }

        if elementName == "domain", path.isEmpty { sawDomain = true }
        if elementName == "disk", path.last == "devices" {
            inDisk = true
            target = nil
            bus = nil
            type = attributes["type"]
            device = attributes["device"]
            sourceFile = nil
            serial = nil
            driverType = nil
            readonly = false
            sourceName = nil
            sourceProtocol = nil
            return
        }
        guard inDisk, path.last == "disk" else { return }
        switch elementName {
        case "target":
            target = attributes["dev"]
            bus = attributes["bus"]
        case "source":
            sourceFile = attributes["file"]
            sourceName = attributes["name"]
            sourceProtocol = attributes["protocol"]
        case "driver": driverType = attributes["type"]
        case "readonly": readonly = true
        case "serial": serialText = ""
        default: break
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        guard serialText != nil else { return }
        serialText? += string
    }

    func parser(
        _ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?,
        qualifiedName: String?
    ) {
        path.removeLast()

        if elementName == "serial", let text = serialText {
            serial = text.trimmingCharacters(in: .whitespacesAndNewlines)
            serialText = nil
            return
        }
        guard elementName == "disk", inDisk else { return }
        inDisk = false
        // A disk with no target is one libvirt has not assigned a device name
        // to yet, which cannot happen in a document libvirtd handed back. It is
        // dropped rather than defaulted, so it can never shadow a real target.
        if let target {
            disks.append(
                DomainDisk(
                    target: target, bus: bus, type: type, device: device, sourceFile: sourceFile,
                    serial: serial, driverType: driverType, readonly: readonly,
                    sourceProtocol: sourceProtocol, sourceName: sourceName))
        }
    }
}
