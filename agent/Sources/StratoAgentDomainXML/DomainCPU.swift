import StratoShared

/// Why this host can't build the CPU a VM asks for.
public enum DomainCPUError: Error, Equatable, CustomStringConvertible {
    /// The control plane sent a type this agent is too old to know.
    case unreadableType(String)
    /// Only x86 hosts have CPU types.
    case unsupportedArchitecture(VMCPUType, CPUArchitecture)
    /// Neither an Intel nor an AMD CPU.
    case noPortableLevels(VMCPUType)

    public var description: String {
        switch self {
        case .unreadableType(let value):
            return "this agent does not know the CPU type '\(value)'; update the agent"
        case .unsupportedArchitecture(let type, let architecture):
            return "CPU type '\(type.rawValue)' is for x86 hosts, and this host is \(architecture.protocolValue)"
        case .noPortableLevels(let type):
            return "CPU type '\(type.rawValue)' has no definition for this host's CPU vendor"
        }
    }
}

/// The `<cpu>` element for a VM's CPU type (STR-413).
public enum DomainCPU {

    /// The element on its own, which is how libvirt is asked whether this host
    /// can provide a CPU.
    public static func xml(
        for type: VMCPUType, architecture: CPUArchitecture, accelerator: DomainAccelerator, basis: CPUTypeBasis?
    ) throws -> String {
        try node(for: type, architecture: architecture, accelerator: accelerator, basis: basis).render()
    }

    /// - Parameter basis: This host's `CPUTypeBasis`. Only a portable level needs one.
    static func node(
        for type: VMCPUType, architecture: CPUArchitecture, accelerator: DomainAccelerator, basis: CPUTypeBasis?
    ) throws -> DomainXMLNode {
        guard type == .host || architecture == .x86_64 else {
            throw DomainCPUError.unsupportedArchitecture(type, architecture)
        }
        switch type {
        case .host:
            // `check='none'` keeps libvirt from refusing to start a domain whose
            // passed-through model it cannot verify against its CPU map.
            return DomainXMLNode("cpu", [("mode", accelerator.cpuMode), ("check", "none")])
        case .portable(let level):
            guard let basis else { throw DomainCPUError.noPortableLevels(type) }
            let definition = PortableCPU.definition(level, on: basis)
            return custom(model: definition.model, required: definition.required, disabled: definition.disabled)
        case .model(let name):
            return custom(model: name, required: [], disabled: [])
        }
    }

    /// `fallback='forbid'` and `check='partial'` make libvirt refuse to start
    /// the guest where the CPU can't be provided, instead of giving it less.
    private static func custom(model: String, required: [String], disabled: [String]) -> DomainXMLNode {
        var cpu = DomainXMLNode("cpu", [("mode", "custom"), ("match", "exact"), ("check", "partial")])
        cpu.append(DomainXMLNode("model", [("fallback", "forbid")], text: model))
        for name in required { cpu.append(DomainXMLNode("feature", [("policy", "require"), ("name", name)])) }
        for name in disabled { cpu.append(DomainXMLNode("feature", [("policy", "disable"), ("name", name)])) }
        return cpu
    }

    /// Whether two `<cpu>` elements give a guest the same CPU.
    ///
    /// Compares what decides it and nothing else, because libvirt writes
    /// attributes of its own into a stored definition (`migratable`,
    /// `check`). It also records the `vmx-*` features of an Intel guest there,
    /// which no CPU type sets.
    static func isSameCPU(_ lhs: DomainXMLNode, _ rhs: DomainXMLNode) -> Bool {
        func isHost(_ cpu: DomainXMLNode) -> Bool {
            cpu.attribute("mode") == "host-passthrough" || cpu.attribute("mode") == "maximum"
        }
        if isHost(lhs) || isHost(rhs) { return isHost(lhs) && isHost(rhs) }
        func policies(_ cpu: DomainXMLNode) -> [String: String] {
            cpu.children.reduce(into: [:]) { result, child in
                guard child.name == "feature", let name = child.attribute("name"), !name.hasPrefix("vmx-") else {
                    return
                }
                result[name] = child.attribute("policy") ?? "require"
            }
        }
        return lhs.attribute("mode") == rhs.attribute("mode")
            && lhs.child(named: "model")?.text == rhs.child(named: "model")?.text
            && policies(lhs) == policies(rhs)
    }
}
