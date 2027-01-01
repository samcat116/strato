import Foundation
import Testing

@testable import StratoAgentCore

/// The clock is the number of seconds since the guard started.
@Suite("Verdict on a new agent")
struct AgentUpdateJudgeTests {
    private final class Trial {
        private var judge = AgentUpdateJudge(at: .zero)
        var progress: AgentUpdateProgress?
        var service: AgentUpdateJudge.Service
        var controlPlane: AgentUpdateGuard.ControlPlane
        var isInstalled: Bool

        init(
            progress: AgentUpdateProgress? = nil, service: AgentUpdateJudge.Service = .init(),
            controlPlane: AgentUpdateGuard.ControlPlane = .answers, isInstalled: Bool = true
        ) {
            self.progress = progress
            self.service = service
            self.controlPlane = controlPlane
            self.isInstalled = isInstalled
        }

        func verdict(at seconds: Int) -> AgentUpdateJudge.Verdict {
            judge.judge(
                isInstalled: isInstalled, progress: progress, service: service, controlPlane: controlPlane,
                at: .seconds(seconds))
        }

        /// The first verdict that isn't `wait`, looking every ten seconds.
        func outcome(
            from start: Int = 0, until end: Int, _ change: (Trial, Int) -> Void = { _, _ in }
        ) -> (verdict: AgentUpdateJudge.Verdict, at: Int)? {
            for second in stride(from: start, through: end, by: 10) {
                change(self, second)
                let verdict = verdict(at: second)
                if verdict != .wait { return (verdict, second) }
            }
            return nil
        }
    }

    private static func progress(starts: Int = 1, contacts: Int = 0) -> AgentUpdateProgress {
        AgentUpdateProgress(trialID: UUID(), starts: starts, contacts: contacts)
    }

    @Test("An agent that can't start is taken back, with what systemd says about it")
    func cannotStart() throws {
        let trial = Trial()
        trial.service.detail = "exit status 1, started 14 times"
        trial.controlPlane = .silent
        let outcome = try #require(trial.outcome(until: 3600))
        #expect(
            outcome.verdict
                == .goBack(reason: "didn't start within 3 minutes (exit status 1, started 14 times)"))
        #expect(outcome.at == 190)
    }

    @Test("An agent that can't connect is taken back while the control plane answers")
    func cannotConnect() throws {
        let trial = Trial(progress: Self.progress())
        let outcome = try #require(trial.outcome(until: 3600))
        #expect(
            outcome.verdict
                == .goBack(
                    reason:
                        "didn't connect within 5 minutes, although the control plane could be reached from this host"
                ))
        #expect(outcome.at == 310)
    }

    @Test(
        "A control plane that is away, or a host without an identity, says nothing about the agent",
        arguments: [AgentUpdateGuard.ControlPlane.silent, .noIdentity])
    func outage(state: AgentUpdateGuard.ControlPlane) throws {
        let trial = Trial(progress: Self.progress(), controlPlane: state)
        #expect(trial.outcome(until: 7200) == nil)
        // The time to connect starts when the control plane is back.
        trial.controlPlane = .answers
        #expect(trial.outcome(from: 7210, until: 7500) == nil)
        #expect(trial.outcome(from: 7510, until: 9000)?.at == 7520)
    }

    @Test("An agent that keeps ending is taken back, however far it gets")
    func keepsEnding() throws {
        let trial = Trial(progress: Self.progress(), controlPlane: .silent)
        trial.service.detail = "ended by signal 11, started 5 times"
        let outcome = try #require(
            trial.outcome(until: 3600) { trial, second in
                trial.progress?.starts = 1 + second / 40
                trial.progress?.contacts = second / 40
            })
        #expect(
            outcome.verdict
                == .goBack(reason: "had to be started 5 times (ended by signal 11, started 5 times)"))
    }

    @Test("An agent that ends because the host has no identity isn't blamed for it")
    func noIdentity() {
        let trial = Trial(progress: Self.progress(starts: 50), controlPlane: .noIdentity)
        #expect(trial.outcome(until: 3600) == nil)
    }

    @Test("A guard that restarts during an identity outage doesn't blame an agent that was connected before")
    func guardRestartsDuringOutage() {
        let trial = Trial(progress: Self.progress(starts: 5, contacts: 1), controlPlane: .noIdentity)
        trial.progress?.connectedStart = 1
        #expect(trial.outcome(until: 3600) == nil)
    }

    @Test("Contact by one process doesn't count against the next, which has no identity")
    func contactBeforeOutageStart() {
        let trial = Trial(progress: Self.progress(starts: 4))
        #expect(trial.verdict(at: 0) == .wait)
        trial.controlPlane = .noIdentity
        trial.progress?.starts = 5
        trial.progress?.contacts = 1
        trial.progress?.connectedStart = 4
        #expect(trial.verdict(at: 10) == .wait)
        // The process that is running now made contact, so it had an identity.
        trial.progress?.connectedStart = 5
        #expect(trial.verdict(at: 20) == .goBack(reason: "had to be started 5 times"))
    }

    @Test("Restarts after identity recovery still count toward rollback")
    func crashLoopAfterRecovery() {
        let trial = Trial(progress: Self.progress(starts: 6), controlPlane: .noIdentity)
        #expect(trial.verdict(at: 0) == .wait)
        #expect(trial.verdict(at: 10) == .wait)
        trial.controlPlane = .answers
        trial.progress?.starts = 10
        #expect(trial.verdict(at: 20) == .wait)
        trial.progress?.starts = 11
        #expect(trial.verdict(at: 30) == .goBack(reason: "had to be started 5 times"))
    }

    @Test("The control plane's word counts at once", arguments: [true, false])
    func answered(accepted: Bool) {
        let trial = Trial(progress: Self.progress(contacts: 1))
        #expect(trial.verdict(at: 0) == .wait)
        trial.progress?.accepted = accepted
        trial.progress?.reason = accepted ? nil : "failed its health check: lost tpm"
        #expect(trial.verdict(at: 10) == (accepted ? .keep : .goBack(reason: "failed its health check: lost tpm")))
    }

    @Test("An agent that stays connected may stay, even if the control plane never says so")
    func olderControlPlane() throws {
        let trial = Trial(progress: Self.progress())
        let outcome = try #require(
            trial.outcome(until: 3600) { trial, second in trial.progress?.contacts = second / 20 })
        #expect(outcome.verdict == .keep)
        #expect(outcome.at == 930)
    }

    @Test("A connection that is lost starts the time to connect again")
    func lostConnection() throws {
        let trial = Trial(progress: Self.progress())
        let outcome = try #require(
            trial.outcome(until: 3600) { trial, second in
                if second <= 600 { trial.progress?.contacts = second / 20 }
            })
        // 600 s of contacts, 120 s until it counts as lost, 300 s to connect.
        #expect(outcome.at == 1040)
        guard case .goBack = outcome.verdict else {
            Issue.record("\(outcome.verdict)")
            return
        }
    }

    @Test("Nothing happens while an operator has stopped the agent")
    func stoppedByOperator() throws {
        let trial = Trial(service: .init(isStopped: true))
        #expect(trial.outcome(until: 7200) == nil)
        trial.service.isStopped = false
        #expect(trial.outcome(from: 7210, until: 9000)?.at == 7400)
    }

    @Test("A binary that somebody replaced is no longer on trial")
    func replaced() {
        let trial = Trial()
        #expect(trial.verdict(at: 0) == .wait)
        trial.isInstalled = false
        #expect(trial.verdict(at: 10) == .superseded)
    }

    @Test("A binary that never arrives ends the trial")
    func neverInstalled() {
        let trial = Trial(isInstalled: false)
        #expect(trial.outcome(until: 3600)?.verdict == .superseded)
        let late = Trial(isInstalled: false)
        #expect(late.verdict(at: 100) == .wait)
        late.isInstalled = true
        #expect(late.verdict(at: 110) == .wait)
    }
}
