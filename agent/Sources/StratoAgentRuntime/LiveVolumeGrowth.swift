import StratoAgentCore
import StratoShared

enum LiveVolumeGrowth {
    /// Only SHUTOFF is offline. VMStatus also reports SHUTDOWN while QEMU
    /// is still exiting and can still own the image.
    static func isLive(_ state: Int32) throws -> Bool {
        switch LibvirtDomain.State(rawValue: state) {
        case .running, .blocked, .paused: return true
        case .shutoff: return false
        default: throw ConvergenceError.blocked("cannot safely resize a disk in domain state \(state)")
        }
    }

    /// A sleeping guest still owns its disk. Confirm a cold cache from the live
    /// device, but never select a resize path based on this read-only probe.
    static func needsLiveCapacity(_ state: Int32) throws -> Bool {
        if LibvirtDomain.State(rawValue: state) == .pmSuspended { return true }
        return try isLive(state)
    }

    static func target(
        volumeId: String, attachment: DiskAttachment, disks: [DomainDisk], requireWritable: Bool = true
    ) throws -> String {
        let matches = disks.filter { $0.volumeId == volumeId.lowercased() }
        guard matches.count == 1, let disk = matches.first, disk.device == "disk",
            (!requireWritable || !disk.readonly), !disk.target.isEmpty,
            disks.filter({ $0.target == disk.target }).count == 1
        else {
            throw ConvergenceError.blocked("cannot identify an eligible disk for volume \(volumeId)")
        }
        switch attachment.value {
        case .file(let file)
        where disk.type == "file" && disk.sourceFile == file.path
            && disk.driverType == file.format.protocolValue:
            return disk.target
        case .rbd(let rbd)
        where disk.type == "network" && disk.sourceProtocol == "rbd"
            && disk.sourceName == "\(rbd.pool)/\(rbd.namespace)/\(rbd.image)" && disk.driverType == "raw":
            return disk.target
        default:
            throw ConvergenceError.blocked("live disk source does not match volume \(volumeId)")
        }
    }

    static func confirmedSize(backing: Int64, live: UInt64) throws -> Int64 {
        guard backing > 0, UInt64(backing) == live else {
            throw ConvergenceError.blocked("live and backing disk capacities disagree")
        }
        return backing
    }

    /// The reconciliation lanes cannot exclude a separate libvirt client.
    /// Require the daemon to enforce grow-only semantics at the write itself.
    static func grow(
        requested: Int64, backing: Int64, version: UInt64, domainJob: Int32, blockJob: Int32,
        capacity: () async throws -> UInt64, resize: (UInt64, UInt32) async throws -> Void
    ) async throws {
        guard domainJob == 0, blockJob == 0 else {
            throw ConvergenceError.blocked("a domain or block job prevents live volume growth")
        }
        let current = try await capacity()
        guard current > 0, backing > 0, let bytes = UInt64(exactly: requested) else {
            throw ConvergenceError.blocked("cannot confirm a positive disk capacity")
        }
        guard requested >= backing, bytes >= current else {
            throw ConvergenceError.unsupported("refusing to shrink a live volume")
        }
        _ = try confirmedSize(backing: backing, live: current)
        if current == bytes { return }
        guard version >= 12_003_000 else {
            throw ConvergenceError.blocked(
                "live growth requires libvirt 12.3 or later to prevent shrinking; stop the VM or detach the disk")
        }
        // VIR_DOMAIN_BLOCK_RESIZE_BYTES | VIR_DOMAIN_BLOCK_RESIZE_EXTEND
        try await resize(bytes, 5)
        guard try await capacity() == bytes else {
            throw ConvergenceError.blocked("libvirt has not confirmed the requested disk capacity")
        }
    }
}
