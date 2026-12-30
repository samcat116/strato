import Foundation
import Logging
import NIOConcurrencyHelpers
import StratoShared
import Testing

@testable import StratoAgentCore
@testable import StratoAgentRuntime

@Suite("An agent's turn to change its host")
struct AgentHostSetupTurnTests {
    private struct Broken: Error, CustomStringConvertible { let description = "alloy is down" }

    private static func report(_ changes: HostSetupChange...) -> HostSetupReport {
        HostSetupReport(mode: "managed", changes: changes, makesChanges: true)
    }
    private static let coredns = HostSetupChange(id: "coredns", summary: "Update CoreDNS.")
    private static let frr = HostSetupChange(id: "frr-daemons", summary: "Restart FRR.", needsOperator: true)

    /// - Parameter after: What the host lacks once the changes are made.
    private func withAgent(
        before: HostSetupReport?, after: HostSetupReport? = report(), fails: Bool = false,
        _ test: (Agent, _ runs: @Sendable () -> Int) async throws -> Void
    ) async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).path
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: directory) }
        let agent = Agent(
            agentID: "setup-test", webSocketURL: "ws://127.0.0.1:1/agent/ws",
            configuration: runtimeTestConfiguration(
                path: directory, simulation: SimulationConfig(enabled: true), installMode: .supervisedBinary),
            logger: Logger(label: "setup-test"))
        let runs = NIOLockedValueBox(0)
        await agent.prepareHostSetup(before) { _ in
            runs.withLockedValue { $0 += 1 }
            if fails { throw Broken() }
            return []
        } inspect: {
            after
        }
        try await test(agent) { runs.withLockedValue { $0 } }
        await agent.stop()
    }

    @Test("It makes what is left once for each turn, and only when it is its turn")
    func turns() async throws {
        try await withAgent(before: Self.report(Self.coredns), after: Self.report(Self.frr)) { agent, runs in
            try await agent.receive(nil, desiredUpdate: nil)
            #expect(runs() == 0)
            for _ in 0..<2 {
                try await agent.receive(HostSetupPermission(assignedAtMs: 5), desiredUpdate: nil)
                await agent.hostSetupTask?.value
            }
            #expect(runs() == 1)
            #expect(await agent.hostSetupStatus == nil)
            #expect(await agent.hostSetup?.changes == [Self.frr])
        }
    }

    @Test("While it makes changes it says so, and not that something is in its way")
    func statusDuringSetup() async throws {
        try await withAgent(before: Self.report(Self.coredns)) { agent, _ in
            let seen = NIOLockedValueBox<String?>(nil)
            await agent.prepareHostSetup(Self.report(Self.coredns)) { _ in
                let status = await agent.hostSetupStatus
                seen.withLockedValue { $0 = status?.disposition }
                return []
            } inspect: {
                Self.report()
            }
            try await agent.receive(HostSetupPermission(assignedAtMs: 5), desiredUpdate: nil)
            await agent.hostSetupTask?.value
            #expect(seen.withLockedValue { $0 } == ObservedAgentUpdateStatus.dispositionSettingUpHost)
        }
    }

    @Test("A turn that comes before the agent has looked at its host starts once it has")
    func turnBeforeInspection() async throws {
        try await withAgent(before: nil) { agent, runs in
            try await agent.receive(HostSetupPermission(assignedAtMs: 5), desiredUpdate: nil)
            #expect(await agent.hostSetupTask == nil)
            await agent.finishInspection(Self.report(Self.coredns))
            await agent.hostSetupTask?.value
            #expect(runs() == 1)
        }
    }

    @Test("A turn that is withdrawn before the agent has looked at its host doesn't start")
    func turnWithdrawnBeforeInspection() async throws {
        let permission = HostSetupPermission(assignedAtMs: 5)
        let update = DesiredAgentUpdate(
            targetVersion: "v2", artifactURL: "https://example.test/agent", sha256: "ab", artifactKind: .binary,
            assignedAtMs: 6)
        for later in [
            DesiredStateMessage(syncId: "s", vms: []),
            DesiredStateMessage(
                syncId: "s", vms: [], desiredAgentUpdate: update,
                hostSetupPermission: HostSetupPermission(assignedAtMs: 6)),
        ] {
            try await withAgent(before: nil) { agent, runs in
                try await agent.receive(permission, desiredUpdate: nil)
                // It has arrived, and waits behind another sync.
                await agent.noteHostSetupPermission(in: try MessageEnvelope(message: later))
                await agent.finishInspection(Self.report(Self.coredns))
                #expect(await agent.hostSetupTask == nil)
                #expect(runs() == 0)
            }
        }
    }

    @Test("A sync that is handled late doesn't bring back what a newer one withdrew")
    func withdrawalOvertakesOlderSyncs() async throws {
        let permission = HostSetupPermission(assignedAtMs: 5)
        let update = DesiredAgentUpdate(
            targetVersion: "v2", artifactURL: "https://example.test/agent", sha256: "ab", artifactKind: .binary,
            assignedAtMs: 5)
        for desired in [nil, update] {
            try await withAgent(before: Self.report(Self.coredns)) { agent, runs in
                let withdrawal = try MessageEnvelope(message: DesiredStateMessage(syncId: "s", vms: []))
                await agent.noteHostSetupPermission(in: withdrawal)
                await agent.handleHostSetupPermission(permission, desiredUpdate: desired)
                #expect(await agent.hostSetupTask == nil)
                #expect(await agent.beginHostSetup(for: update) == false)
                #expect(runs() == 0)
            }
        }
    }

    @Test("An update asks again before it changes the host, because the permission can go during the download")
    func permissionDuringDownload() async throws {
        let update = DesiredAgentUpdate(
            targetVersion: "v2", artifactURL: "https://example.test/agent", sha256: "ab", artifactKind: .binary,
            assignedAtMs: 5)
        let granted = HostSetupPermission(assignedAtMs: 5)
        for (later, may) in [(granted, true), (nil, false), (HostSetupPermission(assignedAtMs: 6), false)] {
            try await withAgent(before: nil) { agent, _ in
                try await agent.receive(granted, desiredUpdate: update)
                let sync = DesiredStateMessage(syncId: "s", vms: [], hostSetupPermission: later)
                await agent.noteHostSetupPermission(in: try MessageEnvelope(message: sync))
                #expect(await agent.beginHostSetup(for: update) == may)
                let reports = await agent.autoUpdateStatus?.disposition
                #expect((reports == ObservedAgentUpdateStatus.dispositionSettingUpHost) == may)
            }
        }
    }

    @Test("Nothing happens for what needs an operator, or when another version is on its way")
    func nothingToDo() async throws {
        let update = DesiredAgentUpdate(
            targetVersion: "v2", artifactURL: "https://example.test/agent", sha256: "ab", artifactKind: .binary)
        for (before, desired) in [(Self.report(Self.frr), nil), (nil, nil), (Self.report(Self.coredns), update)] {
            try await withAgent(before: before) { agent, runs in
                try await agent.receive(HostSetupPermission(assignedAtMs: 5), desiredUpdate: desired)
                #expect(await agent.hostSetupTask == nil)
                #expect(runs() == 0)
            }
        }
    }

    @Test("A failure is reported until its turn is withdrawn, and a later turn tries again")
    func failure() async throws {
        try await withAgent(before: Self.report(Self.coredns), after: Self.report(Self.coredns), fails: true) {
            agent, runs in
            try await agent.receive(HostSetupPermission(assignedAtMs: 5), desiredUpdate: nil)
            await agent.hostSetupTask?.value
            let status = try #require(await agent.hostSetupStatus)
            #expect(status.disposition == ObservedAgentUpdateStatus.dispositionFailed)
            #expect(status.targetVersion == BuildInfo.version)
            #expect(status.reason == "couldn't set this host up: alloy is down")
            #expect(status.assignedAtMs == 5)

            try await agent.receive(nil, desiredUpdate: nil)
            #expect(await agent.hostSetupStatus == nil)
            try await agent.receive(HostSetupPermission(assignedAtMs: 6), desiredUpdate: nil)
            await agent.hostSetupTask?.value
            #expect(runs() == 2)
        }
    }

    @Test("Changes that don't stick are a failure, so that the turn ends")
    func stillBehind() async throws {
        try await withAgent(before: Self.report(Self.coredns), after: Self.report(Self.coredns)) { agent, _ in
            try await agent.receive(HostSetupPermission(assignedAtMs: 5), desiredUpdate: nil)
            await agent.hostSetupTask?.value
            #expect(
                await agent.hostSetupStatus?.reason.hasSuffix("still lacks this afterwards: Update CoreDNS.") == true)
        }
    }
}

extension Agent {
    fileprivate func prepareHostSetup(
        _ report: HostSetupReport?, make: @escaping @Sendable (Logger) async throws -> [HostSetupChange],
        inspect: @escaping @Sendable () async -> HostSetupReport?
    ) {
        hostSetup = report
        makeHostChanges = make
        inspectHostSetup = inspect
    }

    fileprivate func finishInspection(_ report: HostSetupReport) {
        hostSetup = report
        startHostSetupTurn()
    }

    /// A sync that arrives and is handled at once.
    fileprivate func receive(_ permission: HostSetupPermission?, desiredUpdate: DesiredAgentUpdate?) throws {
        noteHostSetupPermission(
            in: try MessageEnvelope(
                message: DesiredStateMessage(
                    syncId: "s", vms: [], desiredAgentUpdate: desiredUpdate, hostSetupPermission: permission)))
        handleHostSetupPermission(permission, desiredUpdate: desiredUpdate)
    }
}
