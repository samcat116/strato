import StratoShared

/// A plan for people to read before they agree to it.
public struct HostSetupPlanText: CustomStringConvertible {
    private let plan: HostSetupReport
    private let saysAgentRestart: Bool

    /// - Parameter saysAgentRestart: Whether to add what the agent needs after
    ///   these changes. A run says that when it is done.
    public init(_ plan: HostSetupReport, saysAgentRestart: Bool = true) {
        self.plan = plan
        self.saysAgentRestart = saysAgentRestart
    }

    public var description: String {
        guard plan.mode == HostSetupOptions.Mode.managed.rawValue else {
            return "Another tool sets this host up (mode = \(plan.mode) in \(HostSetupOptions.path)), so Strato "
                + "changes nothing here."
        }
        guard !plan.changes.isEmpty else { return "This host is up to date." }
        let count = plan.changes.count
        let steps = plan.changes.enumerated().map { index, change in
            var lines = ["\(index + 1). \(change.summary)"]
            lines.append("   Interrupts: \(change.optionalInterrupts ?? "nothing.")")
            if let conflict = change.optionalConflict { lines.append("   In the way: \(conflict)") }
            return lines.joined(separator: "\n")
        }
        var text =
            "\(count == 1 ? "1 change" : "\(count) changes") would bring this host up to date:\n\n"
            + steps.joined(separator: "\n")
        if saysAgentRestart, plan.changes.contains(where: Self.waitsForAgentRestart) {
            text += "\n\n\(Self.agentRestart)"
        }
        return text
    }

    /// Whether the running agent keeps using what was there before.
    public static func waitsForAgentRestart(_ change: HostSetupChange) -> Bool {
        [HostSoftwareCatalog.coredns.id, HostSetupPaths.agentUnit, "agent-metrics", "alloy-config"].contains(change.id)
    }

    public static let agentRestart =
        "strato-agent uses its own changes from its next start on. This command doesn't restart it. To do that, run: "
        + "systemctl restart strato-agent. VMs keep running, and the DNS servers of their networks are away for a few "
        + "seconds."
}
