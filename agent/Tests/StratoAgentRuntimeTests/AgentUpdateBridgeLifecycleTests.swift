import Foundation
import Logging
import NIOCore
import NIOHTTP1
import NIOPosix
import NIOWebSocket
import StratoShared
import Synchronization
import Testing
import WebSocketKit

@testable import StratoAgentCore
@testable import StratoAgentRuntime

@Suite("Registered agent bridge lifecycle", .timeLimit(.minutes(2)))
struct AgentUpdateBridgeLifecycleTests {
    @Test("Transient capability-refresh preflight failure preserves healthy WS and subsequent desired state")
    func transientRefreshKeepsPolling() async throws {
        try await withRegisteredAgent { agent, client, poller, feed, deliveries, _ in
            var iterator = deliveries.makeAsyncIterator()
            feed.yield("before-refresh")
            #expect(await iterator.next() == "before-refresh")
            #expect(await client.isConnected)
            #expect(await poller.isRunning)
            #expect(await agent.assignedAgentID == "registered-bridge-agent")

            await agent.refreshRegistrationAfterNetworkRecovery(fetchBridge: {
                throw URLError(.timedOut)
            })

            #expect(await client.isConnected)
            #expect(await poller.isRunning)
            let stillPolling = await poller.isRunning
            try #require(stillPolling)
            // No reconnect, re-registration response, or manual poller start.
            feed.yield("after-transient-failure")
            #expect(await iterator.next() == "after-transient-failure")
            #expect(await poller.deliveredSyncs == 2)
            try await agent.prepareForWorkloadRegistration(fetchBridge: {
                AgentUpdateBridgeResponse(workloadWireVersion: Int(AgentProtocolCompatibility.major), update: nil)
            })
            #expect(await poller.isRunning)
        }
    }

    @Test(
        "Verified skew stops workloads, verifies the staged update, and requests supervisor restart",
        arguments: [false, true])
    func skewUpdateLifecycle(validChecksum: Bool) async throws {
        try await withRegisteredAgent { agent, client, poller, feed, deliveries, directory in
            var iterator = deliveries.makeAsyncIterator()
            feed.yield("compatible-baseline")
            #expect(await iterator.next() == "compatible-baseline")
            let binary = directory + "/bridge-agent"
            let artifact = directory + "/staged-artifact"
            try "old binary".write(toFile: binary, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: binary)
            try "new binary".write(toFile: artifact, atomically: true, encoding: .utf8)
            let update = DesiredAgentUpdate(
                targetVersion: "bridge-test-target", artifactURL: "https://artifact.test/agent",
                sha256: validChecksum
                    ? try AgentUpdater.sha256Hex(ofFileAt: artifact) : String(repeating: "0", count: 64),
                artifactKind: .binary)
            let updater = AgentUpdater(
                logger: Logger(label: "bridge-updater-test"), installMode: .supervisedBinary,
                binaryPath: binary,
                download: { _, destination in try FileManager.default.copyItem(atPath: artifact, toPath: destination) },
                probe: { _ in })
            await #expect(throws: AgentError.self) {
                try await agent.prepareForWorkloadRegistration(
                    fetchBridge: {
                        AgentUpdateBridgeResponse(
                            workloadWireVersion: Int(AgentProtocolCompatibility.major) + 1, update: update)
                    }, updater: updater)
            }
            #expect(await !poller.isRunning)
            #expect(await agent.updateRestartPending == validChecksum)
            if validChecksum {
                #expect(try String(contentsOfFile: binary, encoding: .utf8) == "new binary")
                #expect(try String(contentsOfFile: binary + ".prev", encoding: .utf8) == "old binary")
                await agent.waitForBridgeTestShutdown()
                #expect(await !client.isConnected)
                #expect(await agent.shutdownRequested)
                #expect(AgentUpdater.restartExitCode == 75)
            } else {
                #expect(try String(contentsOfFile: binary, encoding: .utf8) == "old binary")
                #expect(!FileManager.default.fileExists(atPath: binary + ".prev"))
                #expect(await agent.autoUpdateStatus?.disposition == ObservedAgentUpdateStatus.dispositionFailed)
            }
        }
    }

    @Test("A silent Ceph cluster doesn't hold back the status of everything else, and its volumes are never left out")
    func reportsStatusWithoutCeph() async throws {
        let reports = ReceivedReports()
        try await withRegisteredAgent(reports: reports) { agent, _, _, _, _, directory in
            let ceph = SwitchableCeph(path: directory + "/ceph.raw")
            let vm = UUID().uuidString
            let hypervisor = try await agent.installReportTestHost(vmId: vm, ceph: ceph)
            let volume = try await agent.addCephVolume(ceph).volumeID

            try await agent.sendHeartbeat()
            var report = try #require(await reports.next())
            #expect(report.vms.values.map(\.status) == [.running])
            #expect(report.hasVolumes && report.volumes.values.map(\.volumeID) == [volume])

            await ceph.setSilent(true)
            try await hypervisor.shutdownVM(vmId: vm)
            try await agent.sendHeartbeat()
            report = try #require(await reports.next(), "no report arrived while Ceph was silent")
            #expect(report.vms.values.map(\.status) == [.shutdown])
            #expect(!report.hasVolumes)

            // The first read is still out, so the next report doesn't add another.
            try await hypervisor.bootVM(vmId: vm)
            await agent.convergenceDidChange()
            report = try #require(await reports.next())
            #expect(report.vms.values.map(\.status) == [.running])
            #expect(!report.hasVolumes)
            #expect(await ceph.hangingReads == 1)

            // A slow answer is still worth a report, with the status as it is now.
            try await hypervisor.shutdownVM(vmId: vm)
            await ceph.setSilent(false)
            report = try #require(await reports.next())
            #expect(report.vms.values.map(\.status) == [.shutdown])
            #expect(report.hasVolumes && report.volumes.values.map(\.volumeID) == [volume])

            // The read that hangs may also fail in the end. That is no news.
            await ceph.setSilent(true)
            await agent.convergenceDidChange()
            #expect(try #require(await reports.next()).hasVolumes == false)
            await ceph.setAnswering(false)
            await ceph.setSilent(false)
            #expect(await reports.next(within: .milliseconds(500)) == nil)
            await ceph.setAnswering(true)
            await agent.convergenceDidChange()
            #expect(try #require(await reports.next()).volumes.values.map(\.volumeID) == [volume])
        }
    }

    @Test("An agent that just started says nothing about its volumes until it knows which ones to look for")
    func withholdsVolumesBeforeTheFirstSync() async throws {
        let reports = ReceivedReports()
        try await withRegisteredAgent(reports: reports) { agent, _, _, _, _, directory in
            let ceph = SwitchableCeph(path: directory + "/ceph.raw")
            let vm = UUID()
            _ = try await agent.installReportTestHost(vmId: vm.uuidString, ceph: ceph)
            let spec = try #require(await agent.managedVMs[vm.uuidString]).spec
            let volume = try ceph.createDesiredVolume()

            try await agent.sendHeartbeat()
            var report = try #require(await reports.next())
            #expect(report.vms.values.count == 1)
            #expect(!report.hasVolumes, "a list without the Ceph volume would claim that it is gone")

            await agent.reconciler?.apply(
                DesiredStateMessage(
                    syncId: "first",
                    vms: [
                        DesiredVMState(
                            vmId: vm, hypervisorType: .qemu, spec: spec, desiredStatus: .running, generation: 0)
                    ],
                    volumes: [volume]))
            await agent.convergenceDidChange()
            report = try #require(await reports.next())
            while !report.hasVolumes { report = try #require(await reports.next()) }
            #expect(report.volumes.values.map(\.volumeID) == [volume.volumeID])
        }
    }

    @Test("Volumes read before something converged are not reported with the generations after it")
    func dropsVolumesReadBeforeAConvergence() async throws {
        let reports = ReceivedReports()
        try await withRegisteredAgent(reports: reports) { agent, _, _, _, _, directory in
            let ceph = SwitchableCeph(path: directory + "/ceph.raw")
            let vm = UUID()
            _ = try await agent.installReportTestHost(vmId: vm.uuidString, ceph: ceph)
            let volume = try await agent.addCephVolume(ceph).volumeID
            let spec = try #require(await agent.managedVMs[vm.uuidString]).spec
            let reconciler = try #require(await agent.reconciler)
            // Keeps the VM's stop waiting until the test lets it go.
            let (gate, openGate) = AsyncStream<Void>.makeStream()
            await agent.messageQueue.enqueue(keys: [vm.uuidString]) { for await _ in gate {} }
            await reconciler.apply(
                DesiredStateMessage(
                    syncId: "stop",
                    vms: [
                        DesiredVMState(
                            vmId: vm, hypervisorType: .qemu, spec: spec, desiredStatus: .shutdown, generation: 1)
                    ],
                    volumes: [try #require(await agent.desiredVolumeStates[volume])]))
            await ceph.setSilent(true)
            await agent.convergenceDidChange()
            var report = try #require(await reports.next())
            while report.hasVolumes { report = try #require(await reports.next()) }
            #expect(report.vms.values.first?.observedGeneration == 0)

            openGate.finish()
            while report.vms.values.first?.observedGeneration != 1 {
                report = try #require(await reports.next())
            }
            #expect(report.vms.values.map(\.status) == [.shutdown])
            #expect(!report.hasVolumes)

            await ceph.setSilent(false)
            #expect(await reports.next(within: .milliseconds(500)) == nil)
            await agent.convergenceDidChange()
            #expect(try #require(await reports.next()).volumes.values.map(\.volumeID) == [volume])
        }
    }

    @Test("A late volume read never replaces what a newer one reported")
    func lateReadOrder() throws {
        var reads = VolumeReportReads()
        let first = reads.begin()
        let second = reads.begin()
        let slow = try #require(first)
        let quick = try #require(second)
        reads.overdue += 1
        let refused = reads.begin()
        #expect(refused == nil)
        #expect(reads.isNews(slow))
        reads.markReported(.init(number: quick, appliedRevision: 0, presence: [:]))
        #expect(!reads.isNews(slow))
        reads.overdue -= 1
        let next = reads.begin()
        #expect(reads.isNews(try #require(next)))
    }

    private func withRegisteredAgent(
        reports: ReceivedReports? = nil,
        _ test: (
            Agent, StratoAgentRuntime.WebSocketClient, DesiredStatePoller<ContinuousClock>,
            AsyncStream<String>.Continuation, AsyncStream<String>, String
        ) async throws -> Void
    ) async throws {
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        let upgrader = NIOWebSocketServerUpgrader(
            maxFrameSize: 1 << 20, automaticErrorHandling: true,
            shouldUpgrade: { channel, _ in channel.eventLoop.makeSucceededFuture(HTTPHeaders()) },
            upgradePipelineHandler: { channel, _ in
                WebSocket.server(on: channel) { ws in
                    ws.onBinary { ws, buffer in
                        do {
                            let envelope = try WireProtocol.decodeEnvelope(Data(buffer.readableBytesView))
                            if envelope.type == .observedState {
                                reports?.append(try envelope.decode(as: ObservedStateReport.self))
                            }
                            guard envelope.type == .agentRegister else { return }
                            let registration = try envelope.decode(as: AgentRegisterMessage.self)
                            let response = AgentRegisterResponseMessage(
                                requestId: registration.requestID, agentId: "registered-bridge-agent",
                                name: "bridge-test",
                                agreement: try AgentProtocolCompatibility.negotiate(
                                    local: AgentProtocolCompatibility.localOffer, remote: registration.protocolOffer,
                                    inventorySessionID: UUID()))
                            ws.send(try WireProtocol.encodeEnvelope(response))
                        } catch {
                            _ = ws.close(code: .unexpectedServerError)
                        }
                    }
                }
            })
        let listener = try await ServerBootstrap(group: group)
            .childChannelInitializer { channel in
                channel.pipeline.configureHTTPServerPipeline(
                    withServerUpgrade: (upgraders: [upgrader], completionHandler: { _ in }))
            }.bind(host: "127.0.0.1", port: 0).get()
        let port = try #require(listener.localAddress?.port)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).path
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: directory) }
        let logger = Logger(label: "registered-bridge-test")
        let agent = Agent(
            agentID: "bridge-test", webSocketURL: "ws://127.0.0.1:\(port)/agent/ws",
            configuration: runtimeTestConfiguration(
                path: directory, simulation: SimulationConfig(enabled: true),
                installMode: .supervisedBinary), logger: logger)
        let (feed, input) = AsyncStream<String>.makeStream()
        let (deliveries, output) = AsyncStream<String>.makeStream()
        let poller = DesiredStatePoller(
            fetch: { _ in
                var iterator = feed.makeAsyncIterator()
                guard let sync = await iterator.next() else { throw CancellationError() }
                return DesiredStatePollResponse(
                    status: 200, etag: sync,
                    body: try WireProtocol.encodeEnvelope(DesiredStateMessage(syncId: sync, vms: [])))
            },
            deliver: { envelope in
                await agent.routeInboundMessage(envelope)
                if let desired = try? envelope.decode(as: DesiredStateMessage.self) { output.yield(desired.syncID) }
            }, logger: logger)
        let client = await agent.installBridgeTestConnection(port: port)
        do {
            _ = try await client.connect()
            try await agent.registerWithControlPlane()
            await agent.installBridgeTestPoller(poller)
            try await test(agent, client, poller, input, deliveries, directory)
            input.finish()
            await agent.stop()
            try await listener.close()
            try await group.shutdownGracefully()
        } catch {
            input.finish()
            await agent.stop()
            try? await listener.close()
            try? await group.shutdownGracefully()
            throw error
        }
    }
}

/// The observed-state reports that the test's control plane received.
private final class ReceivedReports: Sendable {
    private let unread = Mutex<[ObservedStateReport]>([])

    func append(_ report: ObservedStateReport) { unread.withLock { $0.append(report) } }

    func next(within limit: Duration = .seconds(60)) async -> ObservedStateReport? {
        let deadline = ContinuousClock.now + limit
        repeat {
            if let report = unread.withLock({ $0.isEmpty ? nil : $0.removeFirst() }) { return report }
            try? await Task.sleep(for: .milliseconds(10))
        } while ContinuousClock.now < deadline
        return nil
    }
}

extension Agent {
    /// A running VM on a simulated hypervisor, and a store whose Ceph side the test controls.
    fileprivate func installReportTestHost(
        vmId: String, ceph: SwitchableCeph
    ) async throws -> MockHypervisorService {
        let spec = VMSpec(cpus: 1, memoryBytes: 256 << 20, boot: .disk(firmware: nil))
        let hypervisor = MockHypervisorService(logger: logger, bootDelay: .zero, shutdownDelay: .zero)
        try await hypervisor.createVM(
            vmId: vmId, spec: spec, imageInfo: nil, networkAttachments: [], metadata: nil, vsockCID: nil)
        try await hypervisor.bootVM(vmId: vmId)
        hypervisorServices[.qemu] = hypervisor
        managedVMs[vmId] = VMManifestEntry(hypervisorType: .qemu, spec: spec)
        storageBackends = StorageBackendRegistry(
            local: MockStorageBackend(logger: logger), makeCeph: { _ in ceph })
        reconciler = Reconciler(actuator: self, queue: messageQueue, logger: logger, metadataStore: metadataStore)
        return hypervisor
    }

    fileprivate func installBridgeTestConnection(port: Int) -> StratoAgentRuntime.WebSocketClient {

        let client = StratoAgentRuntime.WebSocketClient(
            url: "ws://127.0.0.1:\(port)/agent/ws", agent: self, logger: logger,
            inboundContinuation: inboundContinuation)
        websocketClient = client
        startMessageConsumer()
        return client
    }

    fileprivate func installBridgeTestPoller(_ poller: DesiredStatePoller<ContinuousClock>) async {
        await desiredStatePoller?.stop()
        desiredStatePoller = poller
        await poller.start()
    }

    fileprivate func waitForBridgeTestShutdown() async {
        guard websocketClient != nil else { return }
        await withCheckedContinuation { shutdownContinuation = $0 }
    }
}
