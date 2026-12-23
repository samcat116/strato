/// The `options` of a VM's logical switch port while the VM moves between two
/// chassis (STR-13, ADR 0015). Each edit leaves every other option alone.
public enum LogicalPortHandoff {
    static let requestedChassis = "requested-chassis"
    static let activationStrategy = "activation-strategy"

    /// Both chassis may realize the port. OVN keeps the second one silent until
    /// it sees the guest announce itself there.
    public static func begin(_ options: [String: String], from source: String, to target: String) -> [String: String] {
        var options = options
        options[requestedChassis] = "\(source),\(target)"
        options[activationStrategy] = "rarp"
        return options
    }

    /// The guest runs on `target`, so nothing else may claim the port.
    public static func complete(_ options: [String: String], on target: String) -> [String: String] {
        var options = options
        options[requestedChassis] = target
        options[activationStrategy] = nil
        return options
    }

    /// Back to an ordinary port, unless a later migration that `chassis` has no
    /// part in owns the restriction by now.
    public static func clear(_ options: [String: String], for chassis: String) -> [String: String] {
        guard let requested = options[requestedChassis],
            requested.split(separator: ",").contains(where: { $0 == chassis })
        else { return options }
        var options = options
        options[requestedChassis] = nil
        options[activationStrategy] = nil
        return options
    }
}
