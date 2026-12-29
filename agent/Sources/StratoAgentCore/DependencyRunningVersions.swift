import StratoShared

/// A version comparison for one executable, even when a dependency represents
/// several daemons (OVS/OVN). Never infer a running version from a failed probe.
struct DependencyRunningVersion {
    let software: String
    let installed: String?
    let running: String?
}

extension NodeDependencyInspection {
    /// Record actual running versions without disturbing health or policy
    /// verdicts. A healthy daemon that needs a planned restart is an advisory,
    /// not a failed functional probe. Keep existing reasons (including a
    /// compatibility refusal) and append the restart detail.
    func reportingRunningVersion(
        _ running: String?,
        comparisons: [DependencyRunningVersion]
    ) -> NodeDependencyInspection {
        let messages = comparisons.compactMap { comparison -> String? in
            guard let installed = comparison.installed.flatMap(SoftwareVersion.init(parsing:)),
                let running = comparison.running.flatMap(SoftwareVersion.init(parsing:)),
                installed != running
            else { return nil }
            return "\(comparison.software) \(running) is running but \(installed) is installed. "
                + "A planned restart is needed to run the installed version"
        }
        let newReason: NodeDependencyFailureReason? =
            if messages.isEmpty { reason } else {
                .init(
                    code: reason?.code ?? .incompatibleVersion,
                    message: ([reason?.message].compactMap { $0 } + messages).joined(separator: ". "))
            }
        return NodeDependencyInspection(
            supervisorState: supervisorState, installedVersion: installedVersion, daemonVersion: running,
            compatibility: compatibility, functionalState: functionalState, reason: newReason, isNeeded: isNeeded)
    }

    func reportingRunningVersion(_ running: String?, software: String) -> NodeDependencyInspection {
        reportingRunningVersion(
            running, comparisons: [.init(software: software, installed: installedVersion, running: running)])
    }
}
