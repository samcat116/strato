import Foundation
import Libvirt
import StratoShared

/// A full push to a fresh file. Omission from libvirt's disk list can mean
/// inclusion, so explicitly exclude every other target, including seed disks.
public struct DomainVolumeBackup: Sendable {
    public let target: String
    public let targets: [String]
    public let destination: String
    public let xml: String

    public init(
        domainXML: String, vm: UUID, volumeID: String, path: String, format: String, destination: String
    ) throws {
        let root = try DomainXMLNode.parse(domainXML)
        let disks = try DomainDiskInventory.disks(inDomainXML: domainXML)
        let matches = disks.filter { $0.serial == QEMUDiskIdentity.deviceID(volumeId: volumeID) }
        let names = disks.map(\.target)
        guard root.name == "domain", root.child(named: "uuid")?.text.flatMap(UUID.init(uuidString:)) == vm,
            root.children.filter({ $0.name == "devices" }).count == 1,
            root.child(named: "devices")?.children.filter({ $0.name == "disk" }).count == disks.count,
            matches.count == 1, let disk = matches.first, disk.device == "disk", disk.type == "file",
            !disk.readonly, disk.sourceFile == path, disk.driverType == format,
            format == "raw" || format == "qcow2", disks.filter({ $0.sourceFile == path }).count == 1,
            names.allSatisfy({ !$0.isEmpty }), Set(names).count == names.count,
            destination.hasPrefix("/"), destination != path
        else { throw DomainInventoryError.unparseable("no unique writable backup source for volume \(volumeID)") }
        target = disk.target
        targets = names
        self.destination = destination
        let entries = names.map { name in
            guard name == disk.target else {
                return DomainXMLNode("disk", [("name", name), ("backup", "no")])
            }
            return DomainXMLNode(
                "disk", [("name", name), ("backup", "yes"), ("type", "file"), ("backupmode", "full")],
                children: [
                    DomainXMLNode("driver", [("type", "qcow2")]),
                    DomainXMLNode("target", [("file", destination)]),
                ])
        }
        xml = DomainXMLNode(
            "domainbackup", [("mode", "push")], children: [DomainXMLNode("disks", children: entries)]
        ).render()
    }

    /// Cleanup only. A paused, crashing or replaced guest can still own a
    /// writer. An inactive, shut-off definition must match the journal UUID.
    public static func confirmsStoppedWriter(
        vm: UUID, domainID: Int32, shutoff: Bool, domainXML: String
    ) throws -> Bool {
        guard domainID == -1, shutoff else { return false }
        let root = try DomainXMLNode.parse(domainXML)
        return root.name == "domain" && root.children.filter { $0.name == "uuid" }.count == 1
            && root.child(named: "uuid")?.text.flatMap(UUID.init(uuidString:)) == vm
    }

    public func owns(_ activeXML: String) throws -> Bool {
        let root = try DomainXMLNode.parse(activeXML)
        guard root.name == "domainbackup", root.attribute("mode") == "push",
            root.child(named: "incremental") == nil,
            root.children.filter({ $0.name == "disks" }).count == 1,
            let disks = root.child(named: "disks")
        else { return false }
        let selected = disks.children.filter { $0.name == "disk" && $0.attribute("backup") != "no" }
        guard selected.count == 1, let disk = selected.first else { return false }
        return disk.attribute("name") == target && disk.attribute("type") == "file"
            && disk.attribute("backupmode") != "incremental"
            && disk.child(named: "driver")?.attribute("type") == "qcow2"
            && disk.child(named: "target")?.attribute("file") == destination
    }

    public enum Progress: Sendable, Equatable { case running, completed, failed, unknown }

    /// Only a witnessed attempt, a terminal job type and an explicit success
    /// receipt together permit publication. Missing stats are not completion.
    public static func terminal(type: Int32, params: [TypedParam], witnessed: Bool) -> Progress {
        guard witnessed, isBackup(params) else { return .unknown }
        switch type {
        case 3:
            let success = params.filter { $0.field == "success" }
            guard success.count == 1, case .boolean(1) = success[0].value else { return .unknown }
            return .completed
        case 4, 5: return .failed
        default: return .unknown
        }
    }

    /// VIR_DOMAIN_JOB_OPERATION_BACKUP. An untyped or duplicate field cannot
    /// authorize publishing or cancelling any job.
    public static func isBackup(_ params: [TypedParam]) -> Bool {
        let operations = params.filter { $0.field == "operation" }
        guard operations.count == 1, let operation = operations.first else { return false }
        switch operation.value {
        case .int(9), .uint(9): return true
        default: return false
        }
    }
}
