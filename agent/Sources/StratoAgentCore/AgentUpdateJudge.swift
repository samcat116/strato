import Foundation

/// Decides whether a new agent stays or the previous one comes back.
///
/// It goes back only for what the new agent did or failed to do. A control plane
/// that is away, a host without an identity and an operator who stopped the
/// agent all look the same from inside the new agent, so none of them count.
struct AgentUpdateJudge {
    struct Limits {
        /// For the old agent to end and the new binary to be in place.
        var install: Duration = .seconds(120)
        /// For the new agent to read its config and saved state.
        var start: Duration = .seconds(180)
        /// For the new agent to reach a control plane that answers the guard.
        var connect: Duration = .seconds(300)
        /// How long after its last contact the new agent still counts as connected.
        var contact: Duration = .seconds(120)
        /// A control plane that says nothing about the update is content.
        var verdict: Duration = .seconds(900)
        /// An agent that keeps ending doesn't work, however far it gets.
        var starts = 5
    }

    /// The agent's service, as systemd sees it.
    struct Service: Equatable {
        /// Somebody stopped the agent, or it isn't there.
        var isStopped = false
        /// Like "exit status 1, restarted 4 times", for the reason.
        var detail: String?
    }

    enum Verdict: Equatable {
        case wait
        case keep
        case goBack(reason: String)
        /// The binary is no longer the one on trial.
        case superseded
    }

    let limits: Limits
    private let begin: Duration
    private var wasInstalled = false
    /// Since when each of these holds. Nil while it doesn't.
    private var notStartedSince: Duration?
    private var unreachableSince: Duration?
    private var connectedSince: Duration?
    private var lastContact: Duration?
    private var contacts: Int?
    private var starts = 0
    private var startsWithoutIdentity = 0

    init(limits: Limits = Limits(), at now: Duration) {
        self.limits = limits
        begin = now
    }

    /// Recent contact by a previous process says nothing about whether the
    /// host had an identity when the new process started.
    func needsProbe(for progress: AgentUpdateProgress, at now: Duration) -> Bool {
        progress.accepted == nil && (progress.starts != starts || !isConnected(at: now))
    }

    private func isConnected(at now: Duration) -> Bool {
        lastContact.map { now - $0 <= limits.contact } ?? false
    }

    mutating func judge(
        isInstalled: Bool, progress: AgentUpdateProgress?, service: Service,
        controlPlane: AgentUpdateGuard.ControlPlane,
        at now: Duration
    ) -> Verdict {
        guard isInstalled else {
            // The guard starts just before the binary is replaced.
            return wasInstalled || now - begin > limits.install ? .superseded : .wait
        }
        wasInstalled = true
        switch progress?.accepted {
        case true?: return .keep
        case false?: return .goBack(reason: progress?.reason ?? "was refused by the control plane")
        case nil: break
        }
        if service.isStopped {
            (notStartedSince, unreachableSince, connectedSince) = (nil, nil, nil)
            return .wait
        }

        guard let progress, progress.starts > 0 else {
            let since = notStartedSince ?? now
            notStartedSince = since
            guard now - since > limits.start else { return .wait }
            return .goBack(reason: reason("didn't start within \(minutes(limits.start))", service))
        }
        // The agent records a start before asking for its identity. Exclude
        // those attempts even on later polls, once the host has recovered.
        // An agent that made contact since the last poll had an identity, even
        // if the guard has none. A guard that just started can't tell when earlier
        // contact was made, so it ignores it. Each start goes by the answer at the
        // poll that first sees it.
        if progress.starts < starts {
            starts = 0
            startsWithoutIdentity = 0
        }
        if controlPlane == .noIdentity, progress.contacts == contacts ?? progress.contacts {
            startsWithoutIdentity += progress.starts - starts
        }
        let countedStarts = progress.starts - startsWithoutIdentity
        if countedStarts >= limits.starts {
            return .goBack(reason: reason("had to be started \(countedStarts) times", service))
        }

        if progress.contacts > contacts ?? 0 { lastContact = now }
        contacts = progress.contacts
        if progress.starts != starts { connectedSince = nil }
        starts = progress.starts

        if isConnected(at: now) {
            unreachableSince = nil
            let since = connectedSince ?? now
            connectedSince = since
            return now - since > limits.verdict ? .keep : .wait
        }
        connectedSince = nil
        guard controlPlane == .answers else {
            unreachableSince = nil
            return .wait
        }
        let since = unreachableSince ?? now
        unreachableSince = since
        guard now - since > limits.connect else { return .wait }
        return .goBack(
            reason: reason(
                "didn't connect within \(minutes(limits.connect)), although the control plane could be reached "
                    + "from this host", service))
    }

    private func reason(_ text: String, _ service: Service) -> String {
        service.detail.map { "\(text) (\($0))" } ?? text
    }

    private func minutes(_ duration: Duration) -> String {
        let minutes = duration.components.seconds / 60
        return minutes == 1 ? "a minute" : "\(minutes) minutes"
    }
}
