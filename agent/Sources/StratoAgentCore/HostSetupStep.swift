import StratoShared

/// One step of setting a host up: what people read about it, and what it does.
struct HostSetupStep: Sendable {
    /// Steps of one group succeed or are undone together. In the order in which
    /// they run: what others need comes first.
    enum Group: Int, CaseIterable, Comparable, Sendable {
        case protection, packages, ovs, ovn, libvirt, frr, spire, agent, telemetry

        static func < (one: Self, other: Self) -> Bool { one.rawValue < other.rawValue }
    }

    var change: HostSetupChange
    let group: Group
    var actions: [HostSetupAction]
    /// The services that need a restart to use what the step changed. Each one
    /// restarts once, after all steps of the group.
    var restarts: [String] = []
}

/// Something that a step does. Plain values, so that tests can read a step
/// without running it.
enum HostSetupAction: Equatable, Sendable {
    /// Writes a file. One that is there keeps its owner and permissions.
    case write(String, to: String, permissions: Int = 0o644)
    case createDirectory(String, permissions: Int)
    /// Only if there is something to move, and nothing where it goes.
    case move(String, to: String)
    case delete(String)
    case install(HostSoftwareDownload)
    case installPackages([String], recommended: Bool)
    /// - Parameter all: Also the packages that apt updates with these.
    case updatePackages([HostPackageUpdate], all: [HostPackageUpdate])
    /// - Parameter undo: The arguments that take it back.
    case run(String, [String], undo: [String]? = nil)
}

/// The services that setting up a host restarts.
enum HostSetupService {
    static let ovs = "openvswitch-switch.service"
    static let ovn = "ovn-controller.service"
    static let frr = "frr.service"
    static let spire = "spire-agent.service"
    static let libvirt = ["virtqemud.service", "libvirtd.service"]
    static let telemetry = [AlloyDependencyModule.helperService, AlloyDependencyModule.service]

    /// What a restart of `unit` interrupts, and for how long.
    static func interrupts(_ unit: String) -> String? {
        switch unit {
        case _ where libvirt.contains(unit):
            "libvirt is away for a few seconds. VMs keep running. A migration, snapshot or backup that is under way "
                + "fails."
        case ovs:
            "The network of this host's VMs stops for about a second. Open connections survive that."
        case ovn:
            "VMs keep their network. DHCP, and changes to networks and VMs on this host, wait for a few seconds."
        case frr:
            "At a BGP site this host drops its sessions, and VMs lose their connection for up to a minute."
        case spire:
            "The SPIRE agent is away for a few seconds. VMs and the Strato agent keep running."
        case _ where telemetry.contains(unit):
            "This host's metrics and logs arrive a few seconds late."
        default: nil
        }
    }

    /// Whether Strato's installer wrote the unit, and not a package.
    static func isStratos(_ unit: String) -> Bool { unit == spire || telemetry.contains(unit) }

    static func needsOperator(_ unit: String) -> Bool { !telemetry.contains(unit) }

    static func group(of unit: String) -> HostSetupStep.Group {
        switch unit {
        case _ where libvirt.contains(unit): .libvirt
        case ovs: .ovs
        case ovn: .ovn
        case frr: .frr
        case spire: .spire
        default: .telemetry
        }
    }
}
