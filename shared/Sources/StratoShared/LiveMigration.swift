import Foundation

// Live migration of a running VM between two agents of one site (STR-13,
// ADR 0015). The control plane records the migration and tells both agents
// about it through desired state; the agents then talk to each other directly.

/// One live migration this agent takes part in.
public typealias DesiredVMMigration = Strato_Agent_V1_DesiredVMMigration
/// Where one side of a live migration stands.
public typealias ObservedVMMigration = Strato_Agent_V1_ObservedVMMigration
public typealias VMMigrationRole = Strato_Agent_V1_VMMigrationRole
public typealias VMMigrationDirective = Strato_Agent_V1_VMMigrationDirective
public typealias VMMigrationPhase = Strato_Agent_V1_VMMigrationPhase

extension Strato_Agent_V1_DesiredVMMigration {
    /// The source's half: it dials `peerEndpoint` and offers the guest.
    public static func source(
        migrationId: UUID, vmId: UUID, directive: VMMigrationDirective, peerSPIFFEID: String, peerEndpoint: String?
    ) -> Self {
        var entry = Self()
        entry.migrationID = migrationId.uuidString
        entry.vmID = vmId.uuidString
        entry.role = .source
        entry.directive = directive
        entry.peerSpiffeID = peerSPIFFEID
        entry.optionalPeerEndpoint = peerEndpoint
        return entry
    }

    /// The target's half: it waits for `peerSPIFFEID` and receives `vm`.
    public static func target(
        migrationId: UUID, directive: VMMigrationDirective, peerSPIFFEID: String, vm: DesiredVMState,
        volumes: [DesiredVolumeState]
    ) -> Self {
        var entry = target(
            migrationId: migrationId, vmId: vm.vmID, directive: directive, peerSPIFFEID: peerSPIFFEID)
        entry.vm = vm
        entry.volumes.values = volumes
        return entry
    }

    /// The target's half without the VM's description. It cannot receive the
    /// guest from this, but one that has received it can still say so.
    public static func target(
        migrationId: UUID, vmId: String, directive: VMMigrationDirective, peerSPIFFEID: String
    ) -> Self {
        var entry = Self()
        entry.migrationID = migrationId.uuidString
        entry.vmID = vmId
        entry.role = .target
        entry.directive = directive
        entry.peerSpiffeID = peerSPIFFEID
        return entry
    }
}

extension Strato_Agent_V1_VMMigrationPhase {
    /// A phase this side never leaves by itself.
    public var isSettled: Bool {
        switch self {
        case .arrived, .absent, .retained, .released: return true
        case .unspecified, .preparing, .transferring, .handedOver, .UNRECOGNIZED: return false
        }
    }
}
